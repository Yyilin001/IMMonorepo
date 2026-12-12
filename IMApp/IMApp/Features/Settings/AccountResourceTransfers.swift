import IMClientKit
import IMCore
import SwiftUI

extension ManagedResourceTransfer {
    var statusDescription: String {
        if let waitingReason {
            switch waitingReason {
            case .network: return "等待网络连接"
            case .networkPolicy: return "等待符合设置的网络"
            case .transferSlot, .requestSlot: return "排队中"
            case .serviceCooldown: return "服务繁忙，稍后自动重试"
            }
        }
        switch phase {
        case .queued: return "排队中"
        case .resolvingMetadata: return "正在获取文件信息"
        case .preparing: return "正在准备"
        case .transferring: return purpose == .download ? "正在下载" : "正在上传"
        case .confirming: return "正在确认"
        case .verifying: return "正在校验"
        case .processing: return "正在处理"
        case .pausing: return "正在暂停"
        case .paused: return "已暂停"
        case .cancelling: return "正在取消"
        case .waitingRetry(let date): return "\(date.formatted(date: .abbreviated, time: .shortened)) 后重试"
        case .completed: return "已完成"
        case .cancelled: return "已取消"
        case .requiresAttention(let reason), .failed(let reason):
            switch reason {
            case .automaticDownloadRestricted: return "自动下载受限"
            case .network: return "网络连接中断"
            case .integrity: return "文件校验失败"
            case .space: return "存储空间不足"
            case .sourceUnavailable: return "原件不可用"
            case .rejected: return "文件被拒绝"
            case .expired: return "传输请求已过期"
            case .needsAttention: return "需要处理"
            case .cancellationUnconfirmed: return "取消结果待确认"
            }
        }
    }

    var fallbackName: String {
        switch purpose {
        case .attachment: "消息附件"
        case .personalAvatar: "个人头像"
        case .groupAvatar: "群头像"
        case .download: "文件下载"
        case .serverImport: "转发附件"
        }
    }
}

private extension ManagedResourceTransferAction {
    var label: String {
        switch self {
        case .retry: "重试"
        case .retryCancellation: "重试取消"
        case .pause: "暂停"
        case .resume: "继续"
        case .cancel, .cancelUnbound: "取消"
        }
    }
}

/// A transfer attempt may cover one part or a single range. Always show that
/// scope explicitly, keeping whole-file receipts independent.
struct ResourceTransferStatusView: View {
    let transfer: ManagedResourceTransfer

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(transfer.statusDescription).lineLimit(2)
            if let sample = transfer.attemptProgress, sample.expectedBytes > 0 {
                let current = max(0, min(sample.transferredBytes, sample.expectedBytes))
                let scope = sample.partNumber.map { "第 \($0) 片" } ?? (sample.expectedBytes == transfer.totalBytes ? "" : "当前分段")
                ProgressView(value: Double(current), total: Double(sample.expectedBytes))
                    .accessibilityLabel(scope.isEmpty ? "传输进度" : scope)
                Text("\(scope) \(ResourceDisplay.bytes(current)) / \(ResourceDisplay.bytes(sample.expectedBytes))")
                    .monospacedDigit()
                    .lineLimit(1)
            } else if let total = transfer.totalBytes, total > 0 {
                if let done = transfer.confirmedBytes, done > 0 && done < total {
                    Text("已确认 \(ResourceDisplay.bytes(done)) / \(ResourceDisplay.bytes(total))")
                        .lineLimit(1)
                } else {
                    Text(ResourceDisplay.bytes(total))
                        .lineLimit(1)
                }
            }
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }
}

struct ResourceTransferControls: View {
    let center: ResourceCenter
    let transfer: ManagedResourceTransfer
    @State private var requested: ManagedResourceTransferAction?
    @State private var confirm: Cancellation?
    @State private var failure: String?

    private enum Cancellation {
        case download(ManagedResourceTransferID)
        case unbound(ResourceUnboundCancellationPlan)
        case messages(ResourcePreparationCancellationPlan)

        var prompt: String {
            switch self {
            case .download: "取消此下载？"
            case .unbound: "取消此传输？"
            case .messages(let plan): "取消关联的 \(plan.messageCount) 条待发消息及其传输？"
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 14) {
                ForEach(transfer.actions, id: \.rawValue) { action in
                    Button(action.label) { requested = action }
                        .buttonStyle(.borderless)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("im.resources.transfer." + action.rawValue)
                }
            }.disabled(requested != nil)
            if let failure { Text(failure).font(.caption) }
        }
        .task(id: requested) {
            guard let action = requested else { return }
            defer { if requested == action { requested = nil } }
            failure = nil
            do {
                switch action {
                case .pause: try await center.pauseTransfer(transfer.id)
                case .resume: try await center.resumeTransfer(transfer.id)
                case .retry: try await center.retryTransfer(transfer.id)
                case .retryCancellation: try await center.retryCancellation(transfer.id)
                case .cancelUnbound:
                    let plan = try await center.planUnboundCancellation(transfer.id)
                    try Task.checkCancellation()
                    confirm = .unbound(plan)
                case .cancel:
                    if case .download = transfer.id { confirm = .download(transfer.id) }
                    else {
                        let plan = try await center.planPreparationCancellation(transfer.id)
                        try Task.checkCancellation()
                        confirm = .messages(plan)
                    }
                }
            } catch is CancellationError {} catch { failure = ResourceFailure.message(error) }
        }
        .alert(confirm?.prompt ?? "取消任务？", isPresented: confirming, presenting: confirm) { value in
            Button("确认取消", role: .destructive) { Task { await cancel(value) } }
            Button("返回", role: .cancel) {}
        }
    }

    private var confirming: Binding<Bool> {
        .init(get: { confirm != nil }, set: { if !$0 { confirm = nil } })
    }

    private func cancel(_ value: Cancellation) async {
        do {
            switch value {
            case .download(let id): try await center.cancelTransfer(id)
            case .messages(let plan): try await center.cancelPreparation(plan)
            case .unbound(let plan): try await center.cancelUnbound(plan)
            }
        } catch is CancellationError {} catch { failure = ResourceFailure.message(error) }
    }
}

struct AccountResourceTransfers: View {
    let center: ResourceCenter
    @State private var group = ResourceTransferGroup.active
    @State private var cursors: [ResourceTransferCursor] = []
    @State private var page: ResourceTransferPage?
    @State private var failed = false
    @State private var generation = UUID()

    var body: some View {
        PlatformGroupedList {
            Picker("任务状态", selection: $group) {
                Text("进行中").tag(ResourceTransferGroup.active)
                Text("需处理").tag(ResourceTransferGroup.attention)
                Text("最近完成").tag(ResourceTransferGroup.finished)
            }.pickerStyle(.segmented)
            if failed {
                Text("未能更新任务，当前显示上次读取的结果。").font(.footnote)
                Button("重试") { refresh() }
            }
            if let page {
                if page.entries.isEmpty {
                    ContentUnavailableView("此分类暂无任务", systemImage: "arrow.up.arrow.down")
                }
                ForEach(page.entries) { entry in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(entry.displayName?.value ?? entry.fallbackName).lineLimit(2)
                        ResourceTransferStatusView(transfer: entry).foregroundStyle(.secondary)
                        if !entry.actions.isEmpty {
                            ResourceTransferControls(center: center, transfer: entry).disabled(failed)
                        }
                    }.padding(.vertical, 4)
                }
                if let cursor = page.nextCursor {
                    Button("下一页") { cursors.append(cursor); refresh() }.disabled(failed)
                }
            } else if !failed { ProgressView("正在读取传输任务") }
            if !cursors.isEmpty {
                Button("上一页") { cursors.removeLast(); refresh() }
            }
        }
        .groupedPageSurface()
        .navigationTitle("传输任务")
        .platformInlineNavigationTitle()
        .onChange(of: group) { cursors.removeAll(); refresh() }
        .task(id: generation) {
            do {
                let query = try ResourceTransferQuery(group: group, before: cursors.last)
                for await result in try await center.transferSnapshots(for: query) {
                    try Task.checkCancellation()
                    switch result {
                    case .available(let next): page = next; failed = false
                    case .unavailable: failed = true
                    }
                }
            } catch is CancellationError {} catch { failed = true }
        }
    }

    private func refresh() {
        page = nil
        failed = false
        generation = UUID()
    }
}
