import SwiftUI

struct FriendPickerView: View {
    @State private var friendPickerPath = NavigationPath()

    @Bindable var store: ContactsStore
    var maximumSelection = 50
    var excludedUserIDs: Set<String> = []
    let onSelect: ([String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selected: Set<String> = []
    @State private var selectedHandles: [String: String] = [:]
    @State private var pageID = UUID()
    var body: some View {
        NavigationStack(path: $friendPickerPath) {
            let candidates = store.friends(matching: query).filter { !excludedUserIDs.contains($0.id) }
            List {
                if candidates.isEmpty { Text("没有可选择的好友").foregroundStyle(.secondary) }
                ForEach(candidates) { friend in
                    Button {
                        guard let handle = friend.handle else { return }
                        if selected.contains(friend.id) { selected.remove(friend.id); selectedHandles[friend.id] = nil }
                        else if selected.count < maximumSelection { selected.insert(friend.id); selectedHandles[friend.id] = handle }
                    } label: {
                        HStack {
                            ContactRow(item: friend)
                            Spacer()
                            Image(systemName: selected.contains(friend.id) ? "checkmark.circle.fill" : "circle")
                        }
                    }.buttonStyle(.plain).disabled(friend.handle == nil)
                        .accessibilityIdentifier("im.friend-picker.\(friend.id)")
                }
            }
            .groupedPageSurface()
            .navigationTitle("选择好友")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .top) {
                SearchField(title: "搜索好友", text: $query, identifier: "im.friend-picker.search")
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("选择（\(selected.count)）") { onSelect(selected.sorted().compactMap { selectedHandles[$0] }); dismiss() }
                        .disabled(selected.isEmpty)
                }
            }
        }.authorPresentationPage(context: .list(pageID))
    }
}
