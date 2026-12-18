// Builds a synthetic two-track meeting from scripts/e2e/call.txt
// ("SPEAKER|Voice|Text" per line; ME goes on the mic track, everyone else on
// the system track) using macOS's own voices, so no real recordings are needed.
//
//   make-call <call.txt> <session-dir> <truth.tsv> [repeat]
//
// truth.tsv gets "speaker<TAB>start<TAB>end<TAB>text" for every turn.
import Foundation

let args = CommandLine.arguments
guard args.count >= 4 else {
    FileHandle.standardError.write(Data("usage: make-call <call.txt> <session-dir> <truth.tsv> [repeat]\n".utf8))
    exit(64)
}
let turns = try String(contentsOfFile: args[1], encoding: .utf8)
    .split(separator: "\n").map { $0.split(separator: "|", maxSplits: 2).map(String.init) }
    .filter { $0.count == 3 }
let session = URL(fileURLWithPath: args[2], isDirectory: true)
let repeats = args.count > 4 ? Int(args[4]) ?? 1 : 1
try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("make-call-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: scratch) }

var cache: [Int: [Float]] = [:]
func speech(_ index: Int) throws -> [Float] {
    if let hit = cache[index] { return hit }
    let url = scratch.appendingPathComponent("\(index).aiff")
    let say = Process()
    say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    say.arguments = ["-v", turns[index][1], "-o", url.path, turns[index][2]]
    try say.run()
    say.waitUntilExit()
    let samples = try AudioIO.loadMono16k(url)
    cache[index] = samples
    return samples
}

let gap = [Float](repeating: 0, count: AudioIO.sampleRate * 6 / 10)
var mic: [Float] = [], system: [Float] = [], truth = ""
for _ in 0..<repeats {
    for (index, turn) in turns.enumerated() {
        let audio = try speech(index)
        let start = Double(mic.count) / Double(AudioIO.sampleRate)
        let silence = [Float](repeating: 0, count: audio.count)
        if turn[0] == "ME" { mic += audio; system += silence } else { system += audio; mic += silence }
        mic += gap; system += gap
        let end = start + Double(audio.count) / Double(AudioIO.sampleRate)
        truth += "\(turn[0])\t\(String(format: "%.2f", start))\t\(String(format: "%.2f", end))\t\(turn[2])\n"
    }
}
try AudioIO.writeWAV16k(mic, to: session.appendingPathComponent("mic.wav"))
try AudioIO.writeWAV16k(system, to: session.appendingPathComponent("system.wav"))
try truth.write(toFile: args[3], atomically: true, encoding: .utf8)
print(String(format: "make-call: %.1f s, %d turns", Double(mic.count) / Double(AudioIO.sampleRate), turns.count * repeats))
