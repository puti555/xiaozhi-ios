import SwiftUI

/// 自绘金窗面板：圆角深底 + 金边 + 标题栏 + 滚动区 + 底部按钮。
/// 对齐安卓 overlayShell / overlayTitleBar / overlayScroll / overlayButton，不使用系统 AlertDialog 样式。
struct PanelCard<Content: View>: View {
    let title: String
    var onClose: (() -> Void)?
    @ViewBuilder var content: Content

    var body: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(spacing: 0) {
                // 标题栏
                HStack {
                    Text(title)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(.white)
                    Spacer()
                    Button { onClose?() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.goldSoft)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .background(Color(red: 0.13, green: 0.11, blue: 0.18))

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        content
                    }
                    .padding(18)
                }
            }
            .background(Color(red: 0.10, green: 0.09, blue: 0.15))
            .cornerRadius(22)
            .overlay(
                RoundedRectangle(cornerRadius: 22)
                    .stroke(Color.goldSoft.opacity(0.5), lineWidth: 1)
            )
            .padding(24)
        }
    }
}

extension Color {
    static let goldSoft = Color(red: 0.86, green: 0.74, blue: 0.45)
}
