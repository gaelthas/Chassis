import AppKit
import PluginAPI
import PluginKit
import SwiftUI
import UniformTypeIdentifiers

struct PluginListPane: View {
    let environment: HostEnvironment

    @State private var selection: String?
    @State private var consentTarget: ConsentTarget?
    @State private var detailTarget: ConsentTarget?
    @State private var staged: StagedPlugin?
    @State private var installError: String?

    private struct ConsentTarget: Identifiable {
        let manifest: PluginManifest
        var id: String { manifest.id }
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            if environment.registry.installedCount == 0 {
                ContentUnavailableView {
                    Label("plugins.empty.title", systemImage: "puzzlepiece.extension")
                } description: {
                    Text("plugins.empty.detail")
                }
                .frame(maxHeight: .infinity)
            } else {
                List(selection: $selection) {
                    ForEach(environment.registry.entries) { entry in
                        PluginRow(
                            environment: environment,
                            entry: entry,
                            onRequestConsent: { manifest in
                                consentTarget = ConsentTarget(manifest: manifest)
                            },
                            onShowDetail: { manifest in
                                detailTarget = ConsentTarget(manifest: manifest)
                            }
                        )
                        .tag(entry.id)
                    }
                }
                .listStyle(.inset)
            }
        }
        .sheet(item: $consentTarget) { target in
            PluginConsentSheet(
                manifest: target.manifest,
                onConfirm: { capabilities in
                    guard environment.registry.grantConsent(target.manifest.id, capabilities: capabilities) else {
                        consentTarget = nil
                        return
                    }
                    environment.registry.setEnabled(target.manifest.id, enabled: true)
                    consentTarget = nil
                },
                onCancel: { consentTarget = nil }
            )
        }
        .sheet(item: $detailTarget) { target in
            PluginDetailSheet(
                environment: environment,
                manifest: target.manifest,
                onRequestConsent: { consentTarget = ConsentTarget(manifest: target.manifest) },
                onClose: { detailTarget = nil }
            )
        }
        .sheet(item: $staged) { staged in
            InstallPluginSheet(
                staged: staged,
                onInstall: {
                    do {
                        try environment.install(staged)
                        self.staged = nil
                    } catch {
                        installError = error.localizedDescription
                        self.staged = nil
                    }
                },
                onCancel: { self.staged = nil }
            )
        }
        .alert(
            "install.error.title",
            isPresented: Binding(get: { installError != nil }, set: { if !$0 { installError = nil } })
        ) {
            Button("common.ok") { installError = nil }
        } message: {
            Text(verbatim: installError ?? "")
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("pane.plugins")
                .font(.title3.weight(.semibold))
            Text("plugins.count \(environment.registry.installedCount)")
                .font(.callout)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Spacer()
            Button {
                choosePackage()
            } label: {
                Label("plugins.install", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func choosePackage() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "plugins.install.panelTitle")
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [
            UTType(filenameExtension: "chassisplugin") ?? .package,
            .zip,
        ]
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            staged = try environment.inspectPlugin(at: url)
        } catch {
            installError = error.localizedDescription
        }
    }
}

// MARK: - 列表行

private struct PluginRow: View {
    let environment: HostEnvironment
    let entry: PluginRegistry.Entry
    let onRequestConsent: (PluginManifest) -> Void
    let onShowDetail: (PluginManifest) -> Void

    @State private var confirmUninstall = false

    private var isActive: Bool {
        environment.registry.isActive(entry.id)
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: entry.manifest.iconSystemName)
                .font(.system(size: 15, weight: .medium))
                .frame(width: 34, height: 34)
                .background(Color.accentColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 8))
                .foregroundStyle(.tint)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(entry.manifest.title, bundle: entry.manifest.resourceBundle)
                        .font(.body.weight(.medium))
                    Text(verbatim: "v\(entry.manifest.version)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    if let info = entry.source.externalInfo {
                        // 与基座同 Team 签名 = 官方插件；否则才是第三方。
                        let official = info.teamID != nil && info.teamID == AppIdentity.teamID
                        Text(official ? "plugins.source.official" : "plugins.source.external")
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(
                                (official ? Color.accentColor : Color.orange).opacity(0.16),
                                in: Capsule()
                            )
                            .foregroundStyle(official ? Color.secondary : Color.orange)
                    }
                    // 只挂在「已经加载过、文件又被替换」的插件上：
                    // 从未启用过的插件下次启用直接读新代码，不需要重启。
                    if environment.pluginsNeedingRestart.contains(entry.id) {
                        Label("plugins.restartRequired", systemImage: "arrow.clockwise")
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.16), in: Capsule())
                            .foregroundStyle(Color.orange)
                            .help(Text("plugins.restartRequired.help"))
                    }
                }

                HStack(spacing: 6) {
                    ForEach(Array(entry.manifest.requiredCapabilities).sorted(by: { $0.rawValue < $1.rawValue }), id: \.self) { capability in
                        CapabilityBadge(capability: capability)
                    }
                    stateBadge
                }
            }

            Spacer(minLength: 12)

            Toggle(
                "",
                isOn: Binding(
                    get: { entry.isEnabled },
                    set: { newValue in
                        // 启用前必须完成「逐插件授权」；没有能力声明的插件直接启用。
                        if newValue, environment.registry.needsConsentPrompt(entry.id) {
                            onRequestConsent(entry.manifest)
                        } else {
                            environment.registry.setEnabled(entry.id, enabled: newValue)
                        }
                    }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)

            // 设置：只对已启用的插件可用（未激活时基座不构建插件视图）。
            Button {
                guard let view = environment.registry.makeSettingsView(for: entry.id) else { return }
                PluginSettingsWindowController.shared.show(
                    pluginID: entry.id,
                    title: entry.manifest.localizedTitle ?? entry.id,
                    content: view
                )
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 13))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderless)
            .disabled(!isActive)
            .help(Text("plugins.openSettings"))

            // 卸载：仅外部插件。
            Button {
                confirmUninstall = true
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 13))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderless)
            .disabled(!entry.isExternal)
            .help(Text("plugins.uninstall"))

            // 详情入口：打开二级弹窗。
            Button {
                onShowDetail(entry.manifest)
            } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 13))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderless)
            .help(Text("plugins.detail.help"))
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .confirmationDialog("plugins.uninstall.confirm", isPresented: $confirmUninstall, titleVisibility: .visible) {
            Button("plugins.uninstall", role: .destructive) {
                try? environment.uninstallExternalPlugin(id: entry.id)
                PluginSettingsWindowController.shared.close(pluginID: entry.id)
            }
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text("plugins.uninstall.message")
        }
    }

    /// 状态徽章：实心圆点 + 文案，比纯文字更扫得出来。
    private var stateBadge: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(entry.state.tint)
                .frame(width: 6, height: 6)
            Text(entry.state.titleKey)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

private struct CapabilityBadge: View {
    let capability: Capability

    var body: some View {
        Text(capability.badgeKey)
            .font(.caption2)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Color.secondary.opacity(0.14), in: Capsule())
            .foregroundStyle(.secondary)
    }
}

private extension PluginSource {
    var isExternal: Bool { externalInfo != nil }

    var externalInfo: ExternalPluginInfo? {
        if case let .external(info) = self { return info }
        return nil
    }
}
