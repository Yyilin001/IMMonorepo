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
        HStack(spacing: 0) {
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
                    Text("取消")
                        .fixedSize()
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier(identifier + ".cancel")
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 12)
    }
}
#endif
