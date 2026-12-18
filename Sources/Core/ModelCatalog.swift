import Foundation

/// A downloadable model file, pinned by size and SHA-256.
struct ModelFile: Equatable {
    let fileName: String
    let url: URL
    let bytes: Int64
    let sha256: String
}

/// A Whisper model for whisper.cpp.
struct SpeechModel: Equatable {
    let id: String
    let label: String
    let file: ModelFile
    let englishOnly: Bool
}

/// An Ollama chat model NoteTaker suggests for a Mac with at least `minMemoryGB` of memory.
struct ChatRecommendation: Equatable {
    let name: String
    let downloadBytes: Int64
    let minMemoryGB: Int
}

/// The models NoteTaker can download.
enum ModelCatalog {
    private static func whisper(_ id: String, _ label: String, _ bytes: Int64, _ sha: String,
                                english: Bool) -> SpeechModel {
        SpeechModel(id: id, label: label, file: ModelFile(
            fileName: "ggml-\(id).bin",
            url: URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-\(id).bin")!,
            bytes: bytes, sha256: sha), englishOnly: english)
    }

    /// Whisper models offered in the app, fastest first.
    static let speechModels: [SpeechModel] = [
        whisper("tiny.en", "Tiny (fastest)", 77704715,
                "921e4cf8686fdd993dcd081a5da5b6c365bfde1162e72b08d75ac75289920b1f", english: true),
        whisper("base.en", "Base", 147964211,
                "a03779c86df3323075f5e796cb2ce5029f00ec8869eee3fdfb897afe36c6d002", english: true),
        whisper("small.en-q5_1", "Small", 190098681,
                "bfdff4894dcb76bbf647d56263ea2a96645423f1669176f4844a1bf8e478ad30", english: true),
        whisper("medium.en-q5_0", "Medium (recommended)", 539225533,
                "76733e26ad8fe1c7a5bf7531a9d41917b2adc0f20f2e4f5531688a8c6cd88eb0", english: true),
        whisper("large-v3-turbo-q5_0", "Turbo (fast, any language)", 574041195,
                "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2", english: false),
        whisper("large-v3-turbo", "Turbo, full precision", 1624555275,
                "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69", english: false),
        whisper("large-v3-q5_0", "Large v3 (most accurate)", 1081140203,
                "d75795ecff3f83b5faa89d1900604ad8c780abd5739fae406de19f23ecd98ad1", english: false),
    ]

    /// Medium (English), the model NoteTaker 0.3 used by default. On the parity
    /// test it matched 0.3's transcripts, where Turbo q5_0 made up a line on
    /// trailing silence; Turbo stays the choice for other languages.
    static let defaultSpeechModelID = "medium.en-q5_0"

    static func speechModel(id: String) -> SpeechModel? {
        speechModels.first { $0.id == id }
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

    /// pyannote segmentation 3.0, as exported for sherpa-onnx (MIT).
    static let speakerSegmentation = ModelFile(
        fileName: "pyannote-segmentation-3.0.onnx",
        url: URL(string: "https://huggingface.co/csukuangfj/sherpa-onnx-pyannote-segmentation-3-0/resolve/main/model.onnx")!,
        bytes: 5992913,
        sha256: "220ad67ca923bef2fa91f2390c786097bf305bceb5e261d4af67b38e938e1079")

    /// WeSpeaker ResNet34-LM voice embeddings (Apache-2.0). ("recongition" is the release tag's real spelling.)
    static let speakerEmbedding = ModelFile(
        fileName: "wespeaker-voxceleb-resnet34-LM.onnx",
        url: URL(string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/wespeaker_en_voxceleb_resnet34_LM.onnx")!,
        bytes: 26530589,
        sha256: "ce2c5db3fb2c438f1d58de35577c951bc27ea0d41ef74968de4a480a1a59e39b")

    /// Chat models suggested by the Mac's memory, smallest first.
    static let chatRecommendations: [ChatRecommendation] = [
        ChatRecommendation(name: "qwen3.5:4b", downloadBytes: 3_320_000_000, minMemoryGB: 0),
        ChatRecommendation(name: "qwen3.5:9b", downloadBytes: 6_550_000_000, minMemoryGB: 14),
        ChatRecommendation(name: "qwen3.5:35b-a3b", downloadBytes: 22_070_000_000, minMemoryGB: 40),
    ]

    static func recommendedChatModel(memoryBytes: UInt64) -> ChatRecommendation {
        let gigabytes = Int(memoryBytes / (1 << 30))
        return chatRecommendations.last { $0.minMemoryGB <= gigabytes } ?? chatRecommendations[0]
    }
}
