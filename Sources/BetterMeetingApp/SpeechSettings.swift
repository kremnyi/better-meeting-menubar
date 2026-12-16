import FluidAudio
import Foundation
import WhisperKit

enum TranscriptionEngine: String, CaseIterable, Codable, Sendable {
    case whisper
    case parakeet

    var label: String {
        switch self {
        case .whisper: "Whisper"
        case .parakeet: "Parakeet"
        }
    }

    var detail: String {
        switch self {
        case .whisper:
            "Runs one pass per language and keeps the best result. Slower, widest language support."
        case .parakeet:
            "Detects 25 European languages automatically and separates overlapping call audio."
        }
    }
}

enum ParakeetModel: String, CaseIterable, Codable, Sendable {
    case ultra = "parakeet-ultra"
    case v3 = "parakeet-tdt-0.6b-v3"

    var label: String {
        switch self {
        case .ultra: "Ultra"
        case .v3: "v3"
        }
    }

    var detail: String {
        switch self {
        case .ultra: "Highest accuracy across 25 languages."
        case .v3: "Smaller download; same 25 languages."
        }
    }

    var downloadBytes: Int64 {
        switch self {
        case .ultra: 630_000_000
        case .v3: 470_000_000
        }
    }

    var asrVersion: AsrModelVersion {
        switch self {
        case .ultra: .ultra
        case .v3: .v3
        }
    }
}

enum SpeechModel: String, CaseIterable, Codable, Sendable {
    case small = "openai_whisper-small"
    case turbo = "openai_whisper-large-v3-v20240930"
    case large = "openai_whisper-large-v3"

    var label: String {
        switch self {
        case .small: "Small"
        case .turbo: "Large v3 Turbo"
        case .large: "Large v3"
        }
    }

    var detail: String {
        switch self {
        case .small: "Uses the least memory; may miss more words."
        case .turbo: "Faster than Large v3; uses more memory than Small."
        case .large: "Uses the most memory and processing time."
        }
    }

    var downloadBytes: Int64 {
        switch self {
        case .small: 490_000_000
        case .turbo: 1_600_000_000
        case .large: 3_100_000_000
        }
    }
}

struct SpeechSettings: Codable, Equatable, Sendable {
    var engine: TranscriptionEngine? = nil
    var parakeetModel: ParakeetModel? = nil
    var model: SpeechModel = .turbo
    var temperature: Float = 0
    var fallbackCount = 5
    var fallbackIncrement: Float = 0.2
    var noSpeechThreshold: Float = 0.6
    var logProbThreshold: Float = -1
    var compressionRatioThreshold: Float = 2.4
    // Optional so preferences and meeting metadata saved before the field existed still decode.
    var speakerLabels: Bool? = nil

    /// Meetings saved without an engine were transcribed by Whisper; `MeetingArtifacts.speechSettings(in:)` restores that.
    var selectedEngine: TranscriptionEngine { engine ?? .parakeet }
    var selectedParakeetModel: ParakeetModel { parakeetModel ?? .ultra }

    var withResolvedEngine: SpeechSettings {
        var settings = self
        settings.engine = selectedEngine
        if settings.selectedEngine == .parakeet {
            settings.parakeetModel = selectedParakeetModel
        }
        return settings
    }

    static let parakeetLanguages: Set<String> = [
        "bg", "cs", "da", "de", "el", "en", "es", "et", "fi", "fr", "hr", "hu", "it",
        "lt", "lv", "mt", "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sv", "uk",
    ]

    var usesWhisperOptions: Bool { selectedEngine == .whisper }

    /// One per performance core, 4 to 8: eight were fastest on an 8-core M1 Pro; more than the performance cores oversubscribe them.
    static let whisperWorkers: Int = {
        var cores: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("hw.perflevel0.logicalcpu", &cores, &size, nil, 0) == 0, cores > 0 else { return 8 }
        return min(8, max(4, Int(cores)))
    }()

    func validate() throws {
        guard (0...1).contains(temperature), (0...10).contains(fallbackCount),
              (0...1).contains(fallbackIncrement), (0...1).contains(noSpeechThreshold),
              (-5...0).contains(logProbThreshold), (1...5).contains(compressionRatioThreshold) else {
            throw SpeechSettingsError.invalidOptions
        }
    }

    func decodingOptions(language: String) -> DecodingOptions {
        DecodingOptions(
            language: language, temperature: temperature,
            temperatureIncrementOnFallback: fallbackIncrement, temperatureFallbackCount: fallbackCount,
            detectLanguage: false, skipSpecialTokens: true, wordTimestamps: false,
            windowClipTime: 0.2,
            compressionRatioThreshold: compressionRatioThreshold, logProbThreshold: logProbThreshold,
            firstTokenLogProbThreshold: nil,
            noSpeechThreshold: noSpeechThreshold, concurrentWorkerCount: Self.whisperWorkers, chunkingStrategy: .vad
        )
    }
}

enum SpeechSettingsError: LocalizedError {
    case invalidOptions
    var errorDescription: String? { "Invalid decoding settings. Reset Advanced settings and try again." }
}
