import LumaCore
import SwiftUI

struct SubtitleSearchDrawer: View {
    @Bindable var session: MediaSession
    let onStartAITranscribe: () -> Void
    let onClose: () -> Void

    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @State private var keyboardScrollTrigger: Int = 0
    @State private var previews: [String: NSImage] = [:]
    @FocusState private var isSearchFocused: Bool

    private var results: [SubtitleSearchResult] {
        _ = session.searchIndexRevision
        return session.searchSubtitlesAndChapters(query: query)
    }

    var body: some View {
        let items = results
        let hasTextSubs = !session.searchSubtitlesAndChapters(query: "").isEmpty || session.hasTranslatableTextSubtitles

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))

                TextField("Search spoken words or chapters…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .foregroundStyle(.white)
                    .focused($isSearchFocused)
                    .onSubmit {
                        jumpToSelection(in: items)
                    }

                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    .buttonStyle(.plain)
                }

                Button("Close", action: onClose)
                    .buttonStyle(IINAActionButtonStyle(prominent: false))
                    .controlSize(.small)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frostedInputGroove(cornerRadius: 8)

            if !hasTextSubs {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(Color.accentColor)
                    Text("No searchable subtitles found.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.75))
                    Spacer()
                    Button("Create Subtitles from Audio") {
                        onClose()
                        onStartAITranscribe()
                    }
                    .buttonStyle(IINAActionButtonStyle(prominent: true))
                    .controlSize(.small)
                }
                .padding(.vertical, 6)
            } else if items.isEmpty {
                Text("No matching subtitles or chapters found.")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 5) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                                let isSelected = idx == min(selectedIndex, items.count - 1)
                                HStack(spacing: 10) {
                                    Group {
                                        if let img = previews[item.id] {
                                            Image(nsImage: img)
                                                .resizable()
                                                .aspectRatio(contentMode: .fill)
                                        } else {
                                            Color.white.opacity(0.06)
                                                .overlay(
                                                    Image(systemName: item.isChapter ? "bookmark.fill" : "text.quote")
                                                        .font(.system(size: 11))
                                                        .foregroundStyle(.white.opacity(0.45))
                                                )
                                        }
                                    }
                                    .frame(width: 68, height: 38)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(highlightedTitle(item.title))
                                            .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                                            .foregroundStyle(.white)
                                            .lineLimit(2)

                                        HStack(spacing: 6) {
                                            Text(formatTimestamp(item.timestamp))
                                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                                .foregroundStyle(Color.accentColor)
                                            Text(item.sourceLabel)
                                                .font(.system(size: 10))
                                                .foregroundStyle(.white.opacity(0.55))
                                        }
                                    }

                                    Spacer()
                                }
                                .id(item.id)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .background {
                                    if isSelected {
                                        RoundedRectangle(cornerRadius: 8)
                                            .fill(.white.opacity(0.14))
                                    }
                                }
                                .contentShape(Rectangle())
                                .onAppear {
                                    requestPreviewIfNeeded(for: item)
                                }
                                .onHover { hovering in
                                    if hovering {
                                        selectedIndex = idx
                                        requestPreviewIfNeeded(for: item)
                                    }
                                }
                                .onTapGesture {
                                    session.seek(to: max(0, item.timestamp - 0.5))
                                    onClose()
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 280)
                    .onChange(of: keyboardScrollTrigger) { _, _ in
                        guard items.indices.contains(selectedIndex) else { return }
                        let target = items[selectedIndex]
                        requestPreviewIfNeeded(for: target)
                        withAnimation(.easeOut(duration: 0.12)) {
                            proxy.scrollTo(target.id, anchor: .center)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 470)
        .frostedSurface(.panel, cornerRadius: 12, translucent: true)
        .onAppear {
            isSearchFocused = true
            session.ensureSearchIndexReady()
        }
        .onChange(of: session.metadata?.url) { _, _ in
            previews.removeAll()
            selectedIndex = 0
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onKeyPress(.upArrow) {
            selectedIndex = max(0, selectedIndex - 1)
            keyboardScrollTrigger &+= 1
            return .handled
        }
        .onKeyPress(.downArrow) {
            selectedIndex = min(max(0, results.count - 1), selectedIndex + 1)
            keyboardScrollTrigger &+= 1
            return .handled
        }
        .onKeyPress(.escape) {
            onClose()
            return .handled
        }
    }

    private func jumpToSelection(in items: [SubtitleSearchResult]) {
        guard !items.isEmpty else { return }
        let idx = max(0, min(items.count - 1, selectedIndex))
        session.seek(to: max(0, items[idx].timestamp - 0.5))
        onClose()
    }

    private func requestPreviewIfNeeded(for item: SubtitleSearchResult) {
        guard previews[item.id] == nil else { return }
        session.requestSearchThumbnail(at: item.timestamp) { _, img in
            guard let img else { return }
            DispatchQueue.main.async {
                previews[item.id] = img
            }
        }
    }

    private func highlightedTitle(_ title: String) -> AttributedString {
        var attributed = AttributedString(title)
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return attributed }

        var searchStart = title.startIndex
        while let match = title.range(
            of: needle,
            options: [.caseInsensitive, .diacriticInsensitive],
            range: searchStart..<title.endIndex
        ) {
            if let attrRange = Range(match, in: attributed) {
                attributed[attrRange].foregroundColor = .white
                attributed[attrRange].backgroundColor = Color.accentColor.opacity(0.38)
            }
            searchStart = match.upperBound
        }
        return attributed
    }

    private func formatTimestamp(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}
