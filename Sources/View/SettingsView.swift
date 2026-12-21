import SwiftUI
import UIKit

struct SettingsView: View {
    @EnvironmentObject var xz: XiaoZhi
    @Environment(\.dismiss) private var dismiss
    @State private var showResetMac = false

    var body: some View {
        NavigationView {
            Form {
                Section {
                    Toggle("连接虾哥服", isOn: $xz.useTenclass)
                    Text("启用虾哥服后下面设置无效")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                } header: {
                    Text("服务器")
                }

                Section {
                    HStack {
                        Text("服务器地址")
                        Spacer()
                        TextField("wss://", text: $xz.wsAddr)
                            .multilineTextAlignment(.trailing)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                            .foregroundColor(xz.useTenclass ? .secondary : .primary)
                            .disabled(xz.useTenclass)
                    }
                    HStack {
                        Text("OTA 地址")
                        Spacer()
                        TextField("https://", text: $xz.otaAddr)
                            .multilineTextAlignment(.trailing)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                            .foregroundColor(xz.useTenclass ? .secondary : .primary)
                            .disabled(xz.useTenclass)
                    }
                    HStack {
                        Text("MAC 地址")
                        Spacer()
                        TextField("02:00:00:00:00:00", text: $xz.macAddr)
                            .multilineTextAlignment(.trailing)
                            .autocapitalization(.allCharacters)
                            .disableAutocorrection(true)
                    }
                    Button("重新生成 MAC（等于换一台新设备）") {
                        showResetMac = true
                    }
                    .foregroundColor(.orange)
                } header: {
                    Text("连接设置")
                }

                Section {
                    Picker("对话模式", selection: Binding(
                        get: { xz.realTimeMode },
                        set: { xz.realTimeMode = $0 }
                    )) {
                        Text("经典模式").tag(false)
                        Text("实时模式").tag(true)
                    }
                    .pickerStyle(.segmented)
                    Text(xz.realTimeMode
                         ? "实时模式：点一次按钮持续聆听，说完自动结束并回答。"
                         : "经典模式：点一次开始说话，再说一次结束并等回答。")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)

                    HStack {
                        Image(systemName: "speaker.wave.2.fill")
                            .foregroundColor(.secondary)
                        Slider(value: $xz.volume, in: 0...1)
                    }
                } header: {
                    Text("声音")
                }

                if !xz.deviceCode.isEmpty {
                    Section {
                        Text("请登录控制台输入验证码")
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                        Text(xz.deviceCode)
                            .font(.system(size: 30, weight: .bold, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 4)
                        TextField("绑定成功后会自动连上", text: $xz.activationInput)
                            .autocapitalization(.allCharacters)
                            .disableAutocorrection(true)
                    } header: {
                        Text("设备绑定")
                    }
                }

                Section {
                    NavigationLink(destination: DiagView()) {
                        Text("连接诊断（出问题先看这里）")
                    }
                } header: {
                    Text("诊断")
                }

                Section {
                    Button("语音自检（不用麦克风，验证整条音频链）") {
                        xz.selfTest()
                        dismiss()
                    }
                    Button("连接 / 重连") { xz.restart() }
                    Button("断开") {
                        xz.stop()
                        xz.statusText = "已断开"
                    }
                    .foregroundColor(.red)
                } header: {
                    Text("操作")
                }

                Section {
                    Button("发送文字（快捷指令）") {
                        openURL("shortcuts://run-shortcut?name=%E5%B0%8F%E6%99%BA&input=text&text=")
                    }
                    Button("支持我") {
                        openURL("https://huihongcloud.com/xiaozhi/support_me.html")
                    }
                } header: {
                    Text("拓展")
                } footer: {
                    Text("先在「快捷指令」里建一个名为「小智」的快捷指令，即可把任意文字发给它。")
                }

                Section {
                    HStack {
                        Text("版本")
                        Spacer()
                        Text("\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.2.0")")
                            .foregroundColor(.secondary)
                    }
                    Text("形象：Live2D 雫（Hiyori）")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                } header: {
                    Text("关于")
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .alert(isPresented: $showResetMac) {
                Alert(title: Text("重新生成 MAC？"),
                      message: Text("服务器会把新 MAC 当成一台新设备，需要重新绑定验证码。"),
                      primaryButton: .destructive(Text("重新生成")) {
                          DeviceIdentity.shared.reset()
                          xz.macAddr = DeviceIdentity.shared.deviceId
                          xz.restart()
                      },
                      secondaryButton: .cancel(Text("取消")))
            }
        }
    }

    private func openURL(_ s: String) {
        guard let url = URL(string: s) else { return }
        UIApplication.shared.open(url)
    }
}


/// 连接诊断：把最近的状态、OTA、握手、关闭码摊开，可一键复制或直接截图
struct DiagView: View {
    @EnvironmentObject var xz: XiaoZhi
    @State private var text = ""
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                Text(text)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .textSelection(.enabled)
            }
            Divider()
            HStack(spacing: 12) {
                Button(copied ? "已复制" : "复制全部") {
                    UIPasteboard.general.string = text
                    copied = true
                }
                Button("刷新") { text = header() + Diag.dump() }
            }
            .padding(12)
        }
        .navigationTitle("连接诊断")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { text = header() + Diag.dump() }
        .onChange(of: xz.statusText) { _ in text = header() + Diag.dump() }
    }

    private func header() -> String {
        """
        App 1.2.0  iOS \(UIDevice.current.systemVersion)
        MAC=\(xz.macAddr)  绑定码=\(xz.deviceCode.isEmpty ? "（无，设备可能已绑定）" : xz.deviceCode)
        状态=\(xz.statusText)  已连=\(xz.connected)  服务=\(xz.useTenclass ? "虾哥" : xz.wsAddr)
        ----------
        """
    }
}
