import Foundation

/// Case- and diacritic-folded search index across chapters, primary/AI subtitles, and secondary subtitles.
public enum SubtitleSearchIndex {
    public static func search(
        query: String,
        primaryCues: [SubtitleCue],
        secondaryCues: [SubtitleCue],
        chapters: [ChapterInfo],
        maxResults: Int = 80
    ) -> [SubtitleSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = max(1, maxResults)

        if trimmed.isEmpty {
            // Return chapter landmarks followed by initial dialogue cues when search opens empty.
            var results: [SubtitleSearchResult] = chapters.prefix(20).map { ch in
                SubtitleSearchResult(
                    id: "ch-\(ch.id)-\(ch.startTime)",
                    title: ch.title,
                    sourceLabel: "Chapter",
                    timestamp: max(0, ch.startTime),
                    isChapter: true
                )
            }
            for (idx, cue) in primaryCues.prefix(max(0, limit - results.count)).enumerated() where !cue.text.isEmpty {
                results.append(SubtitleSearchResult(
                    id: "p-\(idx)-\(cue.id.uuidString)",
                    title: cue.text.replacingOccurrences(of: "\n", with: " "),
                    sourceLabel: "Subtitle",
                    timestamp: cue.startTime,
                    isChapter: false
                ))
            }
            return results
        }

        let needle = fold(trimmed)
        guard !needle.isEmpty else { return [] }

        var scored: [(score: Int, result: SubtitleSearchResult)] = []

        func scoreMatch(text: String) -> Int? {
            let haystack = fold(text)
            guard let range = haystack.range(of: needle) else { return nil }
            if haystack == needle { return 300 }
            if range.lowerBound == haystack.startIndex { return 200 }
            return 100
        }

        for ch in chapters {
            if let s = scoreMatch(text: ch.title) {
                scored.append((s + 40, SubtitleSearchResult(
                    id: "ch-\(ch.id)-\(ch.startTime)",
                    title: ch.title,
                    sourceLabel: "Chapter",
                    timestamp: max(0, ch.startTime),
                    isChapter: true
                )))
            }
        }

        for (idx, cue) in primaryCues.enumerated() where !cue.text.isEmpty {
            let line = cue.text.replacingOccurrences(of: "\n", with: " ")
            if let s = scoreMatch(text: line) {
                scored.append((s, SubtitleSearchResult(
                    id: "p-\(idx)-\(cue.id.uuidString)",
                    title: line,
                    sourceLabel: "Subtitle",
                    timestamp: cue.startTime,
                    isChapter: false
                )))
            }
        }

        for (idx, cue) in secondaryCues.enumerated() where !cue.text.isEmpty {
            let line = cue.text.replacingOccurrences(of: "\n", with: " ")
            if let s = scoreMatch(text: line) {
                scored.append((s - 10, SubtitleSearchResult(
                    id: "s-\(idx)-\(cue.id.uuidString)",
                    title: line,
                    sourceLabel: "Second Subtitle",
                    timestamp: cue.startTime,
                    isChapter: false
                )))
            }
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            return lhs.result.timestamp < rhs.result.timestamp
        }

        return Array(scored.prefix(limit).map(\.result))
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}
