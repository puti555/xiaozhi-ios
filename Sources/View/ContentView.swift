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
                Spacer()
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
