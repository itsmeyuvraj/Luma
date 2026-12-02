@preconcurrency import AVFoundation
import Foundation
@preconcurrency import Speech
@preconcurrency import Translation

public enum SubtitleAIError: Error, LocalizedError {
    case requiresNewerMacOS(String)
    case unsupportedSpeechLocale(String)
    case translationUnavailable(String)
    case emptyTranscription

    public var errorDescription: String? {
        switch self {
        case .requiresNewerMacOS(let msg): return msg
        case .unsupportedSpeechLocale(let id): return "On-device speech recognition is not supported for \(id)."
        case .translationUnavailable(let msg): return msg
        case .emptyTranscription: return "No spoken dialogue was detected in the audio track."
        }
    }
}

public struct LanguageOption: Identifiable, Hashable, Sendable {
    public let id: String
    public let displayName: String
    public let isInstalled: Bool

    public init(id: String, displayName: String, isInstalled: Bool) {
        self.id = id
        self.displayName = displayName
        self.isInstalled = isInstalled
    }
}

public struct SubtitleAIProgress: Sendable, Equatable {
    public let stage: String
    public let fraction: Double?

    public init(stage: String, fraction: Double? = nil) {
        self.stage = stage
        self.fraction = fraction
    }
}

public enum LiveSubtitleEvent: Sendable {
    case volatile(SubtitleCue)
    case finalized([SubtitleCue])
}

public enum SubtitleAIService {
    public static func supportedTranscriptionLocales() async -> [LanguageOption] {
        guard #available(macOS 26.0, *) else {
            return [LanguageOption(id: "en-US", displayName: "English (United States)", isInstalled: false)]
        }
        let supported = await SpeechTranscriber.supportedLocales
        let installedIDs = Set(await SpeechTranscriber.installedLocales.map(\.identifier))
        let displayLocale = Locale.current
        return supported.map { loc in
            let name = displayLocale.localizedString(forIdentifier: loc.identifier) ?? loc.identifier
            return LanguageOption(
                id: loc.identifier,
                displayName: name,
                isInstalled: installedIDs.contains(loc.identifier)
            )
        }
        .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    public static func supportedTranslationTargets(from sourceIdentifier: String = "en") async -> [LanguageOption] {
        guard #available(macOS 15.0, *) else { return [] }
        let availability = LanguageAvailability()
        let supported = await availability.supportedLanguages
        let sourceLang = Locale.Language(identifier: sourceIdentifier)
        let displayLocale = Locale.current

        var options: [LanguageOption] = []
        var seen = Set<String>()
        for lang in supported {
            let id = lang.minimalIdentifier
            if seen.contains(id) { continue }
            seen.insert(id)
            let status = await availability.status(from: sourceLang, to: lang)
            let name = displayLocale.localizedString(forIdentifier: id) ?? id
            options.append(LanguageOption(id: id, displayName: name, isInstalled: status == .installed))
        }
        return options.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    /// Streams real-time progressive (volatile) and finalized subtitle cues directly from FFmpeg PCM buffers
    /// starting at `startSeconds` with zero full-file pre-extraction wait.
    public static func liveSubtitleStream(
        from mediaURL: URL,
        audioStreamIndex: Int32 = -1,
        startSeconds: TimeInterval = 0,
        localeIdentifier: String,
        maxAheadSeconds: (@Sendable () -> TimeInterval?)? = nil
    ) -> AsyncThrowingStream<LiveSubtitleEvent, Error> {
        AsyncThrowingStream { continuation in
            let runner = Task.detached(priority: .userInitiated) {
                guard #available(macOS 26.0, *) else {
                    continuation.finish(throwing: SubtitleAIError.requiresNewerMacOS(
                        "Real-time SpeechAnalyzer transcription requires macOS 26.0 or newer."
                    ))
                    return
                }

                do {
                    let requested = Locale(identifier: localeIdentifier)
                    guard let matchedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
                        throw SubtitleAIError.unsupportedSpeechLocale(localeIdentifier)
                    }

                    let transcriber = SpeechTranscriber(
                        locale: matchedLocale,
                        preset: .timeIndexedProgressiveTranscription
                    )

                    let status = await AssetInventory.status(forModules: [transcriber])
                    if status == .unsupported {
                        throw SubtitleAIError.unsupportedSpeechLocale(localeIdentifier)
                    }
                    if status != .installed {
                        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                            try await request.downloadAndInstall()
                        }
                    }

                    let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
                    let (inputStream, inputCont) = AsyncStream<AnalyzerInput>.makeStream()
                    let analyzer = SpeechAnalyzer(modules: [transcriber])
                    try await analyzer.prepareToAnalyze(in: targetFormat)

                    let feedTask = Task.detached(priority: .userInitiated) {
                        defer { inputCont.finish() }
                        try AudioTrackExtractor.streamMono16kS16Buffers(
                            from: mediaURL,
                            preferredStreamIndex: audioStreamIndex,
                            startSeconds: startSeconds,
                            targetFormat: targetFormat,
                            maxAheadSeconds: maxAheadSeconds
                        ) { pcmBuf, cmTime in
                            if Task.isCancelled { return false }
                            inputCont.yield(AnalyzerInput(buffer: pcmBuf, bufferStartTime: cmTime))
                            return true
                        }
                    }

                    let analyzeTask = Task.detached(priority: .userInitiated) {
                        _ = try await analyzer.analyzeSequence(inputStream)
                        try await analyzer.finalizeAndFinishThroughEndOfInput()
                    }

                    for try await result in transcriber.results {
                        try Task.checkCancellation()
                        if result.isFinal {
                            let finalized = cuesFromTranscriptionResult(result)
                            if !finalized.isEmpty {
                                continuation.yield(.finalized(finalized))
                            }
                        } else if let volatileCue = volatileCueFromTranscriptionResult(result) {
                            continuation.yield(.volatile(volatileCue))
                        }
                    }

                    try await feedTask.value
                    try await analyzeTask.value
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { _ in
                runner.cancel()
            }
        }
    }

    /// Generates time-indexed subtitle cues locally on Apple Silicon Neural Engine from an audio file.
    public static func transcribeAudioFile(
        at audioURL: URL,
        localeIdentifier: String,
        onPartialCues: (@Sendable ([SubtitleCue]) -> Void)? = nil
    ) async throws -> [SubtitleCue] {
        guard #available(macOS 26.0, *) else {
            throw SubtitleAIError.requiresNewerMacOS("On-device SpeechAnalyzer transcription requires macOS 26.0 or newer.")
        }

        let requested = Locale(identifier: localeIdentifier)
        guard let matchedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
            throw SubtitleAIError.unsupportedSpeechLocale(localeIdentifier)
        }

        let transcriber = SpeechTranscriber(locale: matchedLocale, preset: .timeIndexedProgressiveTranscription)

        let status = await AssetInventory.status(forModules: [transcriber])
        if status == .unsupported {
            throw SubtitleAIError.unsupportedSpeechLocale(localeIdentifier)
        }
        if status != .installed {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        }

        let audioFile = try AVAudioFile(forReading: audioURL)

        let collectorTask = Task<[SubtitleCue], Error> {
            var allCues: [SubtitleCue] = []
            for try await result in transcriber.results {
                try Task.checkCancellation()
                guard result.isFinal else { continue }
                let segmentCues = cuesFromTranscriptionResult(result)
                if !segmentCues.isEmpty {
                    allCues.append(contentsOf: segmentCues)
                    onPartialCues?(allCues)
                }
            }
            return allCues
        }

        let analyzer = try await SpeechAnalyzer(inputAudioFile: audioFile, modules: [transcriber], finishAfterFile: true)
        do {
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        } catch {
            // If file already reached end cleanly, let collectorTask drain remaining results.
            _ = error
        }

        let cues = try await collectorTask.value
        guard !cues.isEmpty else {
            throw SubtitleAIError.emptyTranscription
        }
        return cues
    }

    /// Translates subtitle cues locally using Apple's on-device Translation framework.
    public static func translateCues(
        _ cues: [SubtitleCue],
        from sourceIdentifier: String,
        to targetIdentifier: String,
        existingSession: AnyObject? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> [SubtitleCue] {
        guard !cues.isEmpty else { return [] }
        guard #available(macOS 15.0, *) else {
            throw SubtitleAIError.requiresNewerMacOS("On-device Translation requires macOS 15.0 or newer.")
        }

        let session: TranslationSession
        if let provided = existingSession as? TranslationSession {
            session = provided
        } else if #available(macOS 26.0, *) {
            let sourceLang = Locale.Language(identifier: sourceIdentifier)
            let targetLang = Locale.Language(identifier: targetIdentifier)
            let status = await LanguageAvailability().status(from: sourceLang, to: targetLang)
            guard status == .installed else {
                throw SubtitleAIError.translationUnavailable(
                    "Offline language pack for \(sourceIdentifier) → \(targetIdentifier) needs download via System Translation prompt."
                )
            }
            session = TranslationSession(installedSource: sourceLang, target: targetLang)
        } else {
            throw SubtitleAIError.translationUnavailable("Direct translation session requires macOS 26.0+ or SwiftUI translationTask.")
        }

        var translated: [SubtitleCue] = []
        translated.reserveCapacity(cues.count)

        let batchSize = 35
        var idx = 0
        while idx < cues.count {
            try Task.checkCancellation()
            let end = min(cues.count, idx + batchSize)
            let slice = Array(cues[idx..<end])
            let requests = slice.enumerated().map { offset, cue in
                TranslationSession.Request(sourceText: cue.text, clientIdentifier: String(offset))
            }

            let responses = try await session.translations(from: requests)
            var byId: [String: String] = [:]
            for r in responses {
                if let cid = r.clientIdentifier {
                    byId[cid] = r.targetText
                }
            }

            for (offset, orig) in slice.enumerated() {
                let newText = byId[String(offset)] ?? orig.text
                translated.append(SubtitleCue(startTime: orig.startTime, endTime: orig.endTime, text: newText))
            }

            idx = end
            onProgress?(Double(idx) / Double(cues.count))
        }

        return translated
    }

    public static func formatSRT(cues: [SubtitleCue]) -> String {
        var lines: [String] = []
        for (idx, cue) in cues.enumerated() where !cue.text.isEmpty {
            lines.append("\(idx + 1)")
            lines.append("\(formatSRTTimestamp(cue.startTime)) --> \(formatSRTTimestamp(cue.endTime))")
            lines.append(cue.text)
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    public static func formatBilingualSRT(primary: [SubtitleCue], secondary: [SubtitleCue]) -> String {
        var lines: [String] = []
        let filteredPrimary = primary.filter { !$0.text.isEmpty }
        for (idx, cue) in filteredPrimary.enumerated() {
            let mid = (cue.startTime + cue.endTime) * 0.5
            let secMatch = secondary.first(where: { !$0.text.isEmpty && mid >= $0.startTime && mid <= $0.endTime })
                ?? secondary.first(where: { !$0.text.isEmpty && abs($0.startTime - cue.startTime) <= 0.6 })
            lines.append("\(idx + 1)")
            lines.append("\(formatSRTTimestamp(cue.startTime)) --> \(formatSRTTimestamp(cue.endTime))")
            if let secMatch, secMatch.text != cue.text {
                lines.append("\(secMatch.text)\n\(cue.text)")
            } else {
                lines.append(cue.text)
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    @discardableResult
    public static func saveSRT(cues: [SubtitleCue], nextTo videoURL: URL, languageCode: String) -> URL? {
        writeSRTString(formatSRT(cues: cues), nextTo: videoURL, suffix: languageCode, isEmpty: cues.isEmpty)
    }

    @discardableResult
    public static func saveBilingualSRT(
        primary: [SubtitleCue],
        secondary: [SubtitleCue],
        nextTo videoURL: URL,
        languageCode: String
    ) -> URL? {
        let formatted = formatBilingualSRT(primary: primary, secondary: secondary)
        return writeSRTString(formatted, nextTo: videoURL, suffix: "\(languageCode).bilingual", isEmpty: primary.isEmpty)
    }

    private static func writeSRTString(_ content: String, nextTo videoURL: URL, suffix: String, isEmpty: Bool) -> URL? {
        guard videoURL.isFileURL, !isEmpty, !content.isEmpty else { return nil }
        let safeSuffix = suffix
            .replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: "/", with: "-")
        let outURL = videoURL
            .deletingPathExtension()
            .appendingPathExtension(safeSuffix)
            .appendingPathExtension("srt")
        do {
            try content.write(to: outURL, atomically: true, encoding: .utf8)
            return outURL
        } catch {
            return nil
        }
    }

    @available(macOS 26.0, *)
    private static func volatileCueFromTranscriptionResult(_ result: SpeechTranscriber.Result) -> SubtitleCue? {
        let raw = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        // Keep live progressive captions to the trailing ~76 characters so text never overflows screen.
        let display: String
        if raw.count > 78 {
            let tail = raw.suffix(76)
            if let spaceIdx = tail.firstIndex(of: " ") {
                display = "…" + String(tail[tail.index(after: spaceIdx)...])
            } else {
                display = "…" + String(tail)
            }
        } else {
            display = raw
        }
        let s = max(0.0, result.range.start.seconds)
        let e = max(s + 3.0, result.range.end.seconds + 1.0)
        return SubtitleCue(startTime: s, endTime: e, text: display)
    }

    @available(macOS 26.0, *)
    private static func cuesFromTranscriptionResult(_ result: SpeechTranscriber.Result) -> [SubtitleCue] {
        let fullText = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fullText.isEmpty else { return [] }

        let defaultStart = max(0.0, result.range.start.seconds)
        let defaultEnd = max(defaultStart + 0.5, result.range.end.seconds)

        // Collect word/token runs with audioTimeRange so long utterances split into comfortable 2-line captions.
        var chunks: [(text: String, start: TimeInterval, end: TimeInterval)] = []
        var curText = ""
        var curStart: TimeInterval?
        var curEnd: TimeInterval = defaultStart

        for run in result.text.runs {
            let piece = String(result.text[run.range].characters)
            let range = run.audioTimeRange
            let runStart = range.map { max(0.0, $0.start.seconds) } ?? curEnd
            let runEnd = range.map { max(runStart + 0.05, $0.end.seconds) } ?? (runStart + 0.3)

            if curStart == nil {
                curStart = runStart
            }

            let candidateLen = curText.count + piece.count
            let candidateDur = runEnd - (curStart ?? runStart)
            let endsSentence = piece.last.map { ".!?。！？".contains($0) } ?? false

            if !curText.trimmingCharacters(in: .whitespaces).isEmpty && (candidateLen > 74 || candidateDur > 4.8) {
                chunks.append((curText.trimmingCharacters(in: .whitespacesAndNewlines), curStart ?? defaultStart, max((curStart ?? defaultStart) + 0.4, curEnd)))
                curText = piece
                curStart = runStart
                curEnd = runEnd
            } else {
                curText += piece
                curEnd = max(curEnd, runEnd)
            }

            if endsSentence && curText.count >= 28 {
                chunks.append((curText.trimmingCharacters(in: .whitespacesAndNewlines), curStart ?? defaultStart, max((curStart ?? defaultStart) + 0.4, curEnd)))
                curText = ""
                curStart = nil
            }
        }

        let remaining = curText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !remaining.isEmpty {
            let s = curStart ?? defaultStart
            let e = max(s + 0.5, curEnd > s ? curEnd : defaultEnd)
            chunks.append((remaining, s, e))
        }

        if chunks.isEmpty {
            return [SubtitleCue(startTime: defaultStart, endTime: defaultEnd, text: fullText)]
        }

        return chunks
            .filter { !$0.text.isEmpty }
            .map { SubtitleCue(startTime: $0.start, endTime: $0.end, text: $0.text) }
    }

    private static func formatSRTTimestamp(_ seconds: TimeInterval) -> String {
        let clamped = max(0.0, seconds)
        let totalMillis = Int((clamped * 1000.0).rounded())
        let h = totalMillis / 3_600_000
        let m = (totalMillis % 3_600_000) / 60_000
        let s = (totalMillis % 60_000) / 1000
        let ms = totalMillis % 1000
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, ms)
    }
}
