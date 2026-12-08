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
///
/// The measurement errs on the short side: counting background noise as speech would make a
/// complete answer look truncated (review 08.12: Intel MacBook mic peaks 0.07-0.19 over a fan
/// at -40..-36 dBFS, steady or pulsing). So the voice threshold never drops below +8 dB over
/// the background, only frames near a clearly loud syllable count, and when speech is not
/// clearly above the background the result is marked unreliable and the guard does not judge
/// the answer at all. Too few pauses (under ~10% of the take) leave no background to measure
/// against; such takes come out as no or little speech, never as too much.
struct SpeechActivity: Equatable {
    let seconds: Double          // whole recording
    let speechSeconds: Double    // voiced segments only
    let segments: Int
    /// Speech stands clearly above the background; only then is `speechSeconds` evidence.
    var reliable = true
    /// Background (10th percentile) and loud-speech frame RMS, for --speech-check.
    var floorRMS: Float = 0
    var loudRMS: Float = 0

    static let frameSeconds = 0.02
    /// Gaps shorter than this inside a phrase (between words) stay part of the segment.
    static let bridgeSeconds = 0.25
    /// Voiced runs shorter than this (clicks, taps on the desk) are dropped.
    static let minimumSegmentSeconds = 0.12
    /// Voice threshold is at least this multiple of the background level (+8 dB).
    static let noiseMargin: Float = 2.5
    /// A counted frame is near a frame this much above the threshold and ...
    static let coreOverThreshold: Float = 2.0
    /// ... at least this share of the loud-speech level (-14 dB).
    static let coreOfLoud: Float = 0.2
    /// Loud speech must be at least this multiple of the background (+8 dB) to be measurable.
    static let minimumSignalToNoise: Float = 2.5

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
        // Above the background (+10 dB) and an absolute -48 dBFS; lowered for a continuous-speech
        // take with no real silence so its quieter syllables count, but never under +8 dB over
        // the background: noise must not become speech.
        var threshold = max(Float(0.004), floor * 3.2, loud * 0.08)
        threshold = min(threshold, max(Float(0.004), loud * 0.25))
        threshold = max(threshold, floor * noiseMargin)
        let reliable = loud >= max(floor, 0.0005) * minimumSignalToNoise
        if loud < threshold {
            return SpeechActivity(seconds: total, speechSeconds: 0, segments: 0, reliable: reliable,
                                  floorRMS: floor, loudRMS: loud)
        }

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
        // A voiced frame must sit within a bridge of a clearly loud frame (a syllable nucleus).
        // A pulsing fan crosses `threshold` on its own but not `core`, so it is not counted,
        // and next to real speech it adds at most a bridge.
        let core = max(threshold * coreOverThreshold, loud * coreOfLoud)
        if loud < core {
            // Speech never stands clearly above the background: nothing to measure.
            return SpeechActivity(seconds: total, speechSeconds: 0, segments: 0, reliable: false,
                                  floorRMS: floor, loudRMS: loud)
        }
        var nearCore = [Bool](repeating: false, count: count)
        var lastCore = -bridge - 1
        for i in 0..<count {
            if rms[i] >= core { lastCore = i }
            nearCore[i] = i - lastCore <= bridge
        }
        lastCore = count + bridge + 1
        for i in stride(from: count - 1, through: 0, by: -1) {
            if rms[i] >= core { lastCore = i }
            if lastCore - i <= bridge { nearCore[i] = true }
        }
        for i in 0..<count where rms[i] >= threshold && nearCore[i] {
            if start >= 0 && i - last - 1 > bridge { close() }
            if start < 0 { start = i }
            last = i
        }
        close()
        return SpeechActivity(seconds: total, speechSeconds: Double(voicedFrames) * frameSeconds, segments: segments,
                              reliable: reliable, floorRMS: floor, loudRMS: loud)
    }
}

enum TranscriptGuard {
    /// Below this much speech the rate check is skipped. Short dictations vary too much
    /// (self-corrections, a dictated number or a command line shrink the text a lot), a short
    /// phrase followed by a long silence must go through untouched, and the truncation this
    /// guards against (08.12, Flash-Lite on long audio) happens on long recordings.
    static let minimumSpeechSeconds = 20.0
    /// Spoken units per second of speech. Russian dictation is ~11-14 letters while voiced,
    /// fillers removed; the incident answer was about 4. Below this the answer is only
    /// "unconfirmed": it goes to the local cross-check, it is not thrown away.
    static let minimumUnitsPerSpeechSecond = 6.0
    /// Code mode folds dictated words into symbols ("нижнее подчёркивание" → "_").
    static let minimumUnitsPerSpeechSecondCode = 4.0
    /// Gemini drops fillers and repeats, so it may be shorter than raw local ASR. When the
    /// end of the speech cannot be compared word by word, under 60% of the local transcript
    /// means Gemini lost part of it.
    static let minimumShareOfLocal = 0.6
    /// The ending check: share of the local transcript's last content words found in Gemini's.
    static let minimumTailCoverage = 0.5

    /// Spoken-length estimate of a written text. A digit stands for a whole spoken number
    /// word ("25.12.2026", "$38950.45" are read out in many letters) and a symbol for a
    /// dictated word ("слэш", "стрелка"), so formatted answers are not mistaken for fragments.
    static func units(_ text: String) -> Int {
        var n = 0
        for u in text.unicodeScalars {
            if CharacterSet.letters.contains(u) { n += 1 }
            else if CharacterSet.decimalDigits.contains(u) { n += 3 }
            else if "%$€₽£№#@&_/\\|+=<>*~^→".unicodeScalars.contains(u) { n += 3 }
        }
        return n
    }

    static func minimumRate(_ mode: DictationMode) -> Double {
        mode == .code ? minimumUnitsPerSpeechSecondCode : minimumUnitsPerSpeechSecond
    }

    static func expectedUnits(_ activity: SpeechActivity, mode: DictationMode = .normal) -> Int {
        Int((activity.speechSeconds * minimumRate(mode)).rounded(.up))
    }

    /// True when the guard can judge this recording at all.
    static func applies(_ activity: SpeechActivity) -> Bool {
        activity.reliable && activity.speechSeconds >= minimumSpeechSeconds
    }

    /// True when the text is too short for the measured amount of speech.
    static func isSuspect(_ text: String, activity: SpeechActivity, mode: DictationMode = .normal) -> Bool {
        guard applies(activity) else { return false }
        return units(text) < expectedUnits(activity, mode: mode)
    }

    /// Race filter for GeminiClient: a 200 answer wins at once only if it is non-empty after
    /// cleanup and not suspect. An empty "(тишина)" from one key must not cancel the other
    /// key that is still transcribing the real speech; it is held like a fragment.
    static func accepts(_ raw: String, activity: SpeechActivity, mode: DictationMode) -> Bool {
        let text = Prompts.clean(raw, mode: mode)
        return !text.isEmpty && !isSuspect(text, activity: activity, mode: mode)
    }

    enum Choice: Equatable { case gemini, local }

    /// Decision after the local engine has heard the same audio. Length alone does not
    /// replace Gemini's formatted text: numbers written as digits, removed fillers and
    /// self-corrections make it legitimately shorter than raw ASR. What a truncated answer
    /// lacks is the END of the speech, so the last content words of the local transcript
    /// are looked up in Gemini's answer first.
    static func resolve(gemini: String, local: String, mode: DictationMode = .normal) -> Choice {
        let g = Double(units(gemini)), l = Double(units(local))
        // Code mode: Latin identifiers and symbols against raw Cyrillic words ("точка слэш")
        // cannot be compared word by word, and raw ASR is poor code; only a drastic gap counts.
        if mode == .code { return g >= l * 0.4 ? .gemini : .local }
        let tail = tailWords(local)
        if tail.count >= 3 {
            let have = Set(contentWords(gemini))
            let found = tail.filter { have.contains($0) }.count
            if Double(found) >= Double(tail.count) * minimumTailCoverage { return .gemini }
            // The ending is missing; a slightly shorter answer may still be a paraphrase.
            return g < l * 0.85 ? .local : .gemini
        }
        return g >= l * minimumShareOfLocal ? .gemini : .local
    }

    /// Words Gemini writes as digits or symbols never count as ending evidence: number and
    /// currency words, and the symbol names dictated in code mode.
    private static let formattedWords: Set<String> = ["ноль", "нуля", "нулю", "один", "одна", "одно", "одни", "двух",
        "двум", "трех", "трем", "пять", "пяти", "семь", "семи", "сорок", "сорока", "евро", "цент", "цента", "центов",
        "сотня", "сотни", "плюс", "минус", "тире", "равно", "слэш", "слеш", "дефис"]
    private static let formattedStems = ["одног", "одном", "четыр", "шест", "восем", "восьм", "девят", "десят",
        "одинн", "двена", "трина", "пятна", "семна", "двадц", "тридц", "пятьд", "семьд", "девяно", "двест", "трист",
        "пятьс", "семьс", "тысяч", "миллион", "миллиард", "процент", "доллар", "рубл", "копе", "половин",
        "точк", "запят", "стрелк", "подчеркив", "двоеточ", "скобк", "кавычк", "звездочк", "решетк", "собачк", "бэкслэш"]

    /// Lowercased word stems (first 5 letters) of words of 4+ letters, number words excluded.
    static func contentWords(_ text: String) -> [String] {
        var words: [String] = []
        var cur = ""
        func flush() {
            defer { cur = "" }
            guard cur.count >= 4 else { return }
            let w = cur.lowercased().replacingOccurrences(of: "ё", with: "е")
            if formattedWords.contains(w) || formattedStems.contains(where: { w.hasPrefix($0) }) { return }
            words.append(String(w.prefix(5)))
        }
        for ch in text {
            if ch.isLetter { cur.append(ch) } else { flush() }
        }
        flush()
        return words
    }

    /// The last quarter of the local transcript's content words (3...12 of them).
    static func tailWords(_ text: String) -> [String] {
        let words = contentWords(text)
        let n = min(words.count, min(12, max(3, words.count / 4)))
        return Array(words.suffix(n))
    }

    static func describe(_ text: String, _ activity: SpeechActivity, mode: DictationMode = .normal) -> String {
        String(format: "units=%d expected>=%d speech=%.1fs of %.1fs segments=%d%@",
               units(text), expectedUnits(activity, mode: mode), activity.speechSeconds, activity.seconds,
               activity.segments, activity.reliable ? "" : " (noisy: not judged)")
    }
}
