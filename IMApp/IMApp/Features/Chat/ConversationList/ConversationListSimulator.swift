#if DEBUG
import Foundation
import Observation
import SwiftUI

enum ConversationSimulationScenario: String, CaseIterable, Identifiable, Sendable {
    case randomIncoming
    case contentOnly
    case pinStorm
    case insertDelete
    case mixed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .randomIncoming: "随机新消息"
        case .contentOnly: "仅内容更新"
        case .pinStorm: "置顶风暴"
        case .insertDelete: "新增与删除"
        case .mixed: "全场景混合"
        }
    }

    var summary: String {
        switch self {
        case .randomIncoming: "随机挑选会话推进时间并增加未读数，压测 Treap 重排与滚动冻结。"
        case .contentOnly: "仅修改未读数与摘要文本、保持排序键不变，验证跳过 Treap 与顺序复用。"
        case .pinStorm: "随机置顶与取消置顶，验证跨区大距离移动和排序稳定性。"
        case .insertDelete: "交替插入新会话并删除旧模拟会话，验证成员版本变更与冻结态收敛。"
        case .mixed: "45% 随机新消息 + 20% 仅内容 + 15% 置顶切换 + 10% 新增 + 10% 删除。"
        }
    }
}

enum ConversationSimulationScale: Int, CaseIterable, Identifiable, Sendable {
    case current = 0
    case small = 100
    case medium = 1_000
    case large = 10_000
    case extreme = 50_000

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .current: "当前"
        case .small: "100"
        case .medium: "1千"
        case .large: "1万"
        case .extreme: "5万"
        }
    }
}

enum ConversationSimulationRate: String, CaseIterable, Identifiable, Sendable {
    case slow
    case normal
    case fast
    case high
    case extreme

    var id: String { rawValue }

    var label: String {
        switch self {
        case .slow: "2/s"
        case .normal: "10/s"
        case .fast: "100/s"
        case .high: "300/s"
        case .extreme: "1000/s"
        }
    }

    /// 目标平均每秒投递消息数（配合指数分布间隔与随机微突发，长期均值逼近该值）。
    var targetEventsPerSecond: Double {
        switch self {
        case .slow: 2
        case .normal: 10
        case .fast: 100
        case .high: 300
        case .extreme: 1_000
        }
    }

    /// 单次随机微突发的最大条数（实际每次在 1...maxRandomBatch 之间随机波动）。
    var maxRandomBatch: Int {
        switch self {
        case .slow: 2
        case .normal: 3
        case .fast: 12
        case .high: 30
        case .extreme: 80
        }
    }
}

@MainActor
@Observable
final class ConversationListSimulator {
    var scenario: ConversationSimulationScenario = .randomIncoming
    var scale: ConversationSimulationScale = .current
    var rate: ConversationSimulationRate = .normal

    private(set) var isRunning = false
    private(set) var hasInjectedSimulatedData = false
    private(set) var totalEvents = 0
    private(set) var reorderEvents = 0
    private(set) var contentOnlyEvents = 0
    private(set) var insertedEvents = 0
    private(set) var removedEvents = 0
    private(set) var lastIndexMicroseconds: Double = 0
    private(set) var lastSeedMilliseconds: Double = 0

    @ObservationIgnored private var loopTask: Task<Void, Never>?
    @ObservationIgnored private var nextSimulatedSequence = 1
    @ObservationIgnored private var rng = SystemRandomNumberGenerator()
    @ObservationIgnored private var messageCounter = 0

    private static let samplePreviews = [
        "收到，马上看一下",
        "今晚 8 点开会同步一下进度",
        "刚发了一份新文件，麻烦确认",
        "[图片] 现场刚拍的",
        "这个优化方案看起来很稳",
        "好的，一会儿聊",
        "测试消息：高频到达压测中",
        "已处理完毕，可以回归验证",
    ]

    func injectScale(into store: ConversationListStore) async {
        guard scale != .current else { return }
        let count = scale.rawValue
        let archived = store.isShowingArchived
        let previews = Self.samplePreviews
        let items: [ConversationListItem] = await Task.detached(priority: .userInitiated) {
            let now = Date()
            var built: [ConversationListItem] = []
            built.reserveCapacity(count)
            let pinnedCount = min(2, count)
            for i in 0..<count {
                let isPinned = i < pinnedCount
                let offset = Double(i) * 3.0
                let id = String(format: "sim-room-%06d", i + 1)
                built.append(ConversationListItem(
                    id: id,
                    title: isPinned ? "置顶压测群 \(i + 1)" : "模拟会话 \(i + 1)",
                    preview: previews[i % previews.count],
                    lastActivity: now.addingTimeInterval(-offset),
                    isOutgoing: false,
                    kind: .group,
                    isPinned: isPinned,
                    isArchived: archived,
                    unreadCount: UInt64(i % 5)
                ))
            }
            return built
        }.value
        nextSimulatedSequence = count + 1
        let us = await store.applySimulatedSeed(items)
        lastSeedMilliseconds = us / 1_000.0
        hasInjectedSimulatedData = true
        resetCounters()
    }

    func toggleRunning(store: ConversationListStore) {
        if isRunning {
            stop()
        } else {
            start(store: store)
        }
    }

    func start(store: ConversationListStore) {
        guard !isRunning else { return }
        isRunning = true
        loopTask = Task { @MainActor [weak self, weak store] in
            guard let self, let store else { return }
            if store.collection.isEmpty && self.scale == .current {
                self.scale = .small
            }
            if self.scale != .current && store.collection.count != self.scale.rawValue {
                await self.injectScale(into: store)
            } else if store.collection.isEmpty {
                await self.injectScale(into: store)
            }
            while !Task.isCancelled {
                guard self.isRunning else { return }
                let currentRate = self.rate
                let randomBatch = self.nextRandomBatchSize(for: currentRate)
                await self.step(batchSize: randomBatch, store: store)
                let delayMs = self.nextPoissonDelayMilliseconds(batchSize: randomBatch, rate: currentRate)
                do {
                    try await Task.sleep(for: .milliseconds(delayMs))
                } catch {
                    return
                }
            }
        }
    }

    func stop() {
        isRunning = false
        loopTask?.cancel()
        loopTask = nil
    }

    func triggerBurst(count: Int = 20, store: ConversationListStore) {
        Task { @MainActor [weak self, weak store] in
            guard let self, let store else { return }
            if store.collection.isEmpty {
                if self.scale == .current { self.scale = .small }
                await self.injectScale(into: store)
            }
            await self.step(batchSize: count, store: store)
        }
    }

    func stopAndRestoreRealConversations(store: ConversationListStore) async {
        stop()
        hasInjectedSimulatedData = false
        resetCounters()
        await store.restoreRealConversationsAfterSimulation()
    }

    private func resetCounters() {
        totalEvents = 0
        reorderEvents = 0
        contentOnlyEvents = 0
        insertedEvents = 0
        removedEvents = 0
        lastIndexMicroseconds = 0
    }

    private func nextRandom() -> UInt64 {
        rng.next()
    }

    private func nextUnitDouble() -> Double {
        // (0, 1]，避免 log(0)
        let raw = Double(nextRandom() >> 11) * (1.0 / Double(1 << 53))
        return max(1e-6, raw)
    }

    /// 生成随机微突发条数：大概率小批量（1~均值的附近），偶尔出现真实网络下的突发大包。
    private func nextRandomBatchSize(for rate: ConversationSimulationRate) -> Int {
        let maxBatch = rate.maxRandomBatch
        guard maxBatch > 1 else { return 1 }
        // 偏向较小批量的随机分布（20% 概率触发突发大包）
        if nextRandom() % 5 == 0 {
            return Int(nextRandom() % UInt64(maxBatch)) + 1
        }
        let typicalCap = max(1, maxBatch / 3)
        return Int(nextRandom() % UInt64(typicalCap)) + 1
    }

    /// 按泊松过程（指数分布）生成下一次投递间隔，使长期平均速率贴合所选档位，同时带有真实的随机抖动与突发。
    private func nextPoissonDelayMilliseconds(batchSize: Int, rate: ConversationSimulationRate) -> Int {
        let meanMs = (Double(batchSize) / rate.targetEventsPerSecond) * 1_000.0
        let sample = -log(nextUnitDouble()) * meanMs
        // 限制极端长尾等待（不超过均值的 3.5 倍，最低 8ms 避免饿死主线程手势）
        let clamped = min(max(8.0, sample), max(16.0, meanMs * 3.5))
        return Int(clamped.rounded())
    }

    /// 65% 命中活跃区间（前部/中部），35% 命中全量长尾区间（模拟沉睡老会话突然来消息顶到最前）。
    private func pickRandomIndex(count: Int) -> Int {
        guard count > 1 else { return 0 }
        if nextRandom() % 100 < 65 {
            let hotRange = max(1, min(count, max(30, count / 10)))
            return Int(nextRandom() % UInt64(hotRange))
        }
        return Int(nextRandom() % UInt64(count))
    }

    private func step(batchSize: Int, store: ConversationListStore) async {
        let collection = store.collection
        let archived = store.isShowingArchived
        var requested = Set<String>()
        var fetched: [ConversationListItem] = []
        requested.reserveCapacity(batchSize)
        fetched.reserveCapacity(batchSize)

        let now = Date()
        for offset in 0..<batchSize {
            messageCounter &+= 1
            let opScenario: ConversationSimulationScenario = switch scenario {
            case .mixed:
                switch nextRandom() % 100 {
                case 0..<45: .randomIncoming
                case 45..<65: .contentOnly
                case 65..<80: .pinStorm
                default: .insertDelete
                }
            default:
                scenario
            }

            switch opScenario {
            case .randomIncoming:
                guard !collection.isEmpty else { continue }
                let idx = pickRandomIndex(count: collection.count)
                let existing = collection[idx]
                guard requested.insert(existing.id).inserted else { continue }
                let unreadBurst = UInt64(nextRandom() % 3) + 1
                let jitterMs = Double(nextRandom() % 50) * 0.001
                let preview = "#\(messageCounter) \(Self.samplePreviews[Int(nextRandom() % UInt64(Self.samplePreviews.count))])"
                fetched.append(ConversationListItem(
                    id: existing.id,
                    title: existing.title,
                    preview: preview,
                    lastActivity: now.addingTimeInterval(Double(offset) * 0.001 + jitterMs),
                    isOutgoing: false,
                    kind: existing.kind,
                    isPinned: existing.isPinned,
                    isArchived: existing.isArchived,
                    muteUntil: existing.muteUntil,
                    unreadCount: (existing.unreadCount ?? 0) + unreadBurst,
                    presentationKey: existing.presentationKey
                ))

            case .contentOnly:
                guard !collection.isEmpty else { continue }
                let idx = pickRandomIndex(count: collection.count)
                let existing = collection[idx]
                guard requested.insert(existing.id).inserted else { continue }
                let unreadBurst = UInt64(nextRandom() % 3) + 1
                let preview = "[仅内容 #\(messageCounter)] \(Self.samplePreviews[Int(nextRandom() % UInt64(Self.samplePreviews.count))])"
                fetched.append(ConversationListItem(
                    id: existing.id,
                    title: existing.title,
                    preview: preview,
                    lastActivity: existing.lastActivity,
                    isOutgoing: existing.isOutgoing,
                    kind: existing.kind,
                    isPinned: existing.isPinned,
                    isArchived: existing.isArchived,
                    muteUntil: existing.muteUntil,
                    unreadCount: (existing.unreadCount ?? 0) + unreadBurst,
                    presentationKey: existing.presentationKey
                ))

            case .pinStorm:
                guard !collection.isEmpty else { continue }
                let idx = pickRandomIndex(count: collection.count)
                let existing = collection[idx]
                guard requested.insert(existing.id).inserted else { continue }
                fetched.append(ConversationListItem(
                    id: existing.id,
                    title: existing.title,
                    preview: existing.isPinned ? "已取消置顶 #\(messageCounter)" : "已置顶 #\(messageCounter)",
                    lastActivity: existing.lastActivity,
                    isOutgoing: existing.isOutgoing,
                    kind: existing.kind,
                    isPinned: !existing.isPinned,
                    isArchived: existing.isArchived,
                    muteUntil: existing.muteUntil,
                    unreadCount: existing.unreadCount,
                    presentationKey: existing.presentationKey
                ))

            case .insertDelete, .mixed:
                let shouldDelete = !collection.isEmpty && (nextRandom() % 2 == 0)
                if shouldDelete {
                    // 只删除模拟会话，绝不误删真实会话
                    let idx = Int(nextRandom() % UInt64(collection.count))
                    let candidate = collection[idx]
                    if candidate.id.hasPrefix("sim-room-") {
                        requested.insert(candidate.id)
                        continue
                    }
                }
                let seq = nextSimulatedSequence
                nextSimulatedSequence += 1
                let id = String(format: "sim-room-%06d", seq)
                requested.insert(id)
                hasInjectedSimulatedData = true
                fetched.append(ConversationListItem(
                    id: id,
                    title: "新模拟会话 \(seq)",
                    preview: "新会话到达 #\(messageCounter)",
                    lastActivity: now.addingTimeInterval(Double(offset) * 0.001),
                    isOutgoing: false,
                    kind: .group,
                    isPinned: false,
                    isArchived: archived,
                    unreadCount: 1
                ))
            }
        }

        guard !requested.isEmpty else { return }
        let (delta, us) = await store.applySimulatedDelta(requestedRoomIDs: requested, fetched: fetched)
        lastIndexMicroseconds = us
        reorderEvents += delta.reorderedRoomIDs.count
        contentOnlyEvents += delta.contentUpdatedRoomIDs.count
        insertedEvents += delta.insertedRoomIDs.count
        removedEvents += delta.removedRoomIDs.count
        totalEvents += delta.reorderedRoomIDs.count
            + delta.contentUpdatedRoomIDs.count
            + delta.insertedRoomIDs.count
            + delta.removedRoomIDs.count
    }
}

struct ConversationSimulatorToolbarButton: View {
    let simulator: ConversationListSimulator
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: simulator.isRunning ? "waveform.circle.fill" : "bolt.circle")
                Text(simulator.isRunning ? "\(simulator.totalEvents)" : "压测")
                    .font(.subheadline.monospacedDigit())
            }
            .foregroundStyle(simulator.isRunning ? .orange : .accentColor)
        }
        .accessibilityLabel("会话列表压测模拟")
        .accessibilityIdentifier("im.conversation.simulator")
    }
}

struct ConversationSimulationSheet: View {
    @Bindable var simulator: ConversationListSimulator
    let store: ConversationListStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("模拟场景") {
                    Picker("场景", selection: $simulator.scenario) {
                        ForEach(ConversationSimulationScenario.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    Text(simulator.scenario.summary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("档位配置") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("会话规模")
                            .font(.subheadline.weight(.medium))
                        Picker("会话规模", selection: $simulator.scale) {
                            ForEach(ConversationSimulationScale.allCases) { tier in
                                Text(tier.label).tag(tier)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    .padding(.vertical, 2)

                    if simulator.scale != .current {
                        Button("立即注入 \(simulator.scale.rawValue) 条模拟会话") {
                            Task { await simulator.injectScale(into: store) }
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("消息速率")
                            .font(.subheadline.weight(.medium))
                        Picker("消息速率", selection: $simulator.rate) {
                            ForEach(ConversationSimulationRate.allCases) { tier in
                                Text(tier.label).tag(tier)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    .padding(.vertical, 2)
                }

                Section("实时指标（纯内存，不写 SQLite）") {
                    LabeledContent("当前列表会话数", value: "\(store.collection.count)")
                    LabeledContent("累计模拟变更", value: "\(simulator.totalEvents)")
                    LabeledContent("重排 / 仅内容", value: "\(simulator.reorderEvents) / \(simulator.contentOnlyEvents)")
                    LabeledContent("新增 / 删除", value: "\(simulator.insertedEvents) / \(simulator.removedEvents)")
                    LabeledContent("最近索引更新耗时", value: String(format: "%.1f µs", simulator.lastIndexMicroseconds))
                    if simulator.lastSeedMilliseconds > 0 {
                        LabeledContent("最近全量建树耗时", value: String(format: "%.2f ms", simulator.lastSeedMilliseconds))
                    }
                }

                Section {
                    Button {
                        simulator.toggleRunning(store: store)
                        if simulator.isRunning {
                            dismiss()
                        }
                    } label: {
                        Label(
                            simulator.isRunning ? "停止持续模拟" : "开始持续模拟",
                            systemImage: simulator.isRunning ? "stop.circle.fill" : "play.circle.fill"
                        )
                        .foregroundStyle(simulator.isRunning ? .red : .accentColor)
                    }

                    Button {
                        simulator.triggerBurst(count: 20, store: store)
                    } label: {
                        Label("单次爆发（+20 条）", systemImage: "bolt.fill")
                    }

                    Button {
                        simulator.triggerBurst(count: 1_000, store: store)
                    } label: {
                        Label("单次爆发（+1000 条）", systemImage: "flame.fill")
                    }

                    if simulator.hasInjectedSimulatedData || simulator.totalEvents > 0 {
                        Button(role: .destructive) {
                            Task {
                                await simulator.stopAndRestoreRealConversations(store: store)
                            }
                        } label: {
                            Label("清除模拟数据并恢复真实列表", systemImage: "arrow.counterclockwise")
                        }
                    }
                }
            }
            .navigationTitle("会话列表压测模拟")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
#endif
