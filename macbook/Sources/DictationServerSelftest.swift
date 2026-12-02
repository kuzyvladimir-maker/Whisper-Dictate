import Foundation
import Network

enum DictationServerSelftest {
    static func run(samples: [Int16]) -> [(String, Bool)] {
        let audio = Audio.wav(samples)
        guard let fixture = try? LoopbackDictationServer(audio: audio), let url = fixture.start() else {
            return [("server loopback listener", false)]
        }
        defer { fixture.stop() }

        let client = DictationServer(url: url, token: fixture.token,
                                     deadlineSeconds: 0.2, cleanup: true)
        let rejected = DictationServer(url: url, token: UUID().uuidString, deadlineSeconds: 0.2, cleanup: true)
        let health = try? waitForCallback { client.health(completion: $0) }.get()
        let auth = waitForCallback { client.checkAuthorization(completion: $0) }
        let badAuth = waitForCallback { rejected.checkAuthorization(completion: $0) }

        func dictate(_ app: String, using client: DictationServer) -> Result<DictationServer.Dictation, DictationServerError> {
            waitForCallback { done in
                client.dictate(audio: audio, mime: "audio/wav", seconds: 2, mode: .email, app: app, completion: done)
            }
        }
        let valid = try? dictate("test.normal", using: client).get()
        let successfulText = try? valid?.response.deliveryText(mode: .email, peak: 0.2, seconds: 2)
        let validResponse = valid?.response.engineLabel == "server:fake-v1+fake-clean"
            && successfulText == "Синтетический ответ." && valid?.uploadBytes == audio.count

        let denied = dictate("test.normal", using: rejected)
        let timeoutStart = Date()
        let timed = dictate("test.slow", using: client)
        let elapsed = Date().timeIntervalSince(timeoutStart)
        let empty = try? dictate("test.empty", using: client).get()
        let quiet = try? empty?.response.deliveryText(mode: .email, peak: 0.005, seconds: 2)
        let emptyFallsBack = [(Float(0.015), 1.3), (Float(0.006), 0.3)].allSatisfy { peak, seconds in
            do {
                _ = try empty?.response.deliveryText(mode: .email, peak: peak, seconds: seconds)
                return false
            } catch DictationServerError.emptySpeech {
                return true
            } catch {
                return false
            }
        }

        let httpErrors = [500, 503].allSatisfy { code in
            if case .failure(.http(let status)) = dictate("test.\(code)", using: client) { return status == code }
            return false
        }
        let invalidReplies = ["test.malformed", "test.echo"].allSatisfy { app in
            if case .failure(.invalidResponse) = dictate(app, using: client) { return true }
            return false
        }
        let safeURLs = ["http://100.127.0.1:8765", "http://imac.tail.ts.net", "http://localhost:8765", "https://example.com"]
        let invalidURLs = ["http://100.128.0.1", "http://example.com", "http://100.012.0.1", "http://0x7f000001",
                           "http://100.64.0.1:65536", "http://100.64.0.1?token=value", "http://user@100.64.0.1"]

        let cancellation = waitForCallback { done in
            let task = client.dictate(audio: audio, mime: "audio/wav", seconds: 2, mode: .email, app: "test.slow",
                                      completion: done)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { task.cancel() }
        }
        let authOK: Bool
        if case .success = auth { authOK = true } else { authOK = false }
        let authDenied: Bool
        if case .failure(.http(401)) = badAuth { authDenied = true } else { authDenied = false }
        let postDenied: Bool
        if case .failure(.http(401)) = denied { postDenied = true } else { postDenied = false }
        let timedOut: Bool
        if case .failure(.timeout) = timed { timedOut = true } else { timedOut = false }
        let cancelled: Bool
        if case .failure(.cancelled) = cancellation { cancelled = true } else { cancelled = false }

        return [
            ("server health v1", health?.engine == "fake-v1" && health?.version == 1),
            ("server auth without audio (ok / 401)", authOK && authDenied),
            ("server success (query, bearer, mime, raw body, response)", validResponse),
            ("server HTTP 401", postDenied),
            ("server HTTP 500 / 503", httpErrors),
            ("server malformed JSON / credential echo rejected", invalidReplies),
            ("server URL rejects cleartext public and ambiguous addresses",
             safeURLs.allSatisfy { Settings.parseServerURL($0) != nil }
             && invalidURLs.allSatisfy { Settings.parseServerURL($0) == nil }),
            ("server deadline covers cleanup and stays capped",
             DictationServer.requestDeadline(base: Settings.minimumServerDeadline, audioSeconds: 10) >= 16
             && DictationServer.requestDeadline(base: Settings.minimumServerDeadline, audioSeconds: 600) == 60),
            ("server deadline signals fallback", timedOut && elapsed >= 0.25 && elapsed < 1.5),
            ("server empty speech: silence / audible fallback", quiet == "" && emptyFallsBack),
            ("server request cancellation", cancelled),
            ("app waits for health, Esc cancels, retry keeps the same audio",
             AppDelegate.testServerCancellation(client, audio: samples)),
        ]
    }
}

// Minimal HTTP/1.1 fixture on 127.0.0.1 and an OS-selected port. No Python or config needed.
private final class LoopbackDictationServer {
    let token = UUID().uuidString
    private let listener: NWListener
    private let queue = DispatchQueue(label: "dictation-test-http")
    private let audio: Data

    init(audio: Data) throws {
        self.audio = audio
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() -> URL? {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self = self else { connection.cancel(); return }
            connection.start(queue: self.queue)
            self.receive(connection, buffer: Data())
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 2) == .success, let port = listener.port else {
            stop()
            return nil
        }
        return URL(string: "http://127.0.0.1:\(port.rawValue)")
    }

    func stop() { listener.cancel() }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] bytes, _, atEnd, error in
            guard let self = self, error == nil else { connection.cancel(); return }
            var buffer = buffer
            if let bytes = bytes { buffer.append(bytes) }
            if let boundary = buffer.range(of: Data("\r\n\r\n".utf8)),
               let head = String(data: buffer[..<boundary.lowerBound], encoding: .utf8) {
                let headers = head.components(separatedBy: "\r\n")
                let lengthLine = headers.first { $0.lowercased().hasPrefix("content-length:") }
                let length = lengthLine.flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
                if buffer.count - boundary.upperBound >= length {
                    self.respond(connection, headers: headers, body: Data(buffer[boundary.upperBound...]))
                    return
                }
            }
            guard !atEnd, buffer.count <= 65536 else { connection.cancel(); return }
            self.receive(connection, buffer: buffer)
        }
    }

    private func respond(_ connection: NWConnection, headers: [String], body: Data) {
        let line = headers.first ?? ""
        let auth = headers.first(where: { $0.lowercased().hasPrefix("authorization:") })
        if line == "GET /v1/health HTTP/1.1", auth == nil {
            send(connection, status: "200 OK", json: #"{"ok":true,"engine":"fake-v1","version":1}"#)
            return
        }
        guard auth?.split(separator: " ", maxSplits: 1).last == "Bearer " + token else {
            send(connection, status: "401 Unauthorized", json: #"{"error":"unauthorized"}"#)
            return
        }
        guard line.hasPrefix("POST /v1/dictate?"), !body.isEmpty,
              line.hasPrefix("POST /v1/dictate?mode=email&cleanup=1&app="),
              headers.contains(where: { $0.lowercased() == "content-type: audio/wav" }), body == audio else {
            send(connection, status: "400 Bad Request", json: #"{"error":"invalid body"}"#)
            return
        }
        for code in [500, 503] where line.contains("app=test.\(code)") {
            send(connection, status: "\(code) Test Error", json: #"{"error":"fixture"}"#)
            return
        }
        if line.contains("app=test.malformed") {
            send(connection, status: "200 OK", json: "{")
            return
        }
        let text = line.contains("app=test.echo") ? token
            : line.contains("app=test.empty") ? "" : "Синтетический ответ."
        let json = #"{"text":"\#(text)","raw_text":"","engine":"fake-v1","cleanup":"fake-clean","audio_seconds":2,"timing":{"decode":0.01,"asr":0.02,"clean":0.03,"total":0.06}}"#
        if line.contains("app=test.slow") {
            queue.asyncAfter(deadline: .now() + 1) { self.send(connection, status: "200 OK", json: json) }
        } else {
            send(connection, status: "200 OK", json: json)
        }
    }

    private func send(_ connection: NWConnection, status: String, json: String) {
        let http = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(json.utf8.count)\r\nConnection: close\r\n\r\n\(json)"
        connection.send(content: Data(http.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
