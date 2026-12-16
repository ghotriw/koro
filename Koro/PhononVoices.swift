import Foundation

/// Voices of the Phonon engine, named by its model pack without loading the models.
nonisolated enum PhononVoices {
    static let idPrefix = "phonon:"
    static let packID = "phonon"

    static func name(fromVoiceID id: String) -> String? {
        id.hasPrefix(idPrefix) ? String(id.dropFirst(idPrefix.count)) : nil
    }

    /// The manifest names the voices, so they can be chosen before the download. Without one,
    /// only a local development pack has a folder, and its `bundle.json` lists them instead.
    static func voices(manifestFiles: [String]?, directory: URL?) -> [TTSService.VoiceInfo] {
        struct Bundle: Decodable { let voices: [String] }

        let names =
            manifestFiles.map { files in
                files.filter { $0.hasPrefix("voices/") && $0.hasSuffix(".safetensors") }
                    .map { String($0.dropFirst("voices/".count).dropLast(".safetensors".count)) }
            } ?? directory.flatMap { directory in
                (try? Data(contentsOf: directory.appending(path: "bundle.json")))
                    .flatMap { try? JSONDecoder().decode(Bundle.self, from: $0) }?.voices
            } ?? []

        return names.sorted().map { name in
            let (flag, gender) = display[name] ?? ("👤", "👤")
            return TTSService.VoiceInfo(id: idPrefix + name, name: name, flag: flag, genderEmoji: gender)
        }
    }

    // Locale and gender from the voice catalog (gradium/phonon-voices, voices.jsonl).
    private static let display: [String: (flag: String, gender: String)] = {
        let groups: [(flag: String, gender: String, names: [String])] = [
            ("🇺🇸", "👩", ["Zoey", "Juniper", "Everly", "Harper", "Hadley", "Delia"]),
            ("🇺🇸", "👨", ["Easton", "Micah", "Trevor", "Russell", "Preston", "Miles"]),
            ("🇬🇧", "👩", ["Maeve", "Freya", "Pippa", "Elodie-Rose", "Imogen", "Lottie", "Bryony"]),
            ("🇬🇧", "👨", ["Alfie", "Hugh", "Edwin", "Spencer", "Toby", "Teddy"]),
            (
                "🎭", "👤",
                [
                    "Captain Silas Blackwater", "Morwenna of the Deep", "Old Mortlake", "Azgorath",
                    "Fennick the Young Elf", "The Thing Under the Stairs", "Vyrmathrax the Ancient",
                    "Grub the Ogre", "Master Aldric", "The Snow Queen", "Sir Bramwell", "Fairy Godmother",
                ]
            ),
        ]
        return Dictionary(
            uniqueKeysWithValues: groups.flatMap { group in
                group.names.map { ($0, (flag: group.flag, gender: group.gender)) }
            })
    }()
}

/// Phonon's speaking rate. The model takes `duration_delta`, not a multiplier, and its effect
/// levels off past ±0.4, so the settings offer these measured steps (40m-en, CPU, 7 texts).
nonisolated enum PhononSpeed {
    static let steps: [(speed: Double, durationDelta: Float)] = [
        (0.87, 0.4), (0.91, 0.2), (0.94, 0.1), (1.0, 0), (1.09, -0.1), (1.16, -0.2), (1.2, -0.3), (1.26, -0.4),
    ]

    /// The step nearest to `speed`.
    static func step(nearest speed: Double) -> Int {
        steps.indices.min { abs(steps[$0].speed - speed) < abs(steps[$1].speed - speed) } ?? 3
    }

    static func durationDelta(for speed: Double) -> Float {
        steps[step(nearest: speed)].durationDelta
    }
}
