import Foundation

// Guard against a fallback-Gemini answer that is a fragment of the dictation.
// Incident 08.12 (Intel Lite): 78.48 s WAV, peak 0.17, HTTP 200 finish=STOP, 277 chars for
// roughly 640 chars of real speech. Nothing in the response marks such a cut, so the only
// evidence is the audio itself: how long the person actually spoke (pauses excluded).
//
// The guard never sends another paid request. A suspicious answer is either confirmed or
// replaced by the local engine, or it is not pasted and the recording stays for "Повторить".

/// Seconds of actual speech in a recording, from 20 ms energy frames with an adaptive floor.
/// Pauses, long silence before/after and isolated clicks are not counted.
struct SpeechActivity: Equatable {
    let seconds: Double          // whole recording
    let speechSeconds: Double    // voiced segments only
    let segments: Int

    static let frameSeconds = 0.02
    /// Gaps shorter than this inside a phrase (between words) stay part of the segment.
    static let bridgeSeconds = 0.25
    /// Voiced runs shorter than this (clicks, taps on the desk) are dropped.
    static let minimumSegmentSeconds = 0.12

    static func measure(_ samples: [Int16], sampleRate: Double = Recorder.sampleRate) -> SpeechActivity {
        let frame = max(1, Int(sampleRate * frameSeconds))
        let total = Double(samples.count) / sampleRate
        let count = samples.count / frame
        guard count > 0 else { return SpeechActivity(seconds: total, speechSeconds: 0, segments: 0) }
        var rms = [Float](repeating: 0, count: count)
        samples.withUnsafeBufferPointer { p in
            for i in 0..<count {
                var acc: Double = 0
                for j in (i * frame)..<((i + 1) * frame) {
                    let v = Double(p[j]) / 32768
                    acc += v * v
                }
                rms[i] = Float((acc / Double(frame)).squareRoot())
            }
        }
        let sorted = rms.sorted()
        func pct(_ q: Double) -> Float { sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))] }
        let floor = pct(0.10)
        // Loudness reference from frames above the background only, so a short phrase in a
        // long silent recording still sets it (a plain 95th percentile would land in silence).
        let above = sorted.filter { $0 > max(floor * 2, 0.001) }
        guard !above.isEmpty else { return SpeechActivity(seconds: total, speechSeconds: 0, segments: 0) }
        let loud = above[min(above.count - 1, Int(Double(above.count) * 0.95))]
        // Above the background (+10 dB) and an absolute -48 dBFS, but never so high that a
        // continuous-speech take with no real silence loses its quieter syllables.
        var threshold = max(Float(0.004), floor * 3.2, loud * 0.08)
        threshold = min(threshold, max(Float(0.004), loud * 0.25))
        if loud < threshold { return SpeechActivity(seconds: total, speechSeconds: 0, segments: 0) }

        let bridge = Int((bridgeSeconds / frameSeconds).rounded())
        let minimum = Int((minimumSegmentSeconds / frameSeconds).rounded())
        var voicedFrames = 0
        var segments = 0
        var start = -1, last = -1
        func close() {
            if start >= 0, last - start + 1 >= minimum {
                voicedFrames += last - start + 1
                segments += 1
            }
            start = -1
        }
        for i in 0..<count where rms[i] >= threshold {
            if start >= 0 && i - last - 1 > bridge { close() }
            if start < 0 { start = i }
            last = i
        }
        close()
        return SpeechActivity(seconds: total, speechSeconds: Double(voicedFrames) * frameSeconds, segments: segments)
    }
}

enum TranscriptGuard {
    /// Below this much speech the rate check is skipped: short phrases vary too much, and a
    /// short phrase followed by a long silence must go through untouched.
    static let minimumSpeechSeconds = 8.0
    /// Letters and digits per second of speech. Russian dictation is ~11-14 while voiced,
    /// fillers removed; the incident answer was about half of that. Below this the answer is
    /// only "unconfirmed": it goes to the local cross-check, it is not thrown away.
    static let minimumLettersPerSpeechSecond = 6.0
    /// Gemini drops fillers and repeats, so it may be shorter than raw local ASR, but not
    /// by this much: under 60% of the local transcript means Gemini lost part of the speech.
    static let minimumShareOfLocal = 0.6

    static func letters(_ text: String) -> Int {
        text.unicodeScalars.reduce(0) { $0 + (CharacterSet.alphanumerics.contains($1) ? 1 : 0) }
    }

    static func expectedLetters(_ activity: SpeechActivity) -> Int {
        Int((activity.speechSeconds * minimumLettersPerSpeechSecond).rounded(.up))
    }

    /// True when the text is too short for the measured amount of speech.
    static func isSuspect(_ text: String, activity: SpeechActivity) -> Bool {
        guard activity.speechSeconds >= minimumSpeechSeconds else { return false }
        return letters(text) < expectedLetters(activity)
    }

    enum Choice: Equatable { case gemini, local }

    /// Decision after the local engine has heard the same audio.
    static func resolve(gemini: String, local: String) -> Choice {
        let g = Double(letters(gemini)), l = Double(letters(local))
        return g >= l * minimumShareOfLocal ? .gemini : .local
    }

    static func describe(_ text: String, _ activity: SpeechActivity) -> String {
        String(format: "letters=%d expected>=%d speech=%.1fs of %.1fs segments=%d",
               letters(text), expectedLetters(activity), activity.speechSeconds, activity.seconds, activity.segments)
    }
}
