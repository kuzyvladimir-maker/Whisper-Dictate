import CryptoKit
import Foundation

// Local speech models run by transcribe.cpp (`transcribe-cli`, GGUF, Metal), the same engine and
// model files T3 Code / Handy use. Curated for Russian dictation; WER is the published FLEURS-ru
// figure from the transcribe.cpp catalog. Files are downloaded from huggingface.co/handy-computer
// and checked against the SHA-256 below before use.

struct SpeechModel {
    let id: String
    let title: String
    let note: String
    let filename: String
    let repo: String
    let sizeBytes: Int64
    let sha256: String
    let werRu: Double
    /// Whisper accepts a language hint; GigaAM is Russian-only and Parakeet detects the language
    /// itself (transcribe-cli rejects -l for models that don't take one).
    let takesLanguage: Bool

    var url: URL { URL(string: "https://huggingface.co/\(repo)/resolve/main/\(filename)")! }
    var sizeText: String { String(format: "%.0f МБ", Double(sizeBytes) / 1_048_576) }
}

enum SpeechModels {
    static let all: [SpeechModel] = [
        SpeechModel(id: "gigaam-v3-e2e-rnnt", title: "GigaAM v3 RNN-T",
                    note: "лучшая для русского, с пунктуацией; английский хуже",
                    filename: "gigaam-v3-e2e-rnnt-Q8_0.gguf", repo: "handy-computer/gigaam-v3-e2e-rnnt-gguf",
                    sizeBytes: 273_724_832,
                    sha256: "78d63b47723b7f8d78c6113a6ef983b5a86e2a86f6c273e1f5cb6967b1c4467a",
                    werRu: 5.35, takesLanguage: false),
        SpeechModel(id: "gigaam-v3-e2e-ctc", title: "GigaAM v3 CTC",
                    note: "только русский, самая быстрая",
                    filename: "gigaam-v3-e2e-ctc-Q8_0.gguf", repo: "handy-computer/gigaam-v3-e2e-ctc-gguf",
                    sizeBytes: 272_151_136,
                    sha256: "9ccce4750dc813a493d96ca15ee251712bedec15ac9a02fa3d2bd732f08ae5eb",
                    werRu: 5.53, takesLanguage: false),
        SpeechModel(id: "parakeet-ultra", title: "Parakeet Ultra",
                    note: "25 языков, русский + английский",
                    filename: "parakeet-ultra-Q8_0.gguf", repo: "handy-computer/parakeet-ultra-gguf",
                    sizeBytes: 740_363_168,
                    sha256: "007a59761e9258779f189df396b50d12b83bb5b79e66df4b955c230d2f2a0a59",
                    werRu: 5.63, takesLanguage: false),
        SpeechModel(id: "parakeet-tdt-0.6b-v3", title: "Parakeet TDT 0.6B v3",
                    note: "25 языков, быстрая",
                    filename: "parakeet-tdt-0.6b-v3-Q8_0.gguf", repo: "handy-computer/parakeet-tdt-0.6b-v3-gguf",
                    sizeBytes: 739_508_576,
                    sha256: "5859f77944efcd8eafa23a6350731960b2b55b2203df51f319665c807d802cc7",
                    werRu: 6.54, takesLanguage: false),
        SpeechModel(id: "whisper-large-v3-turbo", title: "Whisper Large v3 Turbo",
                    note: "99 языков, медленнее",
                    filename: "whisper-large-v3-turbo-Q8_0.gguf", repo: "handy-computer/whisper-large-v3-turbo-gguf",
                    sizeBytes: 886_381_728,
                    sha256: "257aa7ec9121c22c167d5e2c49e3e76b4ba0e6e27ebc13074eba0a80f8190220",
                    werRu: 5.93, takesLanguage: true),
    ]

    static func model(id: String) -> SpeechModel? { all.first { $0.id == id } }

    static var dir: URL { Paths.localDir.appendingPathComponent("models", isDirectory: true) }

    /// Models T3 Code already downloaded are reused read-only instead of downloading them again.
    static var t3Dir: URL { Paths.home.appendingPathComponent(".t3/userdata/speech/models", isDirectory: true) }

    /// Downloaded file for a model: ours first, then T3 Code's (same file, same SHA-256).
    static func file(for m: SpeechModel) -> String? {
        let fm = FileManager.default
        for d in [dir, t3Dir] {
            let p = d.appendingPathComponent(m.filename).path
            if let attrs = try? fm.attributesOfItem(atPath: p), (attrs[.size] as? Int64) == m.sizeBytes { return p }
        }
        return nil
    }

    static func transcribeCli() -> String? {
        let fm = FileManager.default
        let candidates = [Settings.shared.transcribeCli,
                          Bundle.main.resourceURL?.appendingPathComponent("transcribe/transcribe-cli").path ?? "",
                          Paths.localDir.appendingPathComponent("bin/transcribe-cli").path]
        return candidates.first { !$0.isEmpty && fm.isExecutableFile(atPath: $0) }
    }
}

/// One download at a time; progress and completion are reported on the main queue.
final class ModelDownloader: NSObject, URLSessionDownloadDelegate {
    static let shared = ModelDownloader()

    private(set) var current: SpeechModel?
    private(set) var progress: Double = 0
    private var completion: ((Result<String, Error>) -> Void)?
    private lazy var session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    private var task: URLSessionDownloadTask?

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ m: String) { errorDescription = m }
    }

    func start(_ m: SpeechModel, completion: @escaping (Result<String, Error>) -> Void) {
        guard current == nil else { return }
        current = m
        progress = 0
        self.completion = completion
        Log.write("model download: \(m.id) \(m.sizeText)")
        let t = session.downloadTask(with: m.url)
        task = t
        t.resume()
    }

    func cancel() { task?.cancel() }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : (current?.sizeBytes ?? 1)
        let p = Double(totalBytesWritten) / Double(max(1, total))
        DispatchQueue.main.async { self.progress = p }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let m = current else { return }
        // The temp file is deleted when this method returns: verify and move it synchronously.
        let result: Result<String, Error>
        do {
            if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
                throw Failure("HTTP \(http.statusCode)")
            }
            let sum = try SpeechModels.sha256(of: location)
            guard sum == m.sha256 else { throw Failure("контрольная сумма не совпала") }
            let fm = FileManager.default
            try fm.createDirectory(at: SpeechModels.dir, withIntermediateDirectories: true)
            let dest = SpeechModels.dir.appendingPathComponent(m.filename)
            try? fm.removeItem(at: dest)
            try fm.moveItem(at: location, to: dest)
            result = .success(dest.path)
        } catch {
            result = .failure(error)
        }
        finish(result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error { finish(.failure(error)) }
    }

    private func finish(_ result: Result<String, Error>) {
        DispatchQueue.main.async {
            guard let done = self.completion else { return }
            self.completion = nil
            self.current = nil
            self.task = nil
            done(result)
        }
    }
}

extension SpeechModels {
    static func sha256(of url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        while true {
            let chunk = h.readData(ofLength: 4 << 20)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
