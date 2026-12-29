import KoroBindings
import Network
import SwiftUI

/// The models on this device, for the screens. The core says what is missing and checks it; here it is loaded.
@Observable
final class ModelsModel {
    enum Status: Equatable {
        case missing(size: UInt64)
        /// A part is here, and nothing is being loaded.
        case paused(loaded: UInt64, size: UInt64)
        case loading(loaded: UInt64, size: UInt64, perSecond: UInt64)
        /// The files that came are being checked and put in their place.
        case checking
        case installed(size: UInt64, isOld: Bool)
        case failed(String)
    }

    /// What never changes. It is asked for once, away from the main thread as every call of the core.
    nonisolated struct Facts: Sendable {
        /// The models this version of the app can load.
        let names: [String]
        let voices: [Voice]
        /// Those of each voice.
        let speeds: [String: [Double]]

        init(_ core: any KoroModelsProtocol) {
            names = core.names()
            voices = core.voices()
            speeds = Dictionary(uniqueKeysWithValues: voices.map { ($0.id, core.speeds(voice: $0.id)) })
        }

        /// The speed of the engine that is meant: the library keeps them in steps of 0.05.
        func speed(of speech: Speech) -> Double {
            speeds[speech.voice]?.min { abs($0 - speech.speed) < abs($1 - speech.speed) } ?? speech.speed
        }

        /// The one its audio was made with; none without generated audio.
        func speed(of entry: Entry) -> Double? {
            guard case .generated(let voice, let speed, _) = entry.audioOrigin else { return nil }
            return self.speed(of: Speech(voice: voice, speed: speed))
        }
    }

    let facts: Facts
    private(set) var statuses: [String: Status] = [:]
    /// The system waits for a network without telling the app.
    private(set) var isOffline = false
    /// Told which engines can speak: now, and after a model came or went.
    @ObservationIgnored var enginesChanged: ([String]) -> Void = { _ in } {
        // A model can have come after the player looked and before this was set.
        didSet { Task { await tellEngines() } }
    }

    @ObservationIgnored private let core: any KoroModelsProtocol
    @ObservationIgnored private let free: @Sendable () -> UInt64
    @ObservationIgnored private(set) var loader: ModelLoader!
    @ObservationIgnored private var loads: [String: Load] = [:]
    /// Those that end, or a model that is being deleted. Whatever is next for the model waits for it.
    @ObservationIgnored private var stops: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let network = NWPathMonitor()
    @ObservationIgnored private var adoption: Task<Void, Never>?

    /// One go at a model. What comes for an earlier one is only looked at when it brought a file.
    private final class Load {
        var size: UInt64 = 0
        /// The core has said what is missing.
        var isKnown = false
        /// It takes over what the system loads for an earlier run of the app.
        var isAdopted = false
        /// What came before the core had said it.
        var early: Set<String> = []
        /// Those that are not here yet, with the bytes of each that came.
        var rest: [String: UInt64] = [:]
        var sizes: [String: UInt64] = [:]
        var window: (start: ContinuousClock.Instant, bytes: UInt64) = (.now, 0)
        var perSecond: UInt64 = 0
        var loaded: UInt64 {
            let missing = rest.reduce(0) { $0 + (sizes[$1.key] ?? 0) - min($1.value, sizes[$1.key] ?? 0) }
            return size - min(size, missing)
        }
    }

    /// `parts` is where the notes to go on with a file are kept.
    init(
        _ core: any KoroModelsProtocol, _ facts: Facts, configuration: URLSessionConfiguration, parts: URL,
        free: @escaping @Sendable () -> UInt64
    ) {
        (self.core, self.facts, self.free) = (core, facts, free)
        loader = ModelLoader(configuration, parts: parts) { [core] in
            try core.arrived(name: $0, url: $1, file: $2)
        } tell: { [weak self] model, url, event in
            DispatchQueue.main.async { self?.take(event, of: url, in: model) }
        }
        network.pathUpdateHandler = { [weak self] path in
            let isOffline = path.status != .satisfied
            DispatchQueue.main.async { self?.isOffline = isOffline }
        }
        network.start(queue: .global(qos: .utility))
        adoption = Task { [weak self] in
            guard let self else { return }
            for name in facts.names { await refresh(name, waits: false) }
            // The system went on without the app.
            for name in await loader.adopt() { load(name, isAdopted: true) }
        }
    }

    isolated deinit { network.cancel() }

    /// Waits until the system has told all it had for an app it started in the background.
    func waitForDelivery() async { await loader.waitForDelivery() }

    // MARK: - What the user does

    /// Loads a model, or goes on.
    func load(_ name: String) { load(name, isAdopted: false) }

    private func load(_ name: String, isAdopted: Bool) {
        guard loads[name] == nil else { return }
        let load = Load()
        load.isAdopted = isAdopted
        loads[name] = load
        switch statuses[name] {
        case .missing(let size): statuses[name] = .loading(loaded: 0, size: size, perSecond: 0)
        case .paused(let loaded, let size): statuses[name] = .loading(loaded: loaded, size: size, perSecond: 0)
        default: break
        }
        Task {
            if !isAdopted { await adoption?.value }
            await stops[name]?.value
            // It was paused, or the model deleted, before it began.
            guard loads[name] === load else { return }
            do {
                let (files, state) = try await blocking { [core, free] in
                    let files = try core.load(name: name, free: free())
                    return (files, try core.state(name: name))
                }
                guard loads[name] === load else { return }
                guard !files.isEmpty else { return await finish(name, load) }
                load.isKnown = true
                load.rest = Dictionary(uniqueKeysWithValues: files.filter { !load.early.contains($0.url) }.map { ($0.url, 0) })
                load.sizes = Dictionary(uniqueKeysWithValues: files.map { ($0.url, $0.size) })
                let missing = files.reduce(0) { $0 + $1.size }
                load.size = if case .missing(_, let size) = state { size } else { missing }
                load.window = (.now, load.loaded)
                guard !load.rest.isEmpty else { return await finish(name, load) }
                show(load, of: name)
                for url in load.rest.keys { loader.start(url, of: name) }
            } catch {
                guard loads[name] === load else { return }
                fail(name, error.text)
            }
        }
    }

    /// Stops loading and keeps what is here.
    func pause(_ name: String) {
        guard let load = loads.removeValue(forKey: name) else { return }
        statuses[name] = .paused(loaded: load.loaded, size: load.size)
        stop(name)
        Task { await refresh(name) }
    }

    /// What was on its way tells nothing more from now on.
    private func stop(_ name: String) { stops[name] = Task { [loader = loader!] in await loader.stop(name, keepsParts: true) } }

    /// Deletes a model, or what was loaded of it. The error says why it stays.
    func delete(_ name: String) async throws {
        loads[name] = nil
        statuses[name] = .checking
        let before = stops[name]
        let deleted = Task { [core] in
            // Else a download of an earlier run would only then be found, and go on.
            await adoption?.value
            if loads[name]?.isAdopted == true { loads[name] = nil }
            // Its last file can still be noted.
            await before?.value
            await loader.stop(name, keepsParts: false)
            try await blocking { try core.deleteModel(name: name) }
        }
        // Set before anything waits: a new download would lose its files to it.
        stops[name] = Task { _ = await deleted.result }
        let result = await deleted.result
        await refresh(name)
        try result.get()
        await tellEngines()
    }

    // MARK: - What comes

    private func take(_ event: ModelLoader.Event, of url: String, in name: String) {
        if let load = loads[name], !load.isKnown {
            switch event {
            case .arrived: load.early.insert(url)
            case .failed(let reason) where load.isAdopted: fail(name, reason)
            case .interrupted where load.isAdopted: pause(name)
            // It has asked for nothing yet: that is of the one before it.
            case .progress, .failed, .interrupted: break
            }
            return
        }
        guard let load = loads[name], load.rest[url] != nil else {
            // It was ended meanwhile, but the file is here.
            if event == .arrived, loads[name] == nil {
                Task {
                    await refresh(name, isLate: true)
                    // It can have been the last one.
                    await tellEngines()
                }
            }
            return
        }
        switch event {
        case .progress(let bytes):
            load.rest[url] = bytes
            show(load, of: name)
        case .arrived:
            load.rest[url] = nil
            if load.rest.isEmpty { Task { await finish(name, load) } } else { show(load, of: name) }
        case .failed(let reason): fail(name, reason)
        case .interrupted: pause(name)
        }
    }

    private func show(_ load: Load, of name: String) {
        let now = ContinuousClock.now
        let (loaded, passed) = (load.loaded, load.window.start.duration(to: now))
        if passed >= .seconds(1) {
            let seconds = Double(passed.components.seconds) + Double(passed.components.attoseconds) / 1e18
            load.perSecond = UInt64(Double(loaded - min(loaded, load.window.bytes)) / seconds)
            load.window = (now, loaded)
        } else if case .loading(_, _, let before) = statuses[name], before == load.perSecond, load.window.bytes != loaded {
            // Once a second is enough for a screen.
            return
        }
        statuses[name] = .loading(loaded: loaded, size: load.size, perSecond: load.perSecond)
    }

    private func finish(_ name: String, _ load: Load) async {
        statuses[name] = .checking
        loads[name] = nil
        await refresh(name)
        await tellEngines()
    }

    private func fail(_ name: String, _ reason: String) {
        loads[name] = nil
        // One missing file is enough, and the others are kept.
        stop(name)
        statuses[name] = .failed(reason)
    }

    private func refresh(_ name: String, isLate: Bool = false, waits: Bool = true) async {
        // Not for a deletion that itself waits for the first look.
        if waits { await stops[name]?.value }
        do {
            let (state, hasParts) = try await blocking { [core, loader = loader!] in
                (try core.state(name: name), loader.hasParts(name))
            }
            guard loads[name] == nil, waits || stops[name] == nil else { return }
            // Another file that came at the same time does not hide why it failed.
            if isLate, case .failed = statuses[name], case .missing = state { return }
            statuses[name] =
                switch state {
                case .missing(let loaded, let size):
                    // The core counts whole files. After a pause more is known.
                    if case .paused(let known, _) = statuses[name], hasParts {
                        .paused(loaded: max(known, loaded), size: size)
                    } else if loaded > 0 || hasParts {
                        .paused(loaded: loaded, size: size)
                    } else {
                        .missing(size: size)
                    }
                case .installed(let size, let isOld): .installed(size: size, isOld: isOld)
                }
        } catch {
            statuses[name] = .failed(error.text)
        }
    }

    private func tellEngines() async {
        if let engines = try? await blocking({ [core] in core.engines() }) { enginesChanged(engines) }
    }
}

extension ModelsModel {
    /// In the folder of the app, loaded by the system also in the background.
    convenience init(_ core: KoroModels, _ facts: Facts, folder: URL, inBackground: Bool) {
        let configuration =
            inBackground ? URLSessionConfiguration.background(withIdentifier: Self.session) : .ephemeral
        configuration.isDiscretionary = false
        self.init(core, facts, configuration: configuration, parts: .cachesDirectory.appending(path: "ModelParts")) {
            // The URL is made anew: it would keep what it saw first.
            let values = try? URL(filePath: folder.path(percentEncoded: false)).deletingLastPathComponent().resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey
            ])
            return UInt64(clamping: values?.volumeAvailableCapacityForImportantUsage ?? .max)
        }
    }

    nonisolated static let session = "ghotriw.Koro.models"

    static func title(_ name: String) -> LocalizedStringKey {
        switch name {
        case "phonon": "Phonon, the voices"
        case "aligner": "Alignment of recordings"
        default: LocalizedStringKey(name)
        }
    }
}
