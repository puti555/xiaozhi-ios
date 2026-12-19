import SwiftUI

struct MainView: View {
    @ObservedObject var model = AppModel.shared
    @State private var showSettings = false
    @State private var showAccount = false
    @State private var showDiag = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            background
            edgeGlow

            VStack {
                HStack {
                    Button { showAccount = true } label: {
                        Image(systemName: "person.crop.circle")
                            .font(.system(size: 24))
                            .foregroundColor(.white.opacity(0.85))
                    }
                    Spacer()
                    Button { showSettings = true } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 22))
                            .foregroundColor(.white.opacity(0.85))
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)

                AvatarWebView(model: model)
                    .padding(.horizontal, 8)

                Spacer()

                if !model.pendingCode.isEmpty {
                    bindPanel
                        .padding(.bottom, 10)
                } else if !model.error.isEmpty {
                    // 主页只说人话：错误码、重连秒数都收进诊断面板，别拿一堆数字糊在脸上。
                    HStack(spacing: 10) {
                        Text("网络有点不稳，正在自动重连")
                            .font(.system(size: 13))
                            .foregroundColor(.white.opacity(0.5))
                        Button { showDiag = true } label: {
                            Text("诊断")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(.goldSoft.opacity(0.75))
                        }
                    }
                    .padding(.bottom, 6)
                }

                if !model.caption.isEmpty {
                    Text(model.caption)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundColor(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                        .padding(.bottom, 18)
                }

                MicButton(model: model)
                    .padding(.bottom, 6)

                if !model.homeHint.isEmpty {
                    Text(model.homeHint)
                        .font(.system(size: 13))
                        .foregroundColor(.white.opacity(0.55))
                        .padding(.bottom, 26)
                } else {
                    Spacer().frame(height: 26)
                }
            }
        }
        .onLongPressGesture(minimumDuration: 1.5) { showSettings = true }
        .onAppear {
            model.ensureMicPermission()
            if model.status != .online { model.start(server: "") }
        }
        .onChange(of: scenePhase) { phase in
            // 回前台只在真的断了才重连；正常在线就别动它，避免和后台那条连接互踢。
            if phase == .active, model.status != .online { model.start(server: "") }
        }
        .sheet(isPresented: $showSettings) { SettingsSheet(model: model) }
        .sheet(isPresented: $showAccount) { AccountSheet(model: model) }
        .sheet(isPresented: $showDiag) { DiagSheet(model: model) }
    }

    /// 未绑定设备时的绑定码面板：官方服务器要求先在控制台认领设备，否则会话会被立即关闭
    private var bindPanel: some View {
        VStack(spacing: 8) {
            Text("到 xiaozhi.me 输入下面的绑定码，绑定好会自动连上")
                .font(.footnote)
                .foregroundColor(.white.opacity(0.75))
            Text(model.pendingCode)
                .font(.system(size: 34, weight: .bold, design: .monospaced))
                .foregroundColor(Color(red: 0.96, green: 0.80, blue: 0.45))
                .tracking(4)
            Button {
                model.retryActivate()
            } label: {
                Text("我已输入验证码 · 立即重连")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .background(Capsule().fill(Color.white.opacity(0.16)))
            }
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 18).fill(Color.white.opacity(0.06)))
        .padding(.horizontal, 24)
    }

    private var background: some View {
        LinearGradient(
            colors: [Color(red: 0.10, green: 0.10, blue: 0.16),
                     Color(red: 0.16, green: 0.13, blue: 0.24)],
            startPoint: .top, endPoint: .bottom
        ).ignoresSafeArea()
    }

    private var edgeGlow: some View {
        RoundedRectangle(cornerRadius: 28)
            .stroke(model.lamp == .gray ? .clear : lampColor.opacity(0.55), lineWidth: 2)
            .padding(10)
            .ignoresSafeArea()
    }

    private var lampColor: Color {
        switch model.lamp {
        case .green: return Color(red: 0.30, green: 0.69, blue: 0.49)
        case .pink:  return Color(red: 0.96, green: 0.55, blue: 0.69)
        case .orange:return Color(red: 0.96, green: 0.65, blue: 0.14)
        case .gray:  return .gray
        }
    }
}
