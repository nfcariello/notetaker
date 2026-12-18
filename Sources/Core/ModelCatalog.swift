import Foundation

/// The models NoteTaker can download. (Task 4 adds the full catalog.)
enum ModelCatalog {
    /// Turbo on Apple silicon (fast on the GPU); Small on Intel.
    static var defaultSpeechModelID: String {
        #if arch(arm64)
        return "large-v3-turbo-q5_0"
        #else
        return "small.en-q5_1"
        #endif
    }

    /// Whisper names used by NoteTaker 0.3 (PyTorch) → whisper.cpp model ids.
    static func migrateLegacySpeechModel(_ name: String) -> String {
        switch name {
        case "tiny.en", "tiny": return "tiny.en"
        case "base.en", "base": return "base.en"
        case "small.en", "small": return "small.en-q5_1"
        case "medium.en", "medium": return "medium.en-q5_0"
        case "turbo", "large-v3-turbo": return "large-v3-turbo-q5_0"
        case "large-v3", "large": return "large-v3-q5_0"
        default: return name
        }
    }
}
