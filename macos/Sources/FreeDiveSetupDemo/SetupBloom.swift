import SwiftUI

// Same petal geometry and palette as CHA-18. Keep this demo independent until #15 lands.
struct SetupBloom: View {
    let active: Bool
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var flower: some View {
        let center = Color(red: 0.52, green: 0.31, blue: 0.92)
        let outer: [Color] = [.cyan, Color(red: 0.98, green: 0.51, blue: 0.76)]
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
        .scaleEffect(size / 44)
        .frame(width: size, height: size)
        .shadow(color: center.opacity(0.2), radius: 4, y: 2)
    }

    var body: some View {
        if reduceMotion || !active {
            flower
        } else {
            flower.phaseAnimator([false, true]) { view, rotating in
                view.rotationEffect(.degrees(rotating ? 360 : 0))
            } animation: { rotating in rotating ? .linear(duration: 22) : nil }
        }
    }
}
