import KoroLibrary
import SwiftUI

extension WaitingStatus {
    func reportsAudioJob(liveSpeech: Bool) -> Bool {
        switch decision {
        case .waitForJob, .failed: true
        case .blocked: !liveSpeech
        default: false
        }
    }
}

struct PreparingSpeechLabel: View {
    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
                .progressViewStyle(.circular)
                .controlSize(.small)
                .accessibilityHidden(true)
            Text("Preparing speech…")
        }
    }
}

struct PreparingSpeechNotice: View {
    var body: some View {
        PreparingSpeechLabel()
            .noticeStyle()
            .allowsHitTesting(false)
    }
}

struct ReaderNotices: View {
    @Environment(PlaybackSession.self) private var session
    @ObservedObject private var ttsService = TTSService.shared
    let actions: ReaderActions
    let shownID: UUID
    let playerID: UUID

    var body: some View {
        VStack(spacing: 0) {
            if let toast = actions.toast {
                ToastText(message: toast) { actions.toast = nil }
                    .padding(.bottom, 12)
                    .allowsHitTesting(false)
            }
            persistentNotices
                #if os(macOS)
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(key: NoticeHeight.self, value: geometry.size.height)
                        }
                    }
                #endif
        }
        .animation(.spring(duration: 0.3), value: actions.toast)
    }

    #if os(macOS)
        // The default restores the scroll inset when the last persistent notice disappears.
        struct NoticeHeight: PreferenceKey {
            static let defaultValue: CGFloat = 0
            static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
                value = max(value, nextValue())
            }
        }
    #endif

    @ViewBuilder private var persistentNotices: some View {
        let active = session.entryID == playerID
        let waiting = active ? session.waitingNotice : nil
        let queued = SpeechWork.shared.isWaiting(shownID)
        let sameJob = playerID == shownID && (queued || ttsService.generatingEntryID == shownID)
        let showsProgress =
            (ttsService.isGenerating || queued)
            && !(sameJob && waiting?.reportsAudioJob(liveSpeech: session.liveSpeech != nil) == true)
        let preparing = active && session.preparingSpeech
        let hasStatus = preparing || (active && (session.failureMessage != nil || waiting != nil))
        if showsProgress || hasStatus {
            VStack(spacing: 8) {
                if showsProgress {
                    SpeechProgress(entryID: shownID)
                        .noticeStyle()
                }
                if active, let message = session.failureMessage {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .noticeStyle()
                } else if preparing {
                    PreparingSpeechNotice()
                } else if let waiting {
                    WaitingStatusView(status: waiting)
                }
            }
            .frame(maxWidth: 420)
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
    }
}

extension View {
    fileprivate func noticeStyle() -> some View {
        font(.subheadline.weight(.medium))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassEffect(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

private struct WaitingStatusView: View {
    @Environment(PlaybackSession.self) private var session
    let status: WaitingStatus

    private var symbol: String {
        switch status.decision {
        case .failed, .blocked: "exclamationmark.triangle.fill"
        case .waitForJob: status.aligning ? "waveform" : "hourglass"
        default: "info.circle"
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            Label(status.text, systemImage: symbol)
            if case .blocked = status.decision, let engine = session.liveSpeech?.settings.engine {
                ModelDownloadRow(modelID: engine.rawValue, title: engine.title)
            }
            if !status.actions.isEmpty {
                HStack {
                    ForEach(status.actions, id: \.self) { action in
                        Button(title(of: action)) { session.performWaitingAction(action) }
                            .buttonStyle(.bordered)
                    }
                }
            }
        }
        .noticeStyle()
    }

    private func title(of action: WaitingStatus.Action) -> String {
        switch action {
        case .retry: "Retry"
        case .align: "Align"
        case .fetch: "Fetch"
        }
    }
}
