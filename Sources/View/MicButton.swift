import SwiftUI

/// 麦克风圆钮：灯色随状态，手势对齐规格 10。
struct MicButton: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ZStack {
            Circle()
                .fill(lampColor)
                .frame(width: 88, height: 88)
                .shadow(color: lampColor.opacity(0.45), radius: 18)
            Image(systemName: "mic.fill")
                .font(.system(size: 34, weight: .semibold))
                .foregroundColor(.white)
        }
        .simultaneousGesture(TapGesture().onEnded { model.tapMic() })
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.5).onEnded { _ in model.togglePause() }
        )
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 2.0).onEnded { _ in model.forceReconnect() }
        )
    }

    private var lampColor: Color {
        switch model.lamp {
        case .green: return Color(red: 0.30, green: 0.69, blue: 0.49)
        case .pink:  return Color(red: 0.96, green: 0.55, blue: 0.69)
        case .orange:return Color(red: 0.96, green: 0.65, blue: 0.14)
        case .gray:  return Color(red: 0.60, green: 0.63, blue: 0.65)
        }
    }
}
