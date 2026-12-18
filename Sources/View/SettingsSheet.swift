import SwiftUI

struct SettingsSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var prefs = PreferencesStore.shared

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

                Toggle("自动打断", isOn: $prefs.autoBarge)
                Toggle("流式上屏", isOn: $prefs.streamReply)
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
                Text("默认连接小智服务器；可在下方手动填写自建服务器地址。")
                    .font(.footnote)
                    .foregroundColor(.white.opacity(0.65))
                TextField("服务器地址", text: Binding(
                    get: { "" }, set: { _ in }))
                .textFieldStyle(.roundedBorder)
            }

            SectionBlock(title: "关于") {
                Text("小智叨叨  v10.319 (419)")
                    .font(.footnote)
                    .foregroundColor(.white.opacity(0.65))
            }
        }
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
