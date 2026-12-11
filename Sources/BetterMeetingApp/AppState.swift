import Foundation

enum AppState: Equatable {
    case idle
    case preparing
    case recording
    case stopping
    case failed
}

enum ProcessingPhase: Equatable {
    case finalizingRecording
    case preparingAudio
    case preparingModel
    case downloadingModel
    case loadingModel
    case transcribing
    case labelingSpeakers
    case writingFiles
    case extractingScreens
    case exportingBundle

    var stepText: String { labels.step }
    var statusText: String { labels.status }

    private var labels: (step: String, status: String) {
        switch self {
        case .finalizingRecording: ("Step 1 of 5", "Finalizing the recording…")
        case .preparingAudio: ("Step 2 of 5", "Preparing audio for transcription…")
        case .preparingModel: ("Step 3 of 5", "Checking the speech model…")
        case .downloadingModel: ("Step 3 of 5", "Downloading the speech model…")
        case .loadingModel: ("Step 3 of 5", "Loading the speech model…")
        case .transcribing: ("Step 4 of 5", "Transcribing…")
        case .labelingSpeakers: ("Step 4 of 5", "Preparing speaker labels…")
        case .writingFiles: ("Step 5 of 5", "Writing transcript.md…")
        case .extractingScreens: ("Step 1 of 2", "Extracting screenshots and screen text…")
        case .exportingBundle: ("Step 2 of 2", "Writing the export bundle…")
        }
    }
}

enum PrivacyPermission: Equatable {
    case screenRecording
    case microphone

    var accessNeededText: String {
        switch self {
        case .screenRecording: "Screen Recording access needed"
        case .microphone: "Microphone access needed"
        }
    }

    var settingsURL: URL? {
        let anchor = switch self {
        case .screenRecording: "Privacy_ScreenCapture"
        case .microphone: "Privacy_Microphone"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")
    }
}

enum AppError: LocalizedError {
    case missingRecording

    var errorDescription: String? {
        "The active recording folder is missing. Start a new recording."
    }
}
