import IMCore
import IMClientKit
import OSLog
import SwiftUI

struct SignInView: View {
    private enum Field: Hashable {
        case accountHandle
        case password
        case publicHandle
        case displayName
    }

    @State private var accountRecoveryPath = NavigationPath()

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: AppStore
    let authenticationMessage: String?
    @State private var accountHandle = ""
    @State private var password = ""
    @State private var publicHandle = ""
    @State private var displayName = ""
    @State private var isPasswordVisible = false
    @State private var mode: AppStore.PasswordMode = .signIn
    @State private var inputValidationMessage: String?
    @State private var actionTask: Task<Void, Never>?
    @State private var securityPresented = false
    @FocusState private var focusedField: Field?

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

    private var isCompactForKeyboard: Bool {
        focusedField != nil
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(spacing: 0) {
                        if !isCompactForKeyboard && !dynamicTypeSize.isAccessibilitySize {
                            Spacer(minLength: 24)
                        }

                        VStack(spacing: isCompactForKeyboard ? 16 : 24) {
                            if !dynamicTypeSize.isAccessibilitySize {
                                brandHeader
                            }

                            formCard

                            Button {
                                focusedField = nil
                                securityPresented = true
                            } label: {
                                Label("找回账号与账号安全", systemImage: "key.viewfinder")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("im.security.open")
                        }
                        .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? 16 : 20)
                        .padding(.top, isCompactForKeyboard ? 12 : 24)
                        .padding(.bottom, 28)
                        #if os(macOS)
                        .frame(maxWidth: 420)
                        #else
                        .frame(maxWidth: 460)
                        #endif
                        .frame(maxWidth: .infinity)

                        if !isCompactForKeyboard && !dynamicTypeSize.isAccessibilitySize {
                            Spacer(minLength: 28)
                        }
                    }
                    .frame(minHeight: geometry.size.height)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        focusedField = nil
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .platformScrollDismissesKeyboardInteractively()
                .onChange(of: focusedField) { _, nextField in
                    guard let nextField else { return }
                    let targetID: AnyHashable = (nextField == .password && mode == .signIn) || nextField == .displayName
                        ? AnyHashable("im.signin.submit-anchor")
                        : AnyHashable(nextField)
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(60))
                        withAnimation(.easeOut(duration: 0.25)) {
                            scrollProxy.scrollTo(targetID, anchor: .bottom)
                        }
                    }
                }
                .onChange(of: mode) { _, _ in
                    inputValidationMessage = nil
                    if mode == .signIn && (focusedField == .publicHandle || focusedField == .displayName) {
                        focusedField = .password
                    }
                }
            }
        }
        .background(PlatformSystemColors.systemGroupedBackground.ignoresSafeArea())
        .navigationTitle(mode == .register ? "注册" : "登录")
        .platformInlineNavigationTitle()
        #if os(iOS)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") {
                    focusedField = nil
                }
                .fontWeight(.semibold)
            }
        }
        #endif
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

    private var brandHeader: some View {
        VStack(spacing: isCompactForKeyboard ? 8 : 12) {
            Image(systemName: "bubble.left.and.bubble.right.fill")
                .font(.system(size: isCompactForKeyboard ? 24 : 30, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: isCompactForKeyboard ? 52 : 66, height: isCompactForKeyboard ? 52 : 66)
                .background(
                    LinearGradient(
                        colors: [VisualStyle.accent, VisualStyle.accent.opacity(0.78)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    in: RoundedRectangle(cornerRadius: isCompactForKeyboard ? 16 : 20, style: .continuous)
                )
                .shadow(color: VisualStyle.accent.opacity(colorScheme == .dark ? 0.25 : 0.22), radius: 12, y: 5)
                .accessibilityHidden(true)

            VStack(spacing: 4) {
                Text(mode == .register ? "创建新账号" : "欢迎回来")
                    .font(isCompactForKeyboard ? .title2.weight(.bold) : .title.weight(.bold))
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                if !isCompactForKeyboard {
                    Text(mode == .register ? "填写以下信息，开始与朋友畅聊。" : "让每一次交流，更近一点。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .animation(.easeOut(duration: 0.2), value: isCompactForKeyboard)
    }

    private var formCard: some View {
        let cardShape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return VStack(alignment: .leading, spacing: 16) {
            Picker("操作", selection: $mode) {
                Text("登录").tag(AppStore.PasswordMode.signIn)
                Text("注册").tag(AppStore.PasswordMode.register)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .accessibilityIdentifier("im.password.mode")

            if let feedbackMessage {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .accessibilityHidden(true)
                    Text(feedbackMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("im.authentication.message")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(colorScheme == .dark ? 0.18 : 0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 12) {
                fieldRow(symbol: "person.fill", isFocused: focusedField == .accountHandle) {
                    TextField("账号", text: $accountHandle)
                        .textContentType(.username)
                        .platformAutocapitalizationDisabled()
                        .autocorrectionDisabled()
                        .submitLabel(.next)
                        .focused($focusedField, equals: .accountHandle)
                        .onSubmit { focusedField = .password }
                        .accessibilityIdentifier("im.password.account-handle")
                }
                .id(Field.accountHandle)

                fieldRow(symbol: "lock.fill", isFocused: focusedField == .password) {
                    HStack(spacing: 8) {
                        Group {
                            if isPasswordVisible {
                                TextField("密码", text: $password)
                            } else {
                                SecureField("密码", text: $password)
                            }
                        }
                        .textContentType(mode == .register ? .newPassword : .password)
                        .platformAutocapitalizationDisabled()
                        .autocorrectionDisabled()
                        .submitLabel(mode == .register ? .next : .go)
                        .focused($focusedField, equals: .password)
                        .onSubmit {
                            if mode == .register {
                                focusedField = .publicHandle
                            } else {
                                submit()
                            }
                        }
                        .accessibilityIdentifier("im.password.value")

                        Button {
                            isPasswordVisible.toggle()
                        } label: {
                            Image(systemName: isPasswordVisible ? "eye.slash" : "eye")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isPasswordVisible ? "隐藏密码" : "显示密码")
                    }
                }
                .id(Field.password)

                if mode == .register {
                    fieldRow(symbol: "at", isFocused: focusedField == .publicHandle) {
                        TextField("公开 ID（例如 @alice）", text: $publicHandle)
                            .platformAutocapitalizationDisabled()
                            .autocorrectionDisabled()
                            .submitLabel(.next)
                            .focused($focusedField, equals: .publicHandle)
                            .onSubmit { focusedField = .displayName }
                            .accessibilityHint("例如 @alice")
                            .accessibilityIdentifier("im.identity.public-handle")
                    }
                    .id(Field.publicHandle)

                    fieldRow(symbol: "person.text.rectangle", isFocused: focusedField == .displayName) {
                        TextField("显示名称", text: $displayName)
                            .submitLabel(.go)
                            .focused($focusedField, equals: .displayName)
                            .onSubmit { submit() }
                            .accessibilityIdentifier("im.identity.display-name")
                    }
                    .id(Field.displayName)

                    Text("请妥善保存密码。注册后可在“我的 → 账号安全”设置离线恢复码；密码和恢复码都丢失后，将无法找回账号。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 2)
                }
            }

            Button(action: submit) {
                HStack(spacing: 8) {
                    if store.route == .authenticating {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                        Text("正在验证身份…")
                    } else {
                        Text(mode == .register ? "注册" : "登录")
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryButtonStyle())
            .controlSize(.large)
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("im.password.submit")
            .id("im.signin.submit-anchor")
        }
        .padding(20)
        .background(VisualStyle.surface, in: cardShape)
        .overlay {
            cardShape
                .strokeBorder(VisualStyle.separator, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.25 : 0.05), radius: 14, y: 6)
    }

    private func fieldRow<Content: View>(
        symbol: String,
        isFocused: Bool,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(isFocused ? VisualStyle.accent : .secondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            content()
                .textFieldStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 48)
        .background(PlatformSystemColors.secondarySystemBackground, in: shape)
        .overlay {
            shape
                .strokeBorder(isFocused ? VisualStyle.accent : VisualStyle.separator.opacity(0.7), lineWidth: isFocused ? 1.5 : 0.5)
                .allowsHitTesting(false)
        }
    }

    private func submit() {
        focusedField = nil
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
