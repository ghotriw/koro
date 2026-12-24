import Combine
import Foundation
import KoroKokoro
import KoroModels
import OSLog

/// Which engine speaks a voice: Phonon voice ids start with `phonon:`, every other id is Kokoro's.
nonisolated enum SpeechEngineKind: String, CaseIterable, Identifiable, Sendable {
    case phonon, kokoro

    var id: Self { self }
    var title: String { self == .phonon ? "Phonon" : "Kokoro" }

    init(voiceID: String) {
        self = PhononVoices.name(fromVoiceID: voiceID) == nil ? .kokoro : .phonon
    }
}

nonisolated struct VoiceInfo: Identifiable, Hashable, Codable {
    let id: String
    let name: String
    let flag: String
    let genderEmoji: String

    var displayName: String {
        "\(flag) \(genderEmoji) \(name)"
    }

    /// Kokoro ids are `<accent><gender>_<name>`, such as `af_heart`.
    static func kokoro(id: String) -> VoiceInfo {
        let flag = id.hasPrefix("a") ? "🇺🇸" : (id.hasPrefix("b") ? "🇬🇧" : "👤")
        let gender = id.dropFirst().first
        return VoiceInfo(
            id: id, name: id.split(separator: "_").last?.capitalized ?? id, flag: flag,
            genderEmoji: gender == "f" ? "👩" : (gender == "m" ? "👨" : "👤"))
    }
}

/// Loads and unloads the speech engines. Only one holds memory, and none does after a minute without use.
@MainActor
final class SpeechEngines: ObservableObject {
    private var kokoro: KokoroEngine?
    @Published private var kokoroLoadTask: Task<Void, Never>?
    private var phonon: PhononEngine?
    private var phononLoadTask: Task<PhononEngine, Error>?
    /// Set while `prepare(engine:)` loads Phonon, which compiles its models on first use.
    @Published private var isPreparingPhonon = false
    /// The engine the speech settings last asked for; the other one is unloaded.
    private var selectedEngine: SpeechEngineKind?

    /// How many are speaking now, to a file or a stream.
    private var uses = 0
    private var isInUse: Bool { uses > 0 }
    private var unloadTask: Task<Void, Never>?

    /// The voices come from the manifests, so they can be chosen before the download.
    let kokoroVoices: [VoiceInfo]
    let phononVoices: [VoiceInfo]

    init() {
        kokoroVoices = Self.kokoroVoices(
            manifestFiles: ModelStore.shared.pack("kokoro")?.files.map(\.path),
            directory: ModelStore.shared.modelDirectory("kokoro"))
        phononVoices = PhononVoices.voices(
            manifestFiles: ModelStore.shared.pack(PhononVoices.packID)?.files.map(\.path),
            directory: ModelStore.shared.modelDirectory(PhononVoices.packID))
    }

    /// The manifest names the voices, so they can be chosen before the download. Without one,
    /// only a local development pack has a folder, and its files are listed instead.
    nonisolated static func kokoroVoices(manifestFiles: [String]?, directory: URL?) -> [VoiceInfo] {
        let ids =
            manifestFiles.map { files in
                files.filter { $0.hasPrefix("voices/") && $0.hasSuffix(".bin") }
                    .map { String($0.dropFirst("voices/".count).dropLast(".bin".count)) }
            } ?? directory.map(CoreMLVoice.voiceIDs) ?? []
        return ids.map(VoiceInfo.kokoro).sorted { $0.name < $1.name }
    }

    func isInstalled(_ kind: SpeechEngineKind) -> Bool {
        ModelStore.shared.modelDirectory(kind == .phonon ? PhononVoices.packID : "kokoro") != nil
    }

    /// The loaded Kokoro engine, loading it if needed; nil when its models are not here.
    func loadedKokoro() async -> KokoroEngine? {
        if kokoro == nil { await prepareKokoro() }
        return kokoro
    }

    private func prepareKokoro() async {
        unloadTask?.cancel()

        // The models may have been removed since they were loaded.
        if !isInstalled(.kokoro) && !isInUse { kokoro = nil }
        if kokoro != nil { return }

        // If we are currently initializing, await that task
        if let task = kokoroLoadTask {
            _ = await task.result
            return
        }

        // Otherwise, start initialization
        let task = Task {
            await loadKokoro()
        }
        self.kokoroLoadTask = task
        _ = await task.result
    }

    private func loadKokoro() async {
        // Double check inside the task
        if kokoro != nil {
            self.kokoroLoadTask = nil
            return
        }

        TTSService.log.info("🚀 Starting TTS Engine initialization...")

        guard let pack = ModelStore.shared.modelDirectory("kokoro") else {
            TTSService.log.info("Kokoro models are not downloaded yet")
            kokoroLoadTask = nil
            return
        }
        // Without a manifest (a local development pack) there is no revision to name the cache by.
        let cache =
            ModelStore.shared.cacheDirectory(for: "kokoro")
            ?? URL.cachesDirectory.appending(path: "Koro/Models/kokoro/local")

        let engine = await Task.detached(priority: .userInitiated) {
            KokoroEngine(pack: pack, compiledModelCache: cache)
        }.value
        // Switched to Phonon while Kokoro was loading: list its voices but don't hold its memory.
        if selectedEngine != .phonon || isInUse { kokoro = engine }
        self.kokoroLoadTask = nil
        TTSService.log.info("✅ TTS Engine Ready with \(engine.voiceKeys.count, privacy: .public) voices.")
    }

    /// Loads `kind` for the speech settings and unloads the other engine, so only one holds memory.
    func prepare(engine kind: SpeechEngineKind) async {
        unloadTask?.cancel()
        selectedEngine = kind
        switch kind {
        case .kokoro:
            unloadPhonon()
            await prepareKokoro()
        case .phonon:
            unloadKokoro()
            // The models may have been removed since they were loaded.
            if !isInstalled(.phonon) && !isInUse { phonon = nil }
            guard isInstalled(.phonon) else { return }
            isPreparingPhonon = true
            defer { isPreparingPhonon = phononLoadTask != nil }
            do {
                _ = try await loadedPhonon()
            } catch {
                TTSService.log.error("❌ Phonon failed to load: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// The voices the settings offer for `kind`.
    func voices(for kind: SpeechEngineKind) -> [VoiceInfo] {
        kind == .phonon ? phononVoices : kokoroVoices
    }

    /// Whether `voiceID`'s engine is still getting ready, so generation should wait.
    func isLoading(voice voiceID: String) -> Bool {
        let kind = SpeechEngineKind(voiceID: voiceID)
        return kind == .phonon ? isPreparingPhonon : kokoroLoadTask != nil
    }

    /// The loaded Phonon engine, loading it once even when asked for concurrently.
    func loadedPhonon() async throws -> PhononEngine {
        if let phonon { return phonon }
        guard let directory = ModelStore.shared.modelDirectory(PhononVoices.packID) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let task = phononLoadTask ?? Task { try await PhononEngine.load(directory: directory) }
        phononLoadTask = task
        defer { phononLoadTask = nil }
        let loaded = try await task.value
        // Switched back to Kokoro while loading: keep memory for the engine in use.
        if selectedEngine == .kokoro && !isInUse { return loaded }
        phonon = loaded
        return loaded
    }

    /// A load still in progress is left to finish: it sees the selected engine and drops its
    /// result, and choosing Kokoro again meanwhile joins it instead of starting a second load.
    private func unloadKokoro() {
        guard !isInUse, kokoro != nil else { return }
        TTSService.log.info("🔁 Switching to Phonon: unloading Kokoro")
        kokoro = nil
    }

    private func unloadPhonon() {
        guard !isInUse, phonon != nil else { return }
        TTSService.log.info("🔁 Switching to Kokoro: unloading Phonon")
        phonon = nil
    }

    /// Frees the loaded engine after a minute of no generation, as after one.
    func scheduleIdleUnload() {
        if !isInUse { scheduleUnload() }
    }

    /// The engines stay loaded until as many `endUse` calls, and a minute after.
    func beginUse() {
        unloadTask?.cancel()
        uses += 1
    }

    func endUse() {
        uses -= 1
        scheduleUnload()
    }

    private func scheduleUnload() {
        unloadTask?.cancel()
        unloadTask = Task {
            try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)  // 1 minute
            if !Task.isCancelled {
                unload()
            }
        }
    }

    /// Frees the memory of the engines, unless one is speaking.
    func unload() {
        guard (kokoro != nil || phonon != nil) && !isInUse else { return }

        TTSService.log.info("🧹 Inactivity timeout: Unloading TTS Engine to free memory...")
        phonon = nil
        // Only a finished Kokoro load is dropped; one in progress keeps its task to be joined.
        if kokoro != nil {
            kokoro = nil
            kokoroLoadTask = nil
        }
    }
}
