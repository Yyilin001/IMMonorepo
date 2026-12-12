import SwiftUI
import IMClientKit
import IMCore

@MainActor @Observable
final class AccountSecurityStore {
    enum State: Equatable { case editing, working, completed(String), failed(String), outcomeUnknown(String) }
    var state: State = .editing
    private let client: PasswordLifecycleClient
    private let passwordChanged: @MainActor @Sendable () async -> Void
    init(client: PasswordLifecycleClient, passwordChanged: @escaping @MainActor @Sendable () async -> Void) {
        self.client = client
        self.passwordChanged = passwordChanged
    }
    func perform(_ action: PasswordLifecycleAction, account: String, current: String, next: String, code: String) async {
        guard state != .working else { return }
        state = .working
        do {
            try await client.perform(action, accountHandle: account, deviceID: .init(uuid: UUID()),
                                     currentPassword: current, newPassword: next, recoveryCode: code)
            try Task.checkCancellation()
            state = .completed(action == .recoveryCode
                ? "恢复码已启用。请将已保存的副本放在安全位置；旧恢复码已失效。"
                : "密码已更新，全部设备已退出登录。请使用新密码登录，并重新设置恢复码。")
            if action != .recoveryCode { await passwordChanged() }
        } catch is CancellationError {
            // Cancelling the page cannot undo a request already committed by
            // the server. Keep the uncertainty without signing out a new session.
            state = .outcomeUnknown(Self.verificationGuidance(for: action))
        } catch AccountAuthenticationError.rateLimited(let seconds) {
            state = .failed(seconds.map { "尝试过于频繁，请在 \($0) 秒后重试。" } ?? "尝试过于频繁，请稍后重试。")
        } catch AccountAuthenticationError.authenticationRejected {
            state = .failed("账号、当前密码或恢复码不正确，或已被更换。若上次请求中断，请先尝试用新密码登录。")
        } catch AccountAuthenticationError.invalidRecoveryCode {
            state = .failed("恢复码须为保存时的 64 位小写字母和数字，请检查是否完整。")
        } catch AccountAuthenticationError.invalidPassword {
            state = .failed("密码须为 12–1024 个 UTF-8 字节，不能包含空字符。")
        } catch AccountAuthenticationError.serverStatus(400) {
            state = .failed("请检查账号和恢复码格式；新密码不能与当前密码相同。")
        } catch {
            // A response can be lost after commit. Never claim the mutation failed or
            // automatically repeat it with a different recovery code.
            state = .outcomeUnknown(Self.verificationGuidance(for: action))
        }
    }

    private static func verificationGuidance(for action: PasswordLifecycleAction) -> String {
        if action == .recoveryCode {
            return "恢复码可能已经启用。请保留刚才保存的副本，稍后用同一码重试；不要因请求中断而丢弃它。"
        }
        return "密码可能已经更新。请先用刚提交的新密码登录核验；若新密码被明确拒绝，再尝试原密码。关闭页面或取消请求不会撤回已经生效的修改。"
    }
}

struct AccountSecurityView: View {
    @Environment(\.dismiss) private var dismiss
    private let client: PasswordLifecycleClient
    private let isModal: Bool
    private let passwordChanged: @MainActor @Sendable () async -> Void
    @State private var store: AccountSecurityStore?
    @State private var action: PasswordLifecycleAction
    @State private var account = ""
    @State private var current = ""
    @State private var next = ""
    @State private var confirmation = ""
    @State private var code = ""
    @State private var savedCode = false
    @State private var operation: Task<Void, Never>?

    init(client: PasswordLifecycleClient, initialAction: PasswordLifecycleAction = .change,
         isModal: Bool = true,
         passwordChanged: @escaping @MainActor @Sendable () async -> Void = {}) {
        self.client = client
        self.isModal = isModal
        self.passwordChanged = passwordChanged
        _action = State(initialValue: initialAction)
    }

    private func resolvedStore() -> AccountSecurityStore {
        if let store { return store }
        let created = AccountSecurityStore(client: client, passwordChanged: passwordChanged)
        store = created
        return created
    }

    private var currentState: AccountSecurityStore.State {
        store?.state ?? .editing
    }

    var body: some View {
        Form {
            Section("安全操作") {
                Picker("操作", selection: $action) {
                    Text("修改密码").tag(PasswordLifecycleAction.change)
                    Text("设置恢复码").tag(PasswordLifecycleAction.recoveryCode)
                    Text("找回账号").tag(PasswordLifecycleAction.recover)
                }
                .accessibilityIdentifier("im.security.action")
                Text("请在仍记得密码时设置离线恢复码。密码和恢复码都丢失后，将无法找回账号。")
                    .font(.footnote).foregroundStyle(.secondary)
                if action == .change {
                    Button("设置离线恢复码") { action = .recoveryCode }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("im.security.setup-recovery-code")
                }
            }
            Section("身份验证") {
                TextField("登录账号", text: $account)
                    .platformAutocapitalizationDisabled().autocorrectionDisabled()
                    .accessibilityIdentifier("im.security.account")
                if action != .recover {
                    SecureField("当前密码", text: $current).textContentType(.password)
                        .accessibilityIdentifier("im.security.current-password")
                }
            }
            if action != .recoveryCode {
                Section {
                    SecureField("新密码", text: $next).textContentType(.newPassword)
                        .accessibilityIdentifier("im.security.new-password")
                    SecureField("确认新密码", text: $confirmation).textContentType(.newPassword)
                } header: {
                    Text("新密码")
                } footer: {
                    Text("密码更新后所有设备都会退出登录，现有恢复码也会失效。")
                }
            }
            if action == .recover {
                Section {
                    SecureField("已保存的恢复码", text: $code)
                        .platformAutocapitalizationDisabled().autocorrectionDisabled()
                        .accessibilityIdentifier("im.security.recovery-code")
                } header: {
                    Text("恢复验证")
                } footer: {
                    Text("需要此前保存的恢复码。没有密码和恢复码时，无法仅凭公开资料找回账号。")
                }
            }
            if action == .recoveryCode {
                Section("离线恢复码") {
                    Text("恢复码可以重置你的密码。请保存到安全的密码管理器或离线介质，不要分享给他人。启用新码后旧码失效。")
                    if code.isEmpty {
                        Button("生成恢复码") {
                            do { code = try PasswordLifecycleClient.generateRecoveryCode() }
                            catch { resolvedStore().state = .failed("无法生成恢复码，请稍后重试。") }
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("im.security.generate-code")
                    } else {
                        Text(code).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                            .privacySensitive()
                        Toggle("我已在应用外安全保存恢复码", isOn: $savedCode)
                            .accessibilityIdentifier("im.security.saved-code")
                    }
                }
            }
            Section {
                Button(action == .recoveryCode ? "启用恢复码" : "更新密码") {
                    guard operation == nil else { return }
                    let submittedAction = action, submittedAccount = account
                    let submittedCurrent = current, submittedNext = next, submittedCode = code
                    current = ""; next = ""; confirmation = ""
                    if action != .recoveryCode { code = "" }
                    let activeStore = resolvedStore()
                    operation = Task {
                        await activeStore.perform(submittedAction, account: submittedAccount, current: submittedCurrent, next: submittedNext, code: submittedCode)
                        operation = nil
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!canSubmit)
                .accessibilityIdentifier("im.security.submit")
                switch currentState {
                case .working: ProgressView("正在处理…")
                case .failed(let message), .completed(let message):
                    Text(message).accessibilityIdentifier("im.security.feedback")
                case .outcomeUnknown(let message):
                    Text("结果尚未确认").font(.headline)
                    Text(message).accessibilityIdentifier("im.security.feedback")
                case .editing: EmptyView()
                }
            }
        }
        .groupedPageSurface()
        .disabled(currentState == .working || operation != nil)
        .navigationTitle("账号安全")
        .platformInlineNavigationTitle()
        .toolbar {
            if isModal {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.disabled(currentState == .working)
                }
            }
        }
        .navigationBarBackButtonHidden(!isModal && currentState == .working)
        .interactiveDismissDisabled(currentState == .working)
        .onChange(of: action) { _, _ in
            current = ""; next = ""; confirmation = ""; code = ""; savedCode = false
            if case .outcomeUnknown = currentState { return }
            store?.state = .editing
        }
        .onDisappear { operation?.cancel(); current = ""; next = ""; confirmation = ""; code = "" }
    }
    private var canSubmit: Bool {
        guard !account.isEmpty, currentState != .working, operation == nil else { return false }
        if case .completed = currentState { return false }
        return (action == .recover || !current.isEmpty)
            && (action == .recoveryCode || (!next.isEmpty && next == confirmation))
            && (action == .change || (!code.isEmpty && (action == .recover || savedCode)))
    }
}
