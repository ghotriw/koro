import Foundation

/// Voices of the Phonon engine, read from the bundled models without loading them.
nonisolated enum PhononVoices {
    static let idPrefix = "phonon:"
    static let bundleFolder = "phonon-40m-en"

    static func name(fromVoiceID id: String) -> String? {
        id.hasPrefix(idPrefix) ? String(id.dropFirst(idPrefix.count)) : nil
    }

    static func bundledVoices() -> [TTSService.VoiceInfo] {
        struct Manifest: Decodable { let voices: [String] }

        guard let url = Bundle.main.url(forResource: "bundle", withExtension: "json", subdirectory: bundleFolder),
              let data = try? Data(contentsOf: url),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data)
        else { return [] }

        return manifest.voices.sorted().map { name in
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
            ("🎭", "👤", [
                "Captain Silas Blackwater", "Morwenna of the Deep", "Old Mortlake", "Azgorath",
                "Fennick the Young Elf", "The Thing Under the Stairs", "Vyrmathrax the Ancient",
                "Grub the Ogre", "Master Aldric", "The Snow Queen", "Sir Bramwell", "Fairy Godmother",
            ]),
        ]
        return Dictionary(uniqueKeysWithValues: groups.flatMap { group in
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
