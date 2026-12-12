#if os(iOS)
import SwiftUI
import UIKit

/// 使用独立于导航栏的系统搜索框，避免多个标签页共享搜索状态。
struct SystemListSearchBar: UIViewRepresentable {
    enum Mode {
        case pullToSearch
        case persistent(isEditing: Binding<Bool>)
    }

    @Binding var text: String
    let prompt: String
    let identifier: String
    let mode: Mode

    final class SearchBar: UISearchBar {
        fileprivate var wantsInitialFocus = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, wantsInitialFocus else { return }
            wantsInitialFocus = false
            if !searchTextField.hasText {
                searchTextField.becomeFirstResponder()
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, mode: mode) }

    func makeUIView(context: Context) -> SearchBar {
        let bar = SearchBar()
        if case .pullToSearch = mode { bar.wantsInitialFocus = true }
        bar.searchBarStyle = .minimal
        bar.autocapitalizationType = .none
        bar.autocorrectionType = .no
        bar.delegate = context.coordinator
        bar.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return bar
    }

    func updateUIView(_ bar: SearchBar, context: Context) {
        context.coordinator.text = $text
        context.coordinator.mode = mode
        if bar.searchTextField.accessibilityIdentifier != identifier {
            bar.searchTextField.accessibilityIdentifier = identifier
        }
        if bar.placeholder != prompt { bar.placeholder = prompt }
        if bar.searchTextField.markedTextRange == nil, bar.text != text {
            bar.text = text
        }
    }

    static func dismantleUIView(_ bar: SearchBar, coordinator: Coordinator) {
        bar.delegate = nil
        bar.searchTextField.resignFirstResponder()
    }

    final class Coordinator: NSObject, UISearchBarDelegate {
        var text: Binding<String>
        var mode: Mode

        init(text: Binding<String>, mode: Mode) {
            self.text = text
            self.mode = mode
        }

        func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
            if case .persistent(let isEditing) = mode { isEditing.wrappedValue = true }
        }

        func searchBarTextDidEndEditing(_ searchBar: UISearchBar) {
            if case .persistent(let isEditing) = mode { isEditing.wrappedValue = false }
        }

        func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
            // 中文输入法选词前不发起搜索，也不把旧关键词写回组合中的输入框。
            guard searchBar.searchTextField.markedTextRange == nil else { return }
            if text.wrappedValue != searchText { text.wrappedValue = searchText }
        }

        func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
            searchBar.searchTextField.resignFirstResponder()
        }
    }
}
#endif
