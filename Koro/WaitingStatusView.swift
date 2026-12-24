import KoroLibrary
import SwiftUI

/// What a session waiting at a chapter without audio says: the job's progress or the reason it waits, and the
/// actions that apply (Retry, Align, Fetch).
struct WaitingStatusView: View {
    @Environment(PlaybackSession.self) private var session

    var body: some View {
        if let status = session.waitingStatus {
            VStack(spacing: 8) {
                Label(status.text, systemImage: status.aligning ? "waveform" : "hourglass")
                    .font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.center)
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
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassEffect(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }

    private func title(of action: WaitingStatus.Action) -> String {
        switch action {
        case .retry: "Retry"
        case .align: "Align"
        case .fetch: "Fetch"
        }
    }
}
