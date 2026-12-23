import Combine
import SwiftUI

struct FoundationLyrics: Equatable, Sendable {
    struct Line: Equatable, Sendable, Identifiable {
        let id: Int
        let text: String
        let start: Double?

        /// Only an explicit timed blank marks an instrumental passage.
        var isInstrumental: Bool {
            start != nil && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
    let lines: [Line]
    var text: String {
        lines.map(\.text).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var hasTiming: Bool { lines.contains { $0.start != nil } }

    init(lines: [Line]) { self.lines = lines }
    init(text: String) { lines = [Line(id: 0, text: text, start: nil)] }

    /// Select the latest eligible timestamp; equal timestamps use the greatest line ID.
    /// Blank timed rows remain boundaries, clearing the previous sung line.
    func activeLine(at elapsed: Double, duration: Double) -> Int? {
        guard elapsed.isFinite, elapsed >= 0 else { return nil }
        var selectedID: Int?
        var selectedStart = -Double.infinity
        for line in lines {
            guard let start = line.start, start.isFinite, start >= 0,
                start <= elapsed, duration <= 0 || start < duration
            else { continue }
            if let previousID = selectedID {
                guard start > selectedStart || (start == selectedStart && line.id > previousID)
                else { continue }
            }
            selectedID = line.id
            selectedStart = start
        }
        return selectedID
    }

    /// A row from an obsolete queue occurrence can never seek the new selection.
    func seekTarget(lineID: Int, entryID: UUID, currentEntryID: UUID?, duration: Double) -> Double?
    {
        guard entryID == currentEntryID, duration.isFinite, duration > 0,
            let line = lines.first(where: { $0.id == lineID }), !line.text.isEmpty,
            let start = line.start, start.isFinite, start >= 0, start < duration
        else { return nil }
        return start
    }
}

@MainActor
final class FoundationLyricsModel: ObservableObject {
    enum State: Equatable {
        case idle, loading, missing
        case loaded(FoundationLyrics)
        case failed(FoundationLibraryError)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var isActive = true
    private var loadTask: Task<Void, Never>?
    private var generation = 0

    /// The presentation owns the request, independent of a transient layout child's task.
    /// Explicit retirement still cancels it; reattachment never reloads a completed result.
    func load(
        item: FoundationItem, library: any FoundationLibrary,
        isCurrent: @escaping @MainActor () -> Bool
    ) async {
        guard isActive, state == .idle, isCurrent(), !Task.isCancelled else { return }
        if item.hasLyrics == false {
            state = .missing
            return
        }
        generation += 1
        let request = generation
        state = .loading
        let task = Task { [weak self] in
            defer {
                if let self, self.generation == request {
                    self.loadTask = nil
                    // Selection can change before the outgoing view observes it. A rejected
                    // result must not leave a reattached presentation waiting on a finished task.
                    if self.state == .loading { self.state = .idle }
                }
            }
            do {
                let lyrics = try await library.lyrics(for: item)
                guard let self, self.isActive, request == self.generation, isCurrent(),
                    !Task.isCancelled
                else { return }
                self.state = lyrics.map(State.loaded) ?? .missing
            } catch {
                guard let self, self.isActive, request == self.generation, isCurrent(),
                    !Task.isCancelled
                else { return }
                let failure = FoundationLibraryError.category(error)
                // A still-visible provider cancellation needs an explicit recovery action.
                self.state = .failed(failure)
            }
        }
        loadTask = task
        await task.value
    }

    /// Invalidate before hiding so a provider that ignores cancellation cannot publish.
    func cancel() {
        isActive = false
        generation += 1
        loadTask?.cancel()
        loadTask = nil
        state = .idle
    }

    func suspendForOffline() {
        guard isActive else { return }
        generation += 1
        loadTask?.cancel()
        loadTask = nil
        if case .loaded = state { return }
        if case .missing = state { return }
        state = .idle
    }

    func prepareRetry() {
        guard isActive, case .failed = state else { return }
        state = .idle
    }
}

@MainActor
struct FoundationLyricsPresentation: Identifiable {
    let id = UUID()
    let entry: FoundationQueueEntry
    let model = FoundationLyricsModel()
}

struct FoundationLyricsView: View {
    let item: FoundationItem
    let entryID: UUID
    let library: any FoundationLibrary
    @ObservedObject var player: FoundationPlayer
    @ObservedObject var model: FoundationLyricsModel
    // Sidebar glass follows appearance; artwork-backed presentations retain light text.
    var followsAppearance = false
    var availabilityChanged: (Bool) -> Void = { _ in }
    @EnvironmentObject private var connectivity: FoundationConnectivity
    @State private var retry = 0
    #if os(iOS)
        @Environment(\.dynamicTypeSize) private var dynamicTypeSize
        @ScaledMetric(relativeTo: .body) private var fullFailureHeight: CGFloat = 144
    #endif

    private var hasLoadedLyrics: Bool {
        if case .loaded = model.state { return true }
        return false
    }

    @ViewBuilder private func failureMessage(_ error: FoundationLibraryError) -> some View {
        let message = ContentUnavailableView(
            "Couldn’t load lyrics", systemImage: "exclamationmark.bubble",
            description: Text(error.localizedDescription))
        #if os(iOS)
            if error == .network && dynamicTypeSize.isAccessibilitySize {
                // The system message can scroll its explanation out of sight. Reserve room
                // for it at the current text size or show the cause above the same Retry.
                ViewThatFits(in: .vertical) {
                    message.frame(minHeight: fullFailureHeight)
                    Text("Network error")
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityValue("Couldn’t load lyrics. \(error.localizedDescription)")
                        .padding(.top, 32)
                }
            } else {
                message
            }
        #else
            message
        #endif
    }

    var body: some View {
        Group {
            if connectivity.localOnly, !hasLoadedLyrics {
                ContentUnavailableView(
                    "Lyrics unavailable offline", systemImage: "quote.bubble",
                    description: Text("Lyrics are not saved with downloaded music."))
            } else {
                switch model.state {
                case .idle, .loading:
                    ProgressView("Loading lyrics…")
                case .missing:
                    ContentUnavailableView("Lyrics unavailable", systemImage: "quote.bubble")
                case .failed(let error):
                    VStack(spacing: 16) {
                        failureMessage(error)
                        Button("Retry") {
                            model.prepareRetry()
                            retry += 1
                        }
                    }
                case .loaded(let lyrics):
                    if lyrics.hasTiming {
                        FoundationTimedLyricsView(
                            lyrics: lyrics, entryID: entryID, player: player,
                            isActive: model.isActive,
                            followsAppearance: followsAppearance)
                    } else {
                        ScrollView {
                            Text(lyrics.text)
                                .font(.system(.title2, design: .default, weight: .semibold))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .padding(.vertical)
                                .padding(.horizontal, 24)
                        }
                        .mask { FoundationPlayerContentFade() }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(followsAppearance ? Color.primary : Color.white)
        .disabled(!model.isActive)
        .allowsHitTesting(model.isActive)
        .accessibilityHidden(!model.isActive)
        .task(id: "\(retry)-\(connectivity.localOnly)") {
            if connectivity.localOnly {
                model.suspendForOffline()
                return
            }
            await model.load(item: item, library: library) { player.selectedEntryID == entryID }
        }
        .onChange(of: model.state, initial: true) { _, state in
            guard model.isActive, player.selectedEntryID == entryID else { return }
            switch state {
            case .loaded: availabilityChanged(true)
            case .missing: availabilityChanged(false)
            default: break
            }
        }
        .onChange(of: player.selectedEntryID) { _, selection in
            guard selection != entryID else { return }
            model.cancel()
        }
    }
}

private struct FoundationTimedLyricsView: View {
    let lyrics: FoundationLyrics
    let entryID: UUID
    @ObservedObject var player: FoundationPlayer
    let isActive: Bool
    let followsAppearance: Bool
    @State private var followsPlayback = true
    @State private var scrollIsIdle = true
    @State private var interaction = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    private var activeLine: Int? {
        guard player.selectedEntryID == entryID else { return nil }
        return lyrics.activeLine(at: player.elapsed, duration: player.duration)
    }

    private var followDelayID: Int? {
        isActive && !followsPlayback && scrollIsIdle && !voiceOver ? interaction : nil
    }

    var body: some View {
        let activeLine = activeLine
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(lyrics.lines) { line in
                        let target = lyrics.seekTarget(
                            lineID: line.id, entryID: entryID,
                            currentEntryID: player.selectedEntryID, duration: player.duration)
                        Group {
                            if let target {
                                Button {
                                    interaction &+= 1
                                    player.seek(to: target, entryID: entryID)
                                } label: {
                                    row(line, isCurrent: activeLine == line.id)
                                }
                                .buttonStyle(.plain)
                                .accessibilityHint("Seek to this lyric")
                                .accessibilityValue(activeLine == line.id ? "Current lyric" : "")
                                .accessibilityAddTraits(activeLine == line.id ? .isSelected : [])
                            } else {
                                row(line, isCurrent: activeLine == line.id)
                                    .accessibilityHidden(line.text.isEmpty && !line.isInstrumental)
                            }
                        }
                        .id(line.id)
                    }
                }
                .padding(.vertical)
                .padding(.horizontal, 24)
            }
            // Follow near the top, below the existing fade, on both platforms.
            .contentMargins(.top, FoundationPlayerContentFade.edgeHeight, for: .scrollContent)
            .mask { FoundationPlayerContentFade() }
            .onScrollPhaseChange { _, phase in
                scrollIsIdle = phase == .idle
                if phase == .tracking || phase == .interacting { followsPlayback = false }
            }
            .task(id: followDelayID) {
                guard let delayID = followDelayID else { return }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard !Task.isCancelled, followDelayID == delayID,
                    player.selectedEntryID == entryID
                else { return }
                followsPlayback = true
                if let currentLine = self.activeLine {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                        proxy.scrollTo(currentLine, anchor: .top)
                    }
                }
            }
            .onChange(of: activeLine, initial: true) { _, line in
                guard followsPlayback, !voiceOver, let line else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                    proxy.scrollTo(line, anchor: .top)
                }
            }
            .overlay(alignment: .bottom) {
                if !followsPlayback || voiceOver {
                    Button("Follow current lyric") {
                        followsPlayback = true
                        if let activeLine {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                                proxy.scrollTo(activeLine, anchor: .top)
                            }
                        }
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 12)
                }
            }
        }
    }

    private func row(_ line: FoundationLyrics.Line, isCurrent: Bool) -> some View {
        Text(line.isInstrumental ? "•••" : (line.text.isEmpty ? " " : line.text))
            .accessibilityLabel(line.isInstrumental ? "Instrumental" : line.text)
            .font(.system(.title2, design: .default, weight: isCurrent ? .bold : .semibold))
            .lineSpacing(4)
            .foregroundStyle(
                (followsAppearance ? Color.primary : Color.white).opacity(isCurrent ? 1 : 0.5)
            )
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }
}

struct FoundationPlayerContentFade: View {
    static let edgeHeight: CGFloat = 24

    var body: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .white], startPoint: .top, endPoint: .bottom)
                .frame(height: Self.edgeHeight)
            Rectangle().fill(.white)
            LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: Self.edgeHeight)
        }
    }
}

/// Keep the familiar lyrics mark; a slash distinguishes confirmed absence from loading/errors.
struct FoundationLyricsIcon: View {
    var unavailable: Bool = false
    var body: some View {
        Image(systemName: "quote.bubble")
            .overlay {
                if unavailable {
                    Image(systemName: "line.diagonal").fontWeight(.bold).scaleEffect(1.25)
                }
            }
            .opacity(unavailable ? 0.4 : 1)
            .accessibilityHidden(true)
    }
}
