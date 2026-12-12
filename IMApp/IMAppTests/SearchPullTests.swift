import Foundation
import SwiftUI
import Testing
import UIKit
@testable import IMApp

@Suite("列表与聊天记录搜索")
struct SearchPullTests {
    @MainActor
    @Test("系统搜索框只提交选词后的中文，过滤输入法的拼音中间态")
    func searchAfterComposition() throws {
        var query = ""
        let coordinator = SystemListSearchBar.Coordinator(
            text: Binding(get: { query }, set: { query = $0 }),
            mode: .pullToSearch
        )
        let bar = UISearchBar()
        let field = bar.searchTextField
        field.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        try #require(field.markedTextRange != nil)
        coordinator.searchBar(bar, textDidChange: "ni")
        #expect(query.isEmpty)
        field.unmarkText()
        coordinator.searchBar(bar, textDidChange: "你")
        #expect(query == "你")
    }

    @MainActor
    @Test("聊天记录常驻搜索框跟随编辑状态，收起键盘后保留关键词")
    func persistentSearchEditing() {
        var query = ""
        var isEditing = false
        let coordinator = SystemListSearchBar.Coordinator(
            text: Binding(get: { query }, set: { query = $0 }),
            mode: .persistent(isEditing: Binding(get: { isEditing }, set: { isEditing = $0 }))
        )
        let bar = UISearchBar()
        coordinator.searchBarTextDidBeginEditing(bar)
        #expect(isEditing)
        coordinator.searchBar(bar, textDidChange: "文件")
        coordinator.searchBarTextDidEndEditing(bar)
        #expect(!isEditing)
        #expect(query == "文件")
    }

    @Test("越过阈值后仅在松手时触发一次，轻微回弹不撤销")
    func releaseOnce() {
        var pull = SearchPull.idle
        pull.begin(topOffset: 0)
        pull.update(SearchPull.threshold - 1)
        #expect(pull != .armed)
        pull.update(SearchPull.threshold)
        #expect(pull == .armed)
        pull.update(SearchPull.threshold - 3)
        #expect(pull == .armed)
        let activate = pull.release()
        #expect(activate)
        #expect(pull == .idle)
        let repeatActivation = pull.release()
        #expect(!repeatActivation)
    }

    @Test("下拉后收回、未拖动的回弹、从列表中间滑回顶部都不进入搜索")
    func cancelAndIgnoreBounce() {
        var pull = SearchPull.idle
        pull.begin(topOffset: 0)
        pull.update(100)
        pull.update(30)
        let cancelled = pull.release()
        #expect(!cancelled)
        pull.update(100)
        #expect(pull == .idle)
        pull.begin(topOffset: 140)
        pull.update(100)
        #expect(pull == .idle)
    }
}
