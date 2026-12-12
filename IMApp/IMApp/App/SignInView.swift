import IMCore
import IMClientKit
import OSLog
import SwiftUI

struct SignInView: View {
    @State private var accountRecoveryPath = NavigationPath()

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Bindable var store: AppStore
    let authenticationMessage: String?
    @State private var accountHandle = ""
    @State private var password = ""
    @State private var publicHandle = ""
    @State private var displayName = ""
    @State private var mode: AppStore.PasswordMode = .signIn
    @State private var inputValidationMessage: String?
    @State private var actionTask: Task<Void, Never>?
    @State private var securityPresented = false

    init(
        store: AppStore,
        authenticationMessage: String?,
        initialPasswordMode: AppStore.PasswordMode = .signIn,
        initialAccountHandle: String? = nil,
        initialPassword: String? = nil,
        initialPublicHandle: String? = nil,
        initialDisplayName: String? = nil
    ) {
        self.store = store
        self.authenticationMessage = authenticationMessage
        _mode = State(initialValue: initialPasswordMode)
        _accountHandle = State(initialValue: initialAccountHandle ?? "")
        _password = State(initialValue: initialPassword ?? "")
        _publicHandle = State(initialValue: initialPublicHandle ?? "")
        _displayName = State(initialValue: initialDisplayName ?? "")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: dynamicTypeSize.isAccessibilitySize ? 12 : 24) {
                if !dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 16) {
                        Image(systemName: "bubble.left.and.bubble.right.fill")
                            .font(.system(size: 32, weight: .semibold))
                            .foregroundStyle(VisualStyle.accent)
                            .frame(width: 72, height: 72)
                            .background(VisualStyle.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 24))
                            .accessibilityHidden(true)
                        Text(mode == .register ? "开启新的交流" : "欢迎回来")
                            .font(.largeTitle.weight(.bold))
                            .accessibilityAddTraits(.isHeader)
                        Text(mode == .register ? "创建账号，与朋友保持联系。" : "让每一次交流，更近一点。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }.padding(.top, 24).padding(.bottom, 8)
                }
                VStack {
                    Picker("操作", selection: $mode) {
                        Text("登录").tag(AppStore.PasswordMode.signIn)
                        Text("注册").tag(AppStore.PasswordMode.register)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("im.password.mode")
                }
                if let feedbackMessage {
                    VStack {
                        Text(feedbackMessage)
                            .font(.body)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("im.authentication.message")
                    }
                }
                VStack(alignment: .leading, spacing: 12) {
                    Text("账号信息").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    TextField("账号", text: $accountHandle)
                        .textContentType(.username)
                        .platformAutocapitalizationDisabled()
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("im.password.account-handle")
                        .inputSurface()
                    SecureField("密码", text: $password)
                        .textContentType(mode == .register ? .newPassword : .password)
                        .platformAutocapitalizationDisabled()
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("im.password.value")
                        .inputSurface()
                    if mode == .register {
                        TextField("公开 ID", text: $publicHandle)
                            .platformAutocapitalizationDisabled()
                            .autocorrectionDisabled()
                            .accessibilityHint("例如 @alice")
                            .accessibilityIdentifier("im.identity.public-handle")
                            .inputSurface()
                        TextField("显示名称", text: $displayName)
                            .accessibilityIdentifier("im.identity.display-name")
                            .inputSurface()
                        Text("请妥善保存密码。注册后可在“我的 → 账号安全”设置离线恢复码；密码和恢复码都丢失后，将无法找回账号。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button {
                        guard canSubmitPasswordAction else {
                            inputValidationMessage = validationMessage
                            return
                        }

                        inputValidationMessage = nil
                        let submittedPassword = password
                        password = ""
                        run { [accountHandle, mode, publicHandle, displayName] in
                            await store.authenticatePassword(
                                accountHandle: accountHandle,
                                password: submittedPassword,
                                mode: mode,
                                publicHandle: publicHandle,
                                displayName: displayName
                            )
                        }
                    } label: {
                        if store.route == .authenticating {
                            ProgressView("正在验证身份…")
                        } else {
                            Text(mode == .register ? "注册" : "登录")
                        }
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .controlSize(.large)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("im.password.submit")
                }

                VStack {
                    Button { securityPresented = true } label: {
                        Text("找回账号与账号安全")
                            .font(.subheadline)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("im.security.open")
                }
            }
            .padding(dynamicTypeSize.isAccessibilitySize ? 16 : 24)
            #if os(macOS)
            .frame(maxWidth: 400)
            #else
            .frame(maxWidth: 480)
            #endif
            .frame(maxWidth: .infinity)
        }
        .platformScrollDismissesKeyboardInteractively()
        .pageSurface()
        .navigationTitle(mode == .register ? "注册" : "登录")
        .platformInlineNavigationTitle()
        .sheet(isPresented: $securityPresented) {
            if let client = store.passwordLifecycleClient() {
                NavigationStack(path: $accountRecoveryPath) { AccountSecurityView(client: client, initialAction: .recover) }
                    .platformSheetFrame(minWidth: 460, idealWidth: 500, minHeight: 500, idealHeight: 560)
            }
        }
        .onAppear {
            if let feedbackMessage {
                announceAccessibilityAnnouncement(feedbackMessage)
            }
        }
        .onChange(of: feedbackMessage) { _, updatedMessage in
            if let updatedMessage {
                announceAccessibilityAnnouncement(updatedMessage)
            }
        }
    }

    private var canSubmitPasswordAction: Bool {
        !accountHandle.isEmpty
            && !password.isEmpty
            && (mode == .signIn || (!publicHandle.isEmpty && !displayName.isEmpty))
    }

    private var validationMessage: String {
        mode == .register
            ? "请输入账号、密码、公开 ID 和显示名称。"
            : "请输入账号和密码。"
    }

    private var feedbackMessage: String? {
        authenticationMessage ?? inputValidationMessage
    }

    private func run(_ operation: @escaping @MainActor @Sendable () async -> Void) {
        actionTask?.cancel()
        actionTask = Task { await operation() }
    }
}
