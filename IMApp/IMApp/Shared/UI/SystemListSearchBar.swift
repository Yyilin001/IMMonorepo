#if os(iOS)
import SwiftUI
import UIKit

/// 保持系统搜索框在当前列表内，两个标签页不共享导航栏的搜索状态。
struct SystemListSearchBar: UIViewRepresentable {
    @Binding var text: String
    let prompt: String
    let identifier: String

    final class SearchBar: UISearchBar {
        private var wantsInitialFocus = true

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, wantsInitialFocus else { return }
            wantsInitialFocus = false
            if !searchTextField.hasText {
                searchTextField.becomeFirstResponder()
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeUIView(context: Context) -> SearchBar {
        let bar = SearchBar()
        bar.searchBarStyle = .minimal
        bar.autocapitalizationType = .none
        bar.autocorrectionType = .no
        bar.delegate = context.coordinator
        bar.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return bar
    }

    func updateUIView(_ bar: SearchBar, context: Context) {
        context.coordinator.text = $text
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

        init(text: Binding<String>) { self.text = text }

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
