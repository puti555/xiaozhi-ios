import SwiftUI

struct SettingsSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var prefs = PreferencesStore.shared
    @State private var showDiag = false

    var body: some View {
        PanelCard(title: "设置", onClose: { dismiss() }) {
            // 对话模式
            SectionBlock(title: "对话模式") {
                Picker("模式", selection: $model.mode) {
                    Text("手动单轮").tag(TalkMode.manual)
                    Text("自动连续").tag(TalkMode.auto)
                    Text("实时打断").tag(TalkMode.realtime)
                }
                .pickerStyle(.segmented)
                .onChange(of: model.mode) { m in
                    // 模式要真的记住：以前只改内存，重启又回到默认，用户以为设置没生效
                    prefs.autoTalk = (m != .manual)
                    prefs.persist()
                }

                Toggle("自动打断", isOn: $prefs.autoBarge)
                    .onChange(of: prefs.autoBarge) { on in
                        prefs.persist()
                        model.applyBargeSetting(on)
                    }
                Toggle("流式上屏", isOn: $prefs.streamReply)
                    .onChange(of: prefs.streamReply) { _ in prefs.persist() }
            }

            // 形象主题
            SectionBlock(title: "形象主题") {
                ThemeGrid()
            }

            // 按钮风格
            SectionBlock(title: "按钮风格") {
                StyleGrid()
            }

            // 字幕与颜色
            SectionBlock(title: "字幕与颜色") {
                Stepper("字幕字号：\(Int(prefs.capSize == 0 ? 18 : prefs.capSize))",
                        value: $prefs.capSize, in: 12...32)
                Toggle("边缘柔光", isOn: $prefs.edgeGlow)
            }

            // 服务器 / 绑定
            SectionBlock(title: "服务器") {
                Text("默认连小智公共服务器；自建服务器把地址填在下面，改完点「重新连接」。")
                    .font(.footnote)
                    .foregroundColor(.white.opacity(0.65))
                TextField("https://api.tenclass.net/xiaozhi/ota/", text: Binding(
                    get: { prefs.serverURL },
                    set: { prefs.serverURL = $0; prefs.persist() }))
                    .textFieldStyle(.roundedBorder)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .keyboardType(.URL)
                HStack(spacing: 10) {
                    Button("恢复默认") {
                        prefs.serverURL = AppModel.defaultOtaURL
                        prefs.persist()
                        model.forceReconnect()
                    }
                    Button("重新连接") {
                        prefs.persist()
                        model.forceReconnect()
                    }
                }
                .font(.footnote)
                Text(model.statusText)
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.6))
                Button("网络自检（连不上时点这里）") { showDiag = true }
                    .font(.footnote)
                    .foregroundColor(.goldSoft)
            }

            SectionBlock(title: "关于") {
                Text("小智叨叨  v10.353 (454)")
                    .font(.footnote)
                    .foregroundColor(.white.opacity(0.65))
            }
        }
        .sheet(isPresented: $showDiag) { DiagSheet(model: model) }
    }
}

struct SectionBlock<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.goldSoft)
            content
        }
    }
}
