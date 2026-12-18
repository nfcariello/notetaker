import CSherpa
import whisper

/// Versions of the bundled engines, for the setup check and the log.
enum EngineInfo {
    static func whisperSystemInfo() -> String {
        String(cString: whisper_print_system_info())
    }

    static var sherpaVersion: String {
        String(cString: SherpaOnnxGetVersionStr())
    }
}
