import SwiftUI

/// 扁平内嵌常驻搜索栏：无悬浮阴影、无立体玻璃轮廓，与列表顶部自然衔接。
struct InlineSearchBar: View {
    @Binding var text: String
    var isActive: Binding<Bool>? = nil
    let prompt: String
    var identifier: String? = nil

    @FocusState private var isFocused: Bool

    private var showsCancelButton: Bool {
        isFocused || isActive?.wrappedValue == true || !text.isEmpty
    }

    private var fieldFillColor: Color {
        #if canImport(UIKit)
        Color(uiColor: .secondarySystemFill)
        #else
        PlatformSystemColors.adaptiveRGB(light: 0xE8E8ED, dark: 0x2C2C2E)
        #endif
    }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                TextField(prompt, text: $text)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .platformAutocapitalizationDisabled()
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($isFocused)
                    .accessibilityIdentifier(identifier ?? "im.inline-search.field")

                if !text.isEmpty {
                    Button {
                        text = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索内容")
                }
            }
            .padding(.horizontal, 11)
            .frame(minHeight: 38)
            .background(fieldFillColor, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture {
                isFocused = true
            }

            if showsCancelButton {
                Button("取消") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        text = ""
                        isActive?.wrappedValue = false
                        isFocused = false
                    }
                    KeyboardDismissal.dismiss()
                }
                .buttonStyle(.plain)
                .font(.body)
                .foregroundStyle(VisualStyle.accent)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .animation(.easeInOut(duration: 0.2), value: showsCancelButton)
        .onChange(of: isFocused) { _, focused in
            if focused {
                isActive?.wrappedValue = true
            } else if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                isActive?.wrappedValue = false
            }
        }
        #if os(macOS)
        .onKeyPress(.escape) {
            guard showsCancelButton else { return .ignored }
            withAnimation(.easeInOut(duration: 0.2)) {
                text = ""
                isActive?.wrappedValue = false
                isFocused = false
            }
            return .handled
        }
        .onReceive(NotificationCenter.default.publisher(for: .imFocusInlineSearch)) { _ in
            isFocused = true
            isActive?.wrappedValue = true
        }
        #endif
    }
}
