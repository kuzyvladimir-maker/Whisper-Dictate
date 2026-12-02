import Foundation

enum DictationServerError: Error, LocalizedError {
    case timeout, connectionTimeout, cancelled, invalidResponse, emptySpeech, authProbeUnexpected
    case http(Int)
    case transport(Int)

    var errorDescription: String? {
        // Server error bodies and URLSession descriptions can contain private data.
        switch self {
        case .timeout: return "тайм-аут"
        case .connectionTimeout: return "тайм-аут соединения"
        case .cancelled: return "отменено"
        case .invalidResponse: return "некорректный ответ сервера v1"
        case .emptySpeech: return "пустой ответ при слышимой записи"
        case .authProbeUnexpected: return "сервер не подтвердил проверку авторизации пустым запросом"
        case .http(let status): return "HTTP \(status)"
        case .transport(let code): return "ошибка сети (\(code))"
        }
    }
}

final class DictationServer {
    struct Health: Decodable {
        let ok: Bool
        let engine: String
        let version: Int
    }

    struct Response: Decodable {
        struct Timing: Decodable {
            let decode: Double
            let asr: Double
            let clean: Double
            let total: Double
        }

        let text: String
        let engine: String
        let cleanup: String
        let timing: Timing

        var engineLabel: String { "server:\(engine)+\(cleanup)" }

        func deliveryText(mode: DictationMode, peak: Float, seconds: Double) throws -> String {
            let cleaned = Prompts.clean(text, mode: mode)
            if cleaned.isEmpty && Audio.isDictation(seconds: seconds, peak: peak) {
                throw DictationServerError.emptySpeech
            }
            return cleaned
        }
    }

    struct Dictation {
        let response: Response
        let roundTrip: TimeInterval
        let uploadBytes: Int

        var timingLine: String {
            let t = response.timing
            return String(format: "server timing: upload %.1f KB, decode %.3fs, asr %.3fs, clean %.3fs, total %.3fs, round-trip %.3fs",
                          Double(uploadBytes) / 1024, t.decode, t.asr, t.clean, t.total, roundTrip)
        }
    }

    private let url: URL
    private let token: String
    private let deadlineSeconds: TimeInterval
    private let cleanup: Bool
    private let transport = DictationServerTransport()

    init(url: URL, token: String, deadlineSeconds: TimeInterval, cleanup: Bool) {
        self.url = url
        self.token = token
        self.deadlineSeconds = deadlineSeconds
        self.cleanup = cleanup
    }

    deinit { transport.invalidate() }

    @discardableResult
    func health(completion: @escaping (Result<Health, DictationServerError>) -> Void) -> URLSessionTask {
        let request = URLRequest(url: url.appendingPathComponent("v1/health"))
        return transport.send(request, within: 1) { result in
            completion(result.flatMap { data, status in
                guard status == 200 else { return .failure(.http(status)) }
                guard let health = try? JSONDecoder().decode(Health.self, from: data),
                      health.ok, health.version == 1, self.validLabel(health.engine) else {
                    return .failure(.invalidResponse)
                }
                return .success(health)
            })
        }
    }

    static func requestDeadline(base: TimeInterval, audioSeconds: Double) -> TimeInterval {
        min(Settings.maximumServerDeadline, max(0.1, base + 0.12 * audioSeconds))
    }

    @discardableResult
    func dictate(audio: Data, mime: String, seconds: Double, mode: DictationMode, app: String?,
                 completion: @escaping (Result<Dictation, DictationServerError>) -> Void) -> URLSessionTask {
        let deadline = Self.requestDeadline(base: deadlineSeconds, audioSeconds: seconds)
        var request = dictateRequest(mime: mime, mode: mode, app: app, authenticated: true, cleanup: cleanup)
        // Leave time for response delivery. The server applies its own upper bound.
        request.setValue(String(Int(max(0.001, deadline - 2) * 1000)), forHTTPHeaderField: "X-Dictation-Budget-MS")
        let start = DispatchTime.now()
        return transport.send(request, audio: audio, within: deadline) { result in
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
            completion(result.flatMap { data, status in
                guard status == 200 else { return .failure(.http(status)) }
                guard let decoded = try? JSONDecoder().decode(Response.self, from: data),
                      self.validLabel(decoded.engine), self.validLabel(decoded.cleanup),
                      !decoded.text.contains(self.token) else {
                    return .failure(.invalidResponse)
                }
                return .success(Dictation(response: decoded, roundTrip: elapsed, uploadBytes: audio.count))
            })
        }
    }

    // v1 has no authenticated health endpoint. An empty request must reach auth before body validation.
    func checkAuthorization(completion: @escaping (Result<Void, DictationServerError>) -> Void) {
        let anonymous = dictateRequest(mime: "audio/wav", mode: .normal, app: nil, authenticated: false, cleanup: false)
        transport.send(anonymous, audio: Data(), within: 1.5) { result in
            switch result {
            case .success((_, 401)):
                let authenticated = self.dictateRequest(mime: "audio/wav", mode: .normal, app: nil,
                                                         authenticated: true, cleanup: false)
                self.transport.send(authenticated, audio: Data(), within: 1.5) { result in
                    completion(result.flatMap { _, status in
                        status == 400 ? .success(()) : .failure(.http(status))
                    })
                }
            case .success((_, let status)) where status >= 500:
                completion(.failure(.http(status)))
            case .success:
                completion(.failure(.authProbeUnexpected))
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    private func dictateRequest(mime: String, mode: DictationMode, app: String?,
                                authenticated: Bool, cleanup: Bool) -> URLRequest {
        var components = URLComponents(url: url.appendingPathComponent("v1/dictate"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "mode", value: mode.rawValue),
            URLQueryItem(name: "cleanup", value: cleanup ? "1" : "0"),
            URLQueryItem(name: "app", value: app ?? ""),
        ]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue(mime, forHTTPHeaderField: "Content-Type")
        if authenticated { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        return request
    }

    private func validLabel(_ value: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.:/+")
        return !value.isEmpty && value.utf8.count <= 100 && !value.contains(token)
            && value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}

// One ephemeral session shares the warmed connection across requests. The queue owns the
// timers and completion state, so a deadline and a late response cannot both finish a request.
private final class DictationServerTransport: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    typealias Completion = (Result<(Data, Int), DictationServerError>) -> Void

    private struct Pending {
        let completion: Completion
        let deadline: DispatchSourceTimer
        let connectDeadline: DispatchSourceTimer?
        var data = Data()
    }

    private let queue = DispatchQueue(label: "dictation-server", qos: .userInitiated)
    private var pending: [Int: Pending] = [:]
    private var session: URLSession!

    override init() {
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.connectionProxyDictionary = [:]
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = Settings.maximumServerDeadline
        config.timeoutIntervalForResource = Settings.maximumServerDeadline
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func invalidate() { session.invalidateAndCancel() }

    @discardableResult
    func send(_ request: URLRequest, audio: Data? = nil, within seconds: TimeInterval,
              completion: @escaping Completion) -> URLSessionTask {
        // Task creation and registration happen before resume. A non-empty upload must begin
        // within 1.5 s; after that, only the end-to-end deadline applies.
        let task: URLSessionTask
        if let audio = audio {
            task = session.uploadTask(with: request, from: audio)
        } else {
            task = session.dataTask(with: request)
        }
        let id = task.taskIdentifier
        queue.async {
            let deadline = self.timeout(seconds, task: task, error: .timeout)
            var connectDeadline: DispatchSourceTimer?
            if let audio = audio, !audio.isEmpty, seconds > 1.5 {
                connectDeadline = self.timeout(1.5, task: task, error: .connectionTimeout)
            }
            self.pending[id] = Pending(completion: completion, deadline: deadline, connectDeadline: connectDeadline)
            task.resume()
        }
        return task
    }

    private func timeout(_ seconds: TimeInterval, task: URLSessionTask, error: DictationServerError) -> DispatchSourceTimer {
        let id = task.taskIdentifier
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(deadline: .now() + seconds, leeway: .nanoseconds(0))
        timer.setEventHandler { [weak self, weak task] in
            task?.cancel()
            self?.finish(id, with: .failure(error))
        }
        timer.activate()
        return timer
    }

    private func finish(_ id: Int, with result: Result<(Data, Int), DictationServerError>) {
        guard let request = pending.removeValue(forKey: id) else { return }
        request.deadline.cancel()
        request.connectDeadline?.cancel()
        request.completion(result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesSent > 0 else { return }
        queue.async { self.pending[task.taskIdentifier]?.connectDeadline?.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        queue.async {
            let id = task.taskIdentifier
            let result: Result<(Data, Int), DictationServerError>
            if let error = error as NSError? {
                switch error.code {
                case NSURLErrorCancelled: result = .failure(.cancelled)
                case NSURLErrorTimedOut: result = .failure(.timeout)
                default: result = .failure(.transport(error.code))
                }
            } else if let http = task.response as? HTTPURLResponse {
                result = .success((self.pending[id]?.data ?? Data(), http.statusCode))
            } else {
                result = .failure(.invalidResponse)
            }
            self.finish(id, with: result)
        }
    }
}

extension DictationServerTransport: URLSessionDataDelegate {
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        queue.async {
            self.pending[dataTask.taskIdentifier]?.connectDeadline?.cancel()
            self.pending[dataTask.taskIdentifier]?.data.append(data)
        }
    }
}
