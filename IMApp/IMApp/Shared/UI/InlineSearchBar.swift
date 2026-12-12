#if os(iOS)
import SwiftUI

/// 下拉搜索进入时自动聚焦，聊天记录页常驻搜索栏，允许直接浏览分类。
struct InlineSearchBar: View {
    @Binding var text: String
    var isActive: Binding<Bool>? = nil
    let prompt: String
    let identifier: String

    @State private var isEditing = false

    var body: some View {
        HStack(spacing: 4) {
            SystemListSearchBar(
                text: $text,
                prompt: prompt,
                identifier: identifier,
                mode: isActive == nil ? .persistent(isEditing: $isEditing) : .pullToSearch
            )
            if isActive != nil || isEditing || !text.isEmpty {
                Button {
                    KeyboardDismissal.dismiss()
                    text = ""
                    isActive?.wrappedValue = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 36, height: 36)
                        .modifier(SearchDismissCircleBackground())
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("取消搜索")
                .accessibilityIdentifier(identifier + ".cancel")
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 8)
    }
}

private struct SearchDismissCircleBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: .circle)
        } else {
            content.background(.secondary.opacity(0.14), in: Circle())
        }
    }
}
#endif
