import Foundation
import KoroLibrary
import KoroModels

extension ModelStore {
    /// The app's model packs: every `<id>.modelpack.json` in the bundle.
    static let shared: ModelStore = {
        let identifier = Bundle.main.bundleIdentifier ?? "ghotriw.Koro"
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier + ".models")
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.allowsCellularAccess = true
        do {
            let files = try ModelFiles(
                root: URL.applicationSupportDirectory.appending(path: "Koro/Models"),
                cachesRoot: URL.cachesDirectory.appending(path: "Koro/Models"))
            return ModelStore(packs: ModelPack.discover(in: .main), files: files, configuration: configuration)
        } catch {
            // Like the SwiftData store, the app cannot work without its Application Support folder.
            fatalError("Cannot create the model folder: \(error)")
        }
    }()

    /// The packs in the order engines are offered, then any pack without an engine.
    var packsInEngineOrder: [ModelPack] {
        let engines = SpeechEngineKind.allCases.map(\.rawValue)
        return engines.compactMap { pack($0) } + packs.filter { !engines.contains($0.id) }
    }

    /// The folder an engine loads `id` from, once it is installed.
    func modelDirectory(_ id: String) -> URL? {
        #if DEBUG && os(macOS)
            // A local pack for development. The sandboxed app only reads folders inside its container.
            if let path = ProcessInfo.processInfo.environment["KORO_MODEL_\(id.uppercased())_DIR"] {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        #endif
        return directory(for: id)
    }
}

extension SpeechEngineKind {
    /// The version of the engine's model: the revision its pack is pinned to. Empty for an engine whose pack the
    /// build does not list, so no audio of it is ever taken for current by accident.
    @MainActor var modelVersion: String { ModelStore.shared.pack(rawValue)?.revision ?? "" }
}
