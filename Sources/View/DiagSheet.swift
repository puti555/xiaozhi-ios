import SwiftUI
import UIKit

/// 网络自检面板：一条链路拆成几段逐段给结果，最后给一句人话结论。
/// 用户不懂日志，让他点开、跑一次、截图发过来，就能定位断在哪。
struct DiagSheet: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var diag = NetDiagnostics.shared
    @Environment(\.dismiss) private var dismiss

    @State private var copied = false

    var body: some View {
        PanelCard(title: "网络自检", onClose: { dismiss() }) {
            if diag.running {
                HStack(spacing: 10) {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(.goldSoft)
                    Text(diag.busyStage.isEmpty ? "检测中…" : diag.busyStage)
                        .font(.footnote)
                        .foregroundColor(.white.opacity(0.8))
                }
            }

            if !model.liveLine.isEmpty {
                Text(model.liveLine)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(.white.opacity(0.6))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.05)))
            }

            if !model.frameLog.isEmpty {
                SectionBlock(title: "刚收到的内容") {
                    Text(model.frameLog.suffix(12).joined(separator: "  ·  "))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.white.opacity(0.55))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !diag.verdict.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("结论")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.goldSoft)
                    Text(diag.verdict)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(.white)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.07)))
            }

            if !diag.lines.isEmpty {
                SectionBlock(title: "逐段结果") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(diag.lines) { line in
                            HStack(alignment: .top, spacing: 8) {
                                Text(line.ok == true ? "✅" : line.ok == false ? "❌" : "·")
                                    .font(.system(size: 13))
                                Text(line.text)
                                    .font(.system(size: 13))
                                    .foregroundColor(line.ok == false ? Color(red: 1, green: 0.55, blue: 0.55)
                                                     : .white.opacity(0.88))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }

            if !model.linkStages.isEmpty {
                SectionBlock(title: "最近一次连接过程") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(model.linkStages.enumerated()), id: \.offset) { _, s in
                            Text("· \(s)")
                                .font(.system(size: 12))
                                .foregroundColor(.white.opacity(0.65))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }

            HStack(spacing: 10) {
                Button {
                    runAgain()
                } label: {
                    Text(diag.running ? "检测中…" : "重新检测")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(Color.white.opacity(diag.running ? 0.08 : 0.16)))
                }
                .disabled(diag.running)

                Button {
                    UIPasteboard.general.string = diag.copyText() + "\n" + model.linkStages.joined(separator: " / ")
                    copied = true
                } label: {
                    Text(copied ? "已复制" : "复制结果")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(.goldSoft)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(Capsule().stroke(Color.goldSoft.opacity(0.5), lineWidth: 1))
                }
                Spacer()
            }
        }
        .onAppear {
            if diag.lines.isEmpty && !diag.running { runAgain() }
        }
    }

    private func runAgain() {
        copied = false
        let server = model.otaServer.isEmpty ? AppModel.defaultOtaURL : model.otaServer
        diag.run(otaServer: server)
    }
}
