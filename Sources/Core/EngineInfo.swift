import CSherpa
import whisper

/// Versions of the bundled engines, for the setup check and the log.
enum EngineInfo {
    /// The whisper.cpp release vendored by scripts/fetch-vendor.sh.
    static let whisperBuild = "b5907"

    /// Initializes ggml-metal (~4 s, logs to stderr): tests and diagnostics only, never in the app.
    static func whisperSystemInfo() -> String {
        String(cString: whisper_print_system_info())
    }

    static var sherpaVersion: String {
        String(cString: SherpaOnnxGetVersionStr())
    }
}
