import SwiftUI

struct AccountSettingsView: View {
    let isSigningOut: Bool
    let signOut: () -> Void

    private var appVersionText: String? {
        let shortVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        let buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
        switch (shortVersion?.isEmpty == false ? shortVersion : nil, buildNumber?.isEmpty == false ? buildNumber : nil) {
        case let (version?, build?):
            return "\(version) (\(build))"
        case let (version?, nil):
            return version
        case let (nil, build?):
            return build
        case (nil, nil):
            return nil
        }
    }

    var body: some View {
        PlatformGroupedList {
            if let appVersionText {
                Section("关于") {
                    LabeledContent("版本", value: appVersionText)
                        .accessibilityIdentifier("im.settings.version")
                }
            }
            Section {
                Button(role: .destructive, action: signOut) {
                    HStack(spacing: 8) {
                        if isSigningOut {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(isSigningOut ? "正在退出登录…" : "退出登录")
                            .font(.body.weight(.medium))
                    }
                    .frame(maxWidth: .infinity, minHeight: 28)
                }
                .buttonStyle(PlatformDestructiveRowButtonStyle())
                .disabled(isSigningOut)
                .accessibilityIdentifier("im.sign-out")
            }
        }
        .groupedPageSurface()
        #if os(iOS)
        .listRowSpacing(0)
        .listSectionSpacing(22)
        #endif
        .navigationTitle("设置")
        .platformInlineNavigationTitle()
        .accessibilityIdentifier("im.settings.home")
    }
}
