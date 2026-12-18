import CryptoKit
import Foundation
import Testing

func sha256Hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

@Suite struct ModelCatalogTests {
    @Test func catalogDefaultsExist() {
        #expect(ModelCatalog.speechModel(id: ModelCatalog.defaultSpeechModelID) != nil)
        #expect(ModelCatalog.speechModels.map(\.id) == [
            "tiny.en", "base.en", "small.en-q5_1", "medium.en-q5_0",
            "large-v3-turbo-q5_0", "large-v3-turbo", "large-v3-q5_0",
        ])
        let turbo = ModelCatalog.speechModel(id: "large-v3-turbo-q5_0")!
        #expect(turbo.file.bytes == 574041195)
        #expect(turbo.file.sha256 == "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2")
        #expect(turbo.file.url.absoluteString
            == "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin")
        #expect(!turbo.englishOnly)
        #expect(ModelCatalog.speechModel(id: "tiny.en")!.englishOnly)
        #expect(ModelCatalog.speakerSegmentation.fileName == "pyannote-segmentation-3.0.onnx")
        #expect(ModelCatalog.speakerSegmentation.bytes == 5992913)
        #expect(ModelCatalog.speakerEmbedding.fileName == "wespeaker-voxceleb-resnet34-LM.onnx")
        #expect(ModelCatalog.speakerEmbedding.sha256 == "ce2c5db3fb2c438f1d58de35577c951bc27ea0d41ef74968de4a480a1a59e39b")
    }

    /// Parity with 0.3.1, whose default was Whisper medium.en: on the parity call,
    /// whisper.cpp medium.en matched it while Turbo q5_0 added a hallucinated line.
    @Test func defaultIsMediumEnglishLikeVersion031() {
        #expect(ModelCatalog.defaultSpeechModelID == "medium.en-q5_0")
        #expect(ModelCatalog.speechModel(id: "medium.en-q5_0")!.label == "Medium (recommended)")
        #expect(ModelCatalog.speechModel(id: "large-v3-turbo-q5_0")!.label == "Turbo (fast, any language)")
    }

    @Test func legacyMapping() {
        let expected = [
            "tiny.en": "tiny.en", "tiny": "tiny.en", "base.en": "base.en", "base": "base.en",
            "small.en": "small.en-q5_1", "small": "small.en-q5_1",
            "medium.en": "medium.en-q5_0", "medium": "medium.en-q5_0",
            "turbo": "large-v3-turbo-q5_0", "large-v3-turbo": "large-v3-turbo-q5_0",
            "large-v3": "large-v3-q5_0", "large": "large-v3-q5_0", "large-v3-q5_0": "large-v3-q5_0",
        ]
        for (legacy, id) in expected { #expect(ModelCatalog.migrateLegacySpeechModel(legacy) == id) }
    }

    @Test func recommendationByMemory() {
        let gb: UInt64 = 1 << 30
        #expect(ModelCatalog.recommendedChatModel(memoryBytes: 8 * gb).name == "qwen3.5:4b")
        #expect(ModelCatalog.recommendedChatModel(memoryBytes: 16 * gb).name == "qwen3.5:9b")
        #expect(ModelCatalog.recommendedChatModel(memoryBytes: 36 * gb).name == "qwen3.5:9b")
        #expect(ModelCatalog.recommendedChatModel(memoryBytes: 48 * gb).name == "qwen3.5:35b-a3b")
    }
}

@Suite struct ModelStoreTests {
    func payload() -> Data { Data((0..<1_048_576).map { UInt8(truncatingIfNeeded: $0 &* 31) }) }

    func store() -> (ModelStore, URL) {
        let dir = tempFile("x").deletingLastPathComponent().appendingPathComponent("models", isDirectory: true)
        return (ModelStore(directory: dir, configuration: StubURLProtocol.configuration()), dir)
    }

    func file(_ base: String, _ data: Data, sha: String? = nil) -> ModelFile {
        ModelFile(fileName: "m.bin", url: URL(string: "\(base)/m.bin")!, bytes: Int64(data.count),
                  sha256: sha ?? sha256Hex(data))
    }

    @Test func installsVerifiedFile() async throws {
        let data = payload()
        let base = StubURLProtocol.host { _, _ in
            StubURLProtocol.Response(chunks: stride(from: 0, to: data.count, by: 65_536).map {
                data[$0..<min($0 + 65_536, data.count)]
            }, chunkDelay: 0.005)
        }
        let (store, dir) = store()
        let model = file(base, data)
        #expect(!store.isInstalled(model))
        let progress = ProgressLog()
        try await store.install(model) { progress.add($0) }
        #expect(store.isInstalled(model))
        #expect(try Data(contentsOf: store.location(of: model)) == data)
        #expect(progress.values.last == 1.0)
        #expect(progress.values == progress.values.sorted())
        // How often progress is reported is ProgressStepTests' job: under a parallel test
        // run URLSession may hand the stub's chunks over in one go.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".part") }
        #expect(leftovers.isEmpty)
    }

    @Test func rejectsBadChecksum() async throws {
        let data = payload()
        let base = StubURLProtocol.host { _, _ in StubURLProtocol.Response(chunks: [data]) }
        let (store, dir) = store()
        let model = file(base, data, sha: String(repeating: "0", count: 64))
        await #expect(throws: ModelStoreError.checksumMismatch("m.bin")) {
            try await store.install(model) { _ in }
        }
        #expect(!store.isInstalled(model))
        #expect((try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.isEmpty ?? true)
    }

    @Test func rejectsWrongSize() async throws {
        let data = payload()
        let base = StubURLProtocol.host { _, _ in StubURLProtocol.Response(chunks: [data.prefix(1000)]) }
        let (store, _) = store()
        await #expect(throws: ModelStoreError.sizeMismatch("m.bin")) {
            try await store.install(file(base, data)) { _ in }
        }
    }

    @Test func rejectsHTTPError() async throws {
        let base = StubURLProtocol.host { _, _ in StubURLProtocol.Response(status: 404, chunks: [Data("nope".utf8)]) }
        let (store, _) = store()
        await #expect(throws: ModelStoreError.http(404, "m.bin")) {
            try await store.install(file(base, payload())) { _ in }
        }
    }

    @Test func networkErrorPropagates() async throws {
        let base = StubURLProtocol.host { _, _ in StubURLProtocol.Response(error: URLError(.notConnectedToInternet)) }
        let (store, dir) = store()
        await #expect(throws: (any Error).self) { try await store.install(file(base, payload())) { _ in } }
        #expect((try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.isEmpty ?? true)
    }

    @Test func replacesAnOldFile() async throws {
        let data = payload()
        let base = StubURLProtocol.host { _, _ in StubURLProtocol.Response(chunks: [data]) }
        let (store, dir) = store()
        let model = file(base, data)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: store.location(of: model))
        #expect(!store.isInstalled(model))   // wrong size
        try await store.install(model) { _ in }
        #expect(store.isInstalled(model))
    }
}

/// Thread-safe progress recorder.
final class ProgressLog {
    private let lock = NSLock()
    private var storage: [Double] = []
    func add(_ value: Double) { lock.lock(); storage.append(value); lock.unlock() }
    var values: [Double] { lock.lock(); defer { lock.unlock() }; return storage }
}

@Suite struct ProgressStepTests {
    @Test func reportsEveryChunkThatAdvancesAPercent() {
        var steps = ProgressSteps(total: 1_048_576)
        let reported = (1...16).compactMap { steps.received(Int64($0) * 65_536) }
        #expect(reported.count == 16)
        #expect(reported == reported.sorted())
        #expect(reported.last == 1.0)
    }

    /// The first chunk (the download has started), then every 1% step, and always 100%
    /// even when the last step is smaller.
    @Test func skipsAdvancesUnderOnePercent() {
        var steps = ProgressSteps(total: 10_000)
        let reported = (1...10_000).compactMap { steps.received(Int64($0)) }
        #expect(reported.first == 0.0001)
        #expect(reported.count == 101)
        #expect(reported.last == 1.0)
    }

    @Test func unknownSizeReportsNothing() {
        var steps = ProgressSteps(total: 0)
        #expect(steps.received(500) == nil)
    }
}
