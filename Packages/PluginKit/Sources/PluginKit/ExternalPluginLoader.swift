import AppKit
import Foundation
import PluginABI
import PluginAPI
import SwiftUI

/// 外部插件加载：`dlopen` → ABI 版本协商 → 适配成内部 `FeaturePlugin`。
///
/// 动态库一旦加载就不再卸载（`dlclose` 对 Swift 运行时不安全），
/// 因此「卸载插件」只是移出注册表 + 删除文件，真正释放发生在退出应用时。
@MainActor
public final class ExternalPluginLoader {
    public enum LoadError: LocalizedError {
        case manifestMissing(String)
        case libraryMissing(String)
        case openFailed(String)
        case entryMissing
        case abiMismatch(UInt32)
        case createFailed
        case activateFailed(Int32)

        public var errorDescription: String? {
            switch self {
            case let .manifestMissing(path): return "缺少清单：\(path)"
            case let .libraryMissing(path): return "缺少动态库：\(path)"
            case let .openFailed(detail): return "无法加载动态库：\(detail)"
            case .entryMissing: return "缺少 chassis_plugin_entry 导出符号"
            case let .abiMismatch(version): return "插件 ABI 版本 \(version) 不受支持"
            case .createFailed: return "插件 create() 返回空"
            case let .activateFailed(code): return "插件 activate 返回 \(code)"
            }
        }
    }

    private struct LoadedLibrary {
        let handle: UnsafeMutableRawPointer
        /// C ABI 插件（任意语言）
        let vtable: UnsafeMutablePointer<chassis_plugin_v1>?
        /// Swift 插件（与基座共享 PluginAPI 类型，无需桥接）
        let swiftEntry: (@convention(c) () -> UnsafeMutableRawPointer?)?
        /// 加载时的磁盘指纹。文件被替换后内存里仍是旧镜像，只能靠它判断「要不要重启」。
        let stamp: FileStamp?
    }

    /// 用「大小 + 修改时间」给可执行文件做指纹：安装器是覆盖写还是换文件都无所谓，
    /// 两种情况指纹都会变。不用 inode——同一个路径被覆盖写时 inode 不变。
    private struct FileStamp: Equatable {
        let size: Int
        let modified: Date?

        init?(url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attributes[.size] as? Int else { return nil }
            self.size = size
            self.modified = attributes[.modificationDate] as? Date
        }
    }

    private let hostVersion: String
    private let logStore: LogStore
    private var libraries: [String: LoadedLibrary] = [:]

    public init(hostVersion: String, logStore: LogStore) {
        self.hostVersion = hostVersion
        self.logStore = logStore
    }

    // MARK: - 注册

    /// 只为已安装记录生成注册项；清单解析失败直接跳过并记日志（不影响其他插件）。
    public func registrations(from records: [InstalledPluginRecord]) -> [ExternalPluginRegistration] {
        records.compactMap { record in
            do {
                let package = try readPackage(record)
                let manifest = makeManifest(package: package, bundlePath: record.path)
                let info = ExternalPluginInfo(
                    version: record.version,
                    teamID: record.teamID,
                    installedAt: record.installedAt,
                    path: record.path
                )
                return ExternalPluginRegistration(manifest: manifest, info: info) { [weak self] in
                    guard let self else { throw LoadError.openFailed("loader released") }
                    return try self.instantiate(record: record, package: package)
                }
            } catch {
                logStore.append(level: .error, pluginID: record.id, message: "外部插件清单读取失败：\(error)")
                return nil
            }
        }
    }

    public func readPackage(_ record: InstalledPluginRecord) throws -> PluginPackageManifest {
        let bundleURL = URL(fileURLWithPath: record.path)
        guard let url = PluginInstaller.manifestURL(in: bundleURL) else {
            throw LoadError.manifestMissing(bundleURL.path)
        }
        return try JSONDecoder().decode(PluginPackageManifest.self, from: Data(contentsOf: url))
    }

    public func makeManifest(package: PluginPackageManifest, bundlePath: String) -> PluginManifest {
        let capabilities = package.capabilitySet
        return PluginManifest(
            id: package.id,
            version: package.version,
            minHostVersion: package.minHostVersion,
            // 外部清单自带文案：用字符串构造 key，查不到时回退为原文（verbatim 效果）。
            title: LocalizedStringKey(package.title.resolve()),
            summary: LocalizedStringKey(package.summary.resolve()),
            iconSystemName: package.iconSystemName,
            requiredCapabilities: capabilities.required,
            optionalCapabilities: capabilities.optional,
            resourceBundle: Bundle(path: bundlePath) ?? .main
        )
    }

    // MARK: - 实例化

    private func instantiate(record: InstalledPluginRecord, package: PluginPackageManifest) throws -> any FeaturePlugin {
        let library = try loadLibrary(record: record)
        let manifest = makeManifest(package: package, bundlePath: record.path)

        // Swift 插件：直接拿到实现了 FeaturePlugin 的实例。类型来自基座映像，
        // 插件库用 `-undefined dynamic_lookup` 在加载时解析符号，因此不存在两份 PluginAPI。
        if let entry = library.swiftEntry {
            guard let raw = entry() else { throw LoadError.createFailed }
            let object = Unmanaged<AnyObject>.fromOpaque(raw).takeRetainedValue()
            guard let plugin = object as? any FeaturePlugin else {
                throw LoadError.entryMissing
            }
            logStore.append(level: .info, pluginID: record.id, message: "Swift 插件实例已创建")
            return SwiftBundleAdapter(manifest: manifest, plugin: plugin)
        }

        guard let vtable = library.vtable else { throw LoadError.entryMissing }
        guard vtable.pointee.struct_size >= MemoryLayout<chassis_plugin_v1>.size else {
            throw LoadError.abiMismatch(0)
        }

        return ExternalPluginAdapter(manifest: manifest, vtable: vtable)
    }

    private func loadLibrary(record: InstalledPluginRecord) throws -> LoadedLibrary {
        if let cached = libraries[record.path] { return cached }

        let libraryURL = try executableURL(for: record)
        let stamp = FileStamp(url: libraryURL)

        guard let handle = dlopen(libraryURL.path, RTLD_NOW | RTLD_LOCAL) else {
            let message = String(cString: dlerror() ?? UnsafeMutablePointer<CChar>.allocate(capacity: 0))
            throw LoadError.openFailed(message)
        }
        if let swiftSymbol = dlsym(handle, "chassis_swift_plugin_entry") {
            typealias SwiftEntry = @convention(c) () -> UnsafeMutableRawPointer?
            let entry = unsafeBitCast(swiftSymbol, to: SwiftEntry.self)
            let loaded = LoadedLibrary(handle: handle, vtable: nil, swiftEntry: entry, stamp: stamp)
            libraries[record.path] = loaded
            logStore.append(level: .info, pluginID: record.id, message: "Swift 插件动态库已加载")
            return loaded
        }

        guard let symbol = dlsym(handle, "chassis_plugin_entry") else {
            dlclose(handle)
            throw LoadError.entryMissing
        }

        typealias Entry = @convention(c) (UInt32) -> UnsafeMutablePointer<chassis_plugin_v1>?
        let entry = unsafeBitCast(symbol, to: Entry.self)
        guard let vtable = entry(UInt32(CHASSIS_PLUGIN_ABI_VERSION)) else {
            dlclose(handle)
            throw LoadError.abiMismatch(0)
        }

        let loaded = LoadedLibrary(handle: handle, vtable: vtable, swiftEntry: nil, stamp: stamp)
        libraries[record.path] = loaded
        logStore.append(level: .info, pluginID: record.id, message: "外部插件动态库已加载")
        return loaded
    }

    private func executableURL(for record: InstalledPluginRecord) throws -> URL {
        let bundleURL = URL(fileURLWithPath: record.path)
        let executableName = (Bundle(url: bundleURL)?.infoDictionary?["CFBundleExecutable"] as? String)
            ?? record.id.split(separator: ".").last.map(String.init)
            ?? record.id
        let candidates = [
            bundleURL.appendingPathComponent("Contents/MacOS/\(executableName)"),
            bundleURL.appendingPathComponent("Contents/MacOS/Plugin"),
        ]
        guard let libraryURL = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw LoadError.libraryMissing(candidates.map(\.path).joined(separator: " | "))
        }
        return libraryURL
    }

    /// 本进程已经 `dlopen` 过这个插件，且磁盘上的库与内存里的不是同一份。
    ///
    /// 只有这种插件需要「重启后生效」：`dlclose` 对 Swift 运行时不安全，基座从不卸载动态库，
    /// 所以旧镜像会一直用到退出为止。反过来，**从没启用过的插件**根本没被加载过，
    /// 下次启用时读的就是新文件——不该给它挂重启提示。
    public func isOutdated(record: InstalledPluginRecord) -> Bool {
        guard let loaded = libraries[record.path] else { return false }
        guard let url = try? executableURL(for: record) else { return true }
        // 文件都没了（刚被卸载）也算「内存里的东西已经和磁盘不一致」。
        guard let current = FileStamp(url: url) else { return true }
        return current != loaded.stamp
    }
}

// MARK: - 适配器

@MainActor
final class ExternalPluginAdapter: FeaturePlugin {
    /// 动态插件没有编译期清单；基座用的是注册项里的 manifest，这个静态值只为满足协议。
    static var manifest: PluginManifest { fatalError("外部插件不支持静态 manifest") }

    let manifest: PluginManifest
    private let vtable: UnsafeMutablePointer<chassis_plugin_v1>
    private var instance: UnsafeMutableRawPointer?
    private var services: UnsafeMutablePointer<chassis_host_services_v1>?
    private var box: ExternalServicesBox?

    /// 协议要求；动态插件只能由 loader 构造。
    init() { fatalError("外部插件请通过 ExternalPluginLoader 创建") }

    init(manifest: PluginManifest, vtable: UnsafeMutablePointer<chassis_plugin_v1>) {
        self.manifest = manifest
        self.vtable = vtable
    }

    func activate(context: PluginContext) throws {
        guard let create = vtable.pointee.create, let instance = create() else {
            throw ExternalPluginLoader.LoadError.createFailed
        }
        self.instance = instance

        let box = ExternalServicesBox(pluginID: context.pluginID, hostVersion: context.hostVersion, context: context)
        self.box = box

        let services = UnsafeMutablePointer<chassis_host_services_v1>.allocate(capacity: 1)
        services.initialize(to: ExternalServicesFactory.make(box: box))
        self.services = services

        let status = vtable.pointee.activate?(instance, services) ?? -1
        guard status == 0 else {
            vtable.pointee.destroy?(instance)
            teardown()
            throw ExternalPluginLoader.LoadError.activateFailed(status)
        }
    }

    func deactivate() {
        guard let instance else { return }
        vtable.pointee.deactivate?(instance)
        vtable.pointee.destroy?(instance)
        teardown()
    }

    func makeSettingsView() -> AnyView {
        guard let instance, let makeView = vtable.pointee.make_settings_view, let raw = makeView(instance) else {
            return AnyView(Text(verbatim: "该插件没有提供设置视图"))
        }
        let controller = Unmanaged<NSViewController>.fromOpaque(raw).takeRetainedValue()
        return AnyView(ExternalSettingsViewHost(controller: controller))
    }

    private func teardown() {
        box?.cancelAll()
        instance = nil
        if let services {
            services.deinitialize(count: 1)
            services.deallocate()
        }
        services = nil
        box = nil
    }
}

/// 把外部插件返回的 `NSViewController` 包成 SwiftUI 视图。
struct ExternalSettingsViewHost: NSViewRepresentable {
    let controller: NSViewController

    func makeNSView(context: Context) -> NSView {
        let view = controller.view
        view.translatesAutoresizingMaskIntoConstraints = false
        // 直接返回控制器的 view：所有权在本视图上，避免再套一层容器导致尺寸塌陷。
        let container = NSView()
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Swift 插件的适配器：插件自己实现了 `FeaturePlugin`，这里只做转发，
/// 并暴露实例级 manifest（外部插件没有编译期清单）。
@MainActor
final class SwiftBundleAdapter: FeaturePlugin {
    static var manifest: PluginManifest { fatalError("外部插件不支持静态 manifest") }

    let manifest: PluginManifest
    private let plugin: any FeaturePlugin

    init() { fatalError("外部插件请通过 ExternalPluginLoader 创建") }

    init(manifest: PluginManifest, plugin: any FeaturePlugin) {
        self.manifest = manifest
        self.plugin = plugin
    }

    func activate(context: PluginContext) throws {
        try plugin.activate(context: context)
    }

    func deactivate() {
        plugin.deactivate()
    }

    func makeSettingsView() -> AnyView {
        plugin.makeSettingsView()
    }
}
