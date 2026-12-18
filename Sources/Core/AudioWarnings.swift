import Foundation

/// Warnings about missing or silent tracks, shown at the top of a note.
enum AudioWarnings {
    /// Mean volume below this counts as "nothing recorded".
    static let silentDB = -60.0

    static func evaluate(tracks: SessionTracks, systemDB: Double?, micDB: Double?,
                         mixedDB: Double?) -> (warnings: [String], nothingAudible: Bool) {
        if let mixedDB, mixedDB < silentDB {
            return ([
                "The recording is silent. Check that NoteTaker is allowed under "
                + "**System Settings → Privacy & Security → Screen & System Audio "
                + "Recording** and **Microphone**, then record again.",
            ], true)
        }

        var warnings: [String] = []
        if tracks.system == nil {
            warnings.append(
                "Other participants (system audio) weren't recorded. Allow NoteTaker "
                + "under System Settings → Privacy & Security → Screen & System Audio Recording.")
        } else if let systemDB, systemDB < silentDB {
            warnings.append(
                "The other participants' audio is silent. A missing *System Audio "
                + "Recording* permission is the usual cause.")
        }
        if tracks.mic == nil {
            warnings.append(
                "Your microphone wasn't recorded. Allow NoteTaker under System "
                + "Settings → Privacy & Security → Microphone.")
        } else if let micDB, micDB < silentDB {
            warnings.append(
                "Your microphone track is silent. Check the input device in "
                + "System Settings → Sound.")
        }
        return (warnings, false)
    }
}
