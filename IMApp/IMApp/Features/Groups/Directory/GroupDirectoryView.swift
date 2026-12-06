import IMClientKit
import IMCore
import Observation
import SwiftUI

protocol GroupDirectoryReading: Sendable {
    func groupDirectoryPage(matching query: String, after cursor: ClientGroupDirectoryCursor?, limit: Int) async throws -> ClientGroupDirectoryPage
}

@MainActor @Observable
final class GroupDirectoryStore {
    enum State { case loading, loaded, failed }
    private let reader: (any GroupDirectoryReading)?
    private let notifier: ProjectionChangeNotifier?
    private let profileDirectory: ProfileDirectoryActor?
    private let avatarStore: AvatarImageStore?
    private(set) var groupDisplays: [RoomID: ProfileDisplay] = [:]
    private(set) var groupAvatars: [RoomID: SendableImage] = [:]
    @ObservationIgnored private var groupAvatarTask: Task<Void, Never>?
    @ObservationIgnored private var groupAvatarKeys: [RoomID: ResourceKey] = [:]
    private var generation = 0
    private var loadedQuery = ""
    private(set) var state: State = .loading
    private(set) var items: [ClientGroupDirectoryItem] = []
    private(set) var nextCursor: ClientGroupDirectoryCursor?
    private(set) var isLoadingMore = false
    private(set) var feedback: String?
    var query = ""

    init(reader: (any GroupDirectoryReading)?, notifier: ProjectionChangeNotifier? = nil,
         profileDirectory: ProfileDirectoryActor? = nil, avatarStore: AvatarImageStore? = nil) {
        self.reader = reader; self.notifier = notifier
        self.profileDirectory = profileDirectory; self.avatarStore = avatarStore
    }

    func avatar(for item: ClientGroupDirectoryItem) -> SendableImage? {
        groupAvatars[item.roomID]
    }

    private func loadGroupAvatars() {
        guard let profileDirectory else { return }
        let subjects = Set(items.map { ProfileSubject.group($0.roomID) })
        groupAvatarTask?.cancel()
        groupAvatarTask = Task { [weak self] in
            guard let self else { return }
            let resolved = await profileDirectory.resolve(subjects)
            guard !Task.isCancelled else { return }
            var displays: [RoomID: ProfileDisplay] = [:]
            for (subject, display) in resolved {
                if case .group(let roomID) = subject { displays[roomID] = display }
            }
            self.groupDisplays = displays
            self.loadGroupAvatarImages(displays)
        }
    }

    private func loadGroupAvatarImages(_ displays: [RoomID: ProfileDisplay]) {
        guard let avatarStore else { return }
        for (roomID, display) in displays {
            guard let key = display.avatar else { continue }
            if groupAvatarKeys[roomID] == key, groupAvatars[roomID] != nil { continue }
            groupAvatarKeys[roomID] = key
            let request = AvatarResourceRequest(key: key, roomID: roomID, audience: .room(roomID))
            Task { [weak self] in
                let image = await avatarStore.image(for: request, pixels: 144)
                guard !Task.isCancelled, let self, let image else { return }
                self.groupAvatars[roomID] = image
            }
        }
    }

    func refresh() async {
        generation += 1
        let operation = generation
        isLoadingMore = false
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let desiredCount = search == loadedQuery ? max(50, items.count) : 50
        if search != loadedQuery { items = []; nextCursor = nil; state = .loading }
        do {
            guard let reader else { throw DirectoryError.unavailable }
            var refreshed: [ClientGroupDirectoryItem] = []
            var cursor: ClientGroupDirectoryCursor?
            repeat {
                try Task.checkCancellation()
                let page = try await reader.groupDirectoryPage(matching: search, after: cursor, limit: 50)
                refreshed.append(contentsOf: page.items)
                cursor = page.nextCursor
            } while cursor != nil && refreshed.count < desiredCount
            try Task.checkCancellation()
            guard operation == generation else { return }
            items = refreshed; nextCursor = cursor; loadedQuery = search; state = .loaded; feedback = nil
            loadGroupAvatars()
        } catch is CancellationError { }
        catch {
            guard operation == generation else { return }
            feedback = search.utf8.count > 400 ? "搜索内容过长，请缩短后重试。" : "暂时无法读取本机群组，请重试。"
            state = items.isEmpty ? .failed : .loaded
        }
    }

    func loadMore() async {
        guard !isLoadingMore, let cursor = nextCursor, let reader else { return }
        let operation = generation
        isLoadingMore = true
        defer { if operation == generation { isLoadingMore = false } }
        do {
            let page = try await reader.groupDirectoryPage(matching: loadedQuery, after: cursor, limit: 50)
            try Task.checkCancellation()
            guard operation == generation else { return }
            let existing = Set(items.map(\.id))
            items += page.items.filter { !existing.contains($0.id) }
            loadGroupAvatars()
            nextCursor = page.nextCursor; feedback = nil
        } catch is CancellationError { }
        catch { if operation == generation { feedback = "无法加载更多群组，请重试。" } }
    }

    func observe() async {
        guard let notifier else { await refresh(); return }
        await ProjectionRefreshObserver.run(await notifier.updates(scopes: .conversations)) { [self] in await refresh() }
    }

    private enum DirectoryError: Error { case unavailable }
}

struct GroupDirectoryView: View {
    let store: GroupDirectoryStore
    let conversations: ConversationListStore
    let navigation: RootNavigationStore
    let invitations: GroupInvitationStore?
    @State private var creating = false
    @State private var title = ""
    @State private var members = ""
    @State private var createdRoom: String?

    var body: some View {
        @Bindable var store = store
        List {
            Section {
                Button("新建群聊", systemImage: "square.and.pencil") { creating = true }
                    .accessibilityIdentifier("im.groups.create")
                if let invitations {
                    Button("加入群聊", systemImage: "qrcode.viewfinder") { invitations.isPresentingJoin = true }
                        .accessibilityIdentifier("im.groups.join")
                }
            }
            Section("我加入的群组") {
                switch store.state {
                case .loading: ProgressView("正在读取群组…")
                case .failed:
                    ContentUnavailableView("无法读取群组", systemImage: "exclamationmark.triangle", description: Text(store.feedback ?? "请稍后重试。"))
                    Button("重试") { Task { await store.refresh() } }
                case .loaded:
                    if store.items.isEmpty {
                        ContentUnavailableView(store.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "暂无群组" : "未找到群组",
                            systemImage: "person.2", description: Text("可以创建群聊，或通过邀请链接和二维码申请加入。"))
                    }
                    ForEach(store.items) { item in
                        Button {
                            conversations.prepareGroupConversation(item)
                            navigation.pushConversation(.room(.init(roomID: item.roomID)))
                        } label: {
                            HStack(spacing: 12) {
                                if let image = store.avatar(for: item) {
                                Image(uiImage: image.image).resizable().scaledToFill()
                                    .frame(width: 48, height: 48)
                                    .clipShape(RoundedRectangle(cornerRadius: 15.36))
                                    .accessibilityHidden(true)
                            } else {
                                AuthorizedGroupAvatarView(roomID: item.roomID, size: 48, fallbackTitle: item.title)
                            }
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.title).font(.body.weight(.medium))
                                    if item.isArchived { Label("隐藏的聊天", systemImage: "eye.slash").font(.caption).foregroundStyle(.secondary) }
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                            }.padding(.vertical, 6).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("im.groups.room.\(item.roomID.rawValue)")
                    }
                    if store.nextCursor != nil {
                        if store.isLoadingMore { ProgressView() }
                        else {
                            Button("加载更多群组") { Task { await store.loadMore() } }
                                .accessibilityIdentifier("im.groups.more")
                        }
                    }
                    if let feedback = store.feedback { Text(feedback).foregroundStyle(.secondary) }
                }
            }
        }
        .listStyle(.insetGrouped)
        .groupedPageSurface()
        .navigationTitle("我的群组")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("im.groups.list")
        .safeAreaInset(edge: .top) {
            SearchField(title: "搜索群名称", text: $store.query, identifier: "im.groups.search")
        }
        .task { await store.observe() }
        .task(id: store.query) {
            if !store.query.isEmpty {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
            await store.refresh()
        }
        .refreshable { await store.refresh() }
        .sheet(isPresented: $creating, onDismiss: {
            guard let room = createdRoom else { return }
            createdRoom = nil; title = ""; members = ""
            if let id = try? RoomID(room) { navigation.pushConversation(.room(.init(roomID: id))) }
        }) {
            GroupCreationSheet(store: conversations, groupTitle: $title, groupMemberUserIDs: $members) { createdRoom = $0 }
        }
    }
}
