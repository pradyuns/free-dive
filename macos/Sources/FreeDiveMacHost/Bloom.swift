import SwiftUI

enum SessionStatus: String, CaseIterable {
    case listening = "Listening"
    case acting = "Attaching field notes"
    case clarify = "Waiting for your reply"
    case approval = "Waiting for your approval"
    case takeover = "You have control"
    case paused = "Paused"
    case privacy = "Private step · Capture off"
    case uncertain = "Couldn’t verify · Check before retrying"
    case complete = "Simulation complete"
    case draftSaved = "Draft saved"
    case stopped = "Session stopped"

    var quiet: Bool { [.takeover, .privacy, .paused, .stopped, .uncertain].contains(self) }
}

struct Bloom: View {
    let status: SessionStatus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var flower: some View {
        let waiting = status == .approval
        let center: Color = waiting ? .orange : Color(red: 0.52, green: 0.31, blue: 0.92)
        let outer: [Color] = waiting ? [.yellow, .red] : [.cyan, Color(red: 0.98, green: 0.51, blue: 0.76)]
        return ZStack {
            ForEach(0..<8, id: \.self) { i in
                Ellipse()
                    .fill(LinearGradient(colors: [outer[i % 2], center], startPoint: .topLeading, endPoint: .bottom))
                    .overlay(Ellipse().stroke(.white.opacity(0.35), lineWidth: 0.6))
                    .frame(width: 14, height: 23)
                    .rotationEffect(.degrees(12))
                    .offset(y: -10.5)
                    .rotationEffect(.degrees(Double(i) * 45))
                    .opacity(0.85)
            }
            Circle().fill(.white).frame(width: 10, height: 10).shadow(color: .white, radius: 5)
        }
        .frame(width: 44, height: 44)
        .saturation(status.quiet ? 0 : 1)
        .shadow(color: center.opacity(0.2), radius: 4, y: 2)
    }

    var body: some View {
        if reduceMotion || status.quiet {
            flower
        } else {
            flower.phaseAnimator([false, true]) { view, rotating in
                view.rotationEffect(.degrees(rotating ? 360 : 0))
            } animation: { rotating in rotating ? .linear(duration: 22) : nil }
        }
    }
}

struct SessionStrip: View {
    let status: SessionStatus
    let scope: String
    let stop: () -> Void

    var body: some View {
        VStack(spacing: 4) {
            Bloom(status: status).accessibilityHidden(true)
            HStack(spacing: 8) {
                Text(status.rawValue).font(.system(size: 12, weight: .semibold))
                Text(scope).font(.system(size: 11)).foregroundStyle(.secondary)
                Button(action: stop) {
                    Image(systemName: "stop.circle.fill").font(.system(size: 19))
                }.buttonStyle(.plain).accessibilityLabel("Stop session")
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.regularMaterial, in: Capsule())
        }
    }
}
