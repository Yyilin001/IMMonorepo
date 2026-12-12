import SwiftUI

/// 列表搜索由外部控制展示，聊天记录页也可以单独使用输入栏。
struct InlineSearchBar: View {
    @Binding var text: String
    var isActive: Binding<Bool>? = nil
    let prompt: String
    var identifier: String? = nil

    @FocusState private var isFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
                Button(action: cancel) {
                    Text("取消")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .font(.body)
                .foregroundStyle(VisualStyle.accent)
                .accessibilityIdentifier((identifier ?? "im.inline-search") + ".cancel")
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: showsCancelButton)
        .onAppear {
            if isActive?.wrappedValue == true && text.isEmpty { isFocused = true }
        }
        .onKeyPress(.escape) {
            guard showsCancelButton else { return .ignored }
            cancel()
            return .handled
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: .imFocusInlineSearch)) { _ in
            isFocused = true
            isActive?.wrappedValue = true
        }
        #endif
    }

    private func cancel() {
        isFocused = false
        text = ""
        isActive?.wrappedValue = false
        KeyboardDismissal.dismiss()
    }
}
