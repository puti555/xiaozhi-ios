import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject var xz: XiaoZhi
    @State private var pulse = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            Live2DWebView(xz: xz)
                .ignoresSafeArea()

            // 顶部状态
            VStack {
                HStack(spacing: 10) {
                    Circle()
                        .fill(xz.connected ? Color.green : (xz.connecting ? Color.orange : Color.gray))
                        .frame(width: 8, height: 8)
                    Text(xz.statusText)
                        .font(.system(size: 13))
                        .foregroundColor(.white.opacity(0.75))
                        .lineLimit(2)
                        .onTapGesture { xz.restart() }
                    Spacer(minLength: 4)
                    Button {
                        xz.showSettings = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.white.opacity(0.85))
                            .padding(9)
                            .background(Circle().fill(Color.white.opacity(0.10)))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                if xz.isCapturing || xz.selfTesting {
                    HStack(spacing: 6) {
                        Image(systemName: "waveform")
                            .font(.system(size: 10, weight: .semibold))
                        Text("上行 \(xz.upFrames) 帧 · 下行 \(xz.downFrames) 帧")
                            .font(.system(size: 11, design: .monospaced))
                    }
                    .foregroundColor(.white.opacity(0.5))
                    .padding(.top, 2)
                }
                Spacer()
            }

            // 未绑定：把验证码摊到脸前，避免只看到"连接不上"
            if !xz.deviceCode.isEmpty {
                BindCard(code: xz.deviceCode) { xz.restart() }
            } else if xz.staleBindCount >= 3 && !xz.connected {
                StaleBindCard(count: xz.staleBindCount,
                              onRetry: { xz.restart() },
                              onReset: { xz.becomeNewDevice() })
            }

            // 底部字幕 + 麦克风
            VStack(spacing: 14) {
                Spacer()

                if !xz.assistantText.isEmpty {
                    ScrollViewReader { proxy in
                        ScrollView(showsIndicators: false) {
                            Text(xz.assistantText)
                                .font(.system(size: 15))
                                .foregroundColor(.white.opacity(0.92))
                                .lineSpacing(5)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id("tail")
                        }
                        .frame(maxHeight: 168)
                        .onChange(of: xz.assistantText) { _ in
                            withAnimation { proxy.scrollTo("tail", anchor: .bottom) }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.black.opacity(0.42))
                    )
                    .padding(.horizontal, 14)
                }

                if !xz.userText.isEmpty {
                    Text("我说：\(xz.userText)")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.45))
                        .lineLimit(2)
                        .padding(.horizontal, 24)
                }

                micButton
                    .padding(.bottom, 26)
            }
        }
        .sheet(isPresented: $xz.showSettings) {
            SettingsView().environmentObject(xz)
        }
        .alert(item: $xz.alert) { item in
            if item.quitButton {
                return Alert(title: Text(item.title),
                             message: Text(item.message),
                             primaryButton: .destructive(Text("退出")) { exit(0) },
                             secondaryButton: .default(Text("知道了")))
            }
            return Alert(title: Text(item.title),
                         message: Text(item.message),
                         dismissButton: .default(Text("我知道了")))
        }
    }

    private var micButton: some View {
        Button {
            xz.tapMic()
        } label: {
            ZStack {
                if xz.isCapturing {
                    Circle()
                        .stroke(Color.cyan.opacity(0.35), lineWidth: 2)
                        .frame(width: 96 + CGFloat(xz.level) * 34,
                               height: 96 + CGFloat(xz.level) * 34)
                        .blur(radius: 1)
                }
                Circle()
                    .fill(
                        LinearGradient(colors: xz.isCapturing
                                       ? [Color(red: 0.10, green: 0.62, blue: 0.82), Color(red: 0.05, green: 0.36, blue: 0.66)]
                                       : [Color.white.opacity(0.16), Color.white.opacity(0.07)],
                                       startPoint: .top, endPoint: .bottom)
                    )
                    .frame(width: 84, height: 84)
                    .overlay(Circle().stroke(Color.white.opacity(0.14), lineWidth: 1))
                Image(systemName: xz.isSpeaking ? "stop.fill" : (xz.isCapturing ? "waveform" : "mic.fill"))
                    .font(.system(size: 30, weight: .medium))
                    .foregroundColor(.white)
            }
            .animation(.easeOut(duration: 0.18), value: xz.level)
            .animation(.easeInOut(duration: 0.2), value: xz.isCapturing)
        }
        .buttonStyle(.plain)
    }
}


/// 未绑定提示卡：验证码放大 + 一键复制 + 绑定说明
struct BindCard: View {
    let code: String
    let onDone: () -> Void
    @State private var copied = false

    var body: some View {
        VStack(spacing: 12) {
            Text("还没把这台设备绑到你的账号")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.white)

            Text(code)
                .font(.system(size: 40, weight: .bold, design: .monospaced))
                .foregroundColor(.cyan)
                .kerning(6)

            Text("1. 打开 xiaozhi.me 登录\n2. 输入上面 6 位数字\n3. 绑好后这里会自动消失")
                .font(.system(size: 12.5))
                .multilineTextAlignment(.center)
                .foregroundColor(.white.opacity(0.78))
                .lineSpacing(4)

            HStack(spacing: 10) {
                Button(copied ? "已复制" : "复制验证码") {
                    UIPasteboard.general.string = code
                    copied = true
                }
                .font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(Capsule().fill(Color.white.opacity(0.14)))

                Button("我绑好了，重连") { onDone() }
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(Capsule().fill(Color.cyan.opacity(0.28)))
            }
            .foregroundColor(.white)
            .buttonStyle(.plain)
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(white: 0.07))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Color.white.opacity(0.14), lineWidth: 1))
                .shadow(color: .black.opacity(0.6), radius: 24, y: 8)
        )
        .padding(.horizontal, 30)
    }
}


/// 服务端认为"已绑定"却每次都掐线：多半是旧设备记录坏了/被删了，重置成新设备最省事
struct StaleBindCard: View {
    let count: Int
    let onRetry: () -> Void
    let onReset: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Text("这台设备在服务器上状态不对")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.white)
            Text("服务器不给你验证码（认为已绑定），但每次连上就断开（已 \(count) 次）。\n多半是控制台里这台设备的旧记录坏了或已被删。")
                .font(.system(size: 12))
                .multilineTextAlignment(.center)
                .foregroundColor(.white.opacity(0.78))
                .lineSpacing(4)
            HStack(spacing: 10) {
                Button("重试一次") { onRetry() }
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(Capsule().fill(Color.white.opacity(0.14)))
                Button("重置成新设备") { onReset() }
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(Capsule().fill(Color.orange.opacity(0.30)))
            }
            .foregroundColor(.white)
            .buttonStyle(.plain)
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(white: 0.07))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Color.white.opacity(0.14), lineWidth: 1))
                .shadow(color: .black.opacity(0.6), radius: 24, y: 8)
        )
        .padding(.horizontal, 30)
    }
}
