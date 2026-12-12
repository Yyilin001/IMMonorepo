import SwiftUI
#if canImport(UIKit)
import UIKit
typealias PlatformImage = UIImage
typealias PlatformColor = UIColor
#elseif canImport(AppKit)
import AppKit
typealias PlatformImage = NSImage
typealias PlatformColor = NSColor
#endif

extension Image {
    init(platformImage: PlatformImage) {
        #if canImport(UIKit)
        self.init(uiImage: platformImage)
        #elseif canImport(AppKit)
        self.init(nsImage: platformImage)
        #endif
    }
}

extension PlatformImage {
    static func from(cgImage: CGImage, scale: CGFloat = 1) -> PlatformImage {
        #if canImport(UIKit)
        UIImage(cgImage: cgImage, scale: scale, orientation: .up)
        #elseif canImport(AppKit)
        let divisor = max(scale, 1)
        let size = NSSize(width: CGFloat(cgImage.width) / divisor, height: CGFloat(cgImage.height) / divisor)
        return NSImage(cgImage: cgImage, size: size)
        #endif
    }

    var cgImageCompat: CGImage? {
        #if canImport(UIKit)
        cgImage
        #elseif canImport(AppKit)
        cgImage(forProposedRect: nil, context: nil, hints: nil)
        #endif
    }

    var estimatedMemoryBytes: Int {
        guard let cg = cgImageCompat else { return 0 }
        return cg.bytesPerRow * cg.height
    }

    func jpegDataCompat(compressionQuality: CGFloat) -> Data? {
        #if canImport(UIKit)
        jpegData(compressionQuality: compressionQuality)
        #elseif canImport(AppKit)
        guard let tiff = tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: compressionQuality])
        #endif
    }

    func pngDataCompat() -> Data? {
        #if canImport(UIKit)
        pngData()
        #elseif canImport(AppKit)
        guard let tiff = tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
        #endif
    }
}

enum PlatformClipboard {
    static func copy(_ string: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = string
        #elseif canImport(AppKit)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
        #endif
    }
}

enum PlatformSystemColors {
    static var systemBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .systemBackground)
        #elseif canImport(AppKit)
        adaptiveRGB(light: 0xFFFFFF, dark: 0x1C1C1E)
        #endif
    }

    static var secondarySystemBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .secondarySystemBackground)
        #elseif canImport(AppKit)
        adaptiveRGB(light: 0xF2F2F7, dark: 0x2C2C2E)
        #endif
    }

    static var secondarySystemGroupedBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .secondarySystemGroupedBackground)
        #elseif canImport(AppKit)
        adaptiveRGB(light: 0xFFFFFF, dark: 0x2C2C2E)
        #endif
    }

    static var systemGroupedBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .systemGroupedBackground)
        #elseif canImport(AppKit)
        adaptiveRGB(light: 0xF2F2F7, dark: 0x1C1C1E)
        #endif
    }

    static func adaptiveRGB(light: UInt32, dark: UInt32) -> Color {
        #if canImport(UIKit)
        Color(uiColor: UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((rgb >> 16) & 0xFF) / 255,
                green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255,
                alpha: 1
            )
        })
        #elseif canImport(AppKit)
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let rgb = isDark ? dark : light
            return NSColor(
                srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
                green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255,
                alpha: 1
            )
        })
        #endif
    }
}

enum PlatformKeyboardKind {
    case emailAddress
    case url
    case numberPad
}

extension ToolbarItemPlacement {
    static var platformTopBarLeading: ToolbarItemPlacement {
        #if os(iOS)
        .topBarLeading
        #else
        .navigation
        #endif
    }

    static var platformTopBarTrailing: ToolbarItemPlacement {
        #if os(iOS)
        .topBarTrailing
        #else
        .primaryAction
        #endif
    }
}

/// 跨平台分组卡片列表：
/// - iOS 上渲染原生 `List(.insetGrouped)`，完整保留滑动操作与行距能力；
/// - macOS 上渲染原生 `Form(.grouped)`，呈现出与系统设置 App 和 iOS 一致的圆角白卡片分组效果。
struct PlatformGroupedList<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        #if os(macOS)
        Form { content }
            .formStyle(.grouped)
        #else
        List { content }
            .listStyle(.insetGrouped)
        #endif
    }
}

extension View {
    @ViewBuilder func platformInlineNavigationTitle() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }

    @ViewBuilder func platformLargeNavigationTitle() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.large)
        #else
        self
        #endif
    }

    @ViewBuilder func platformGroupedListStyle() -> some View {
        #if os(iOS)
        listStyle(.insetGrouped)
        #else
        listStyle(.inset)
        #endif
    }

    @ViewBuilder func platformGroupedFormStyle() -> some View {
        #if os(macOS)
        formStyle(.grouped)
        #else
        self
        #endif
    }

    @ViewBuilder func platformSheetFrame(
        minWidth: CGFloat = 440,
        idealWidth: CGFloat = 500,
        minHeight: CGFloat = 440,
        idealHeight: CGFloat = 540
    ) -> some View {
        #if os(macOS)
        frame(minWidth: minWidth, idealWidth: idealWidth, minHeight: minHeight, idealHeight: idealHeight)
        #else
        self
        #endif
    }

    @ViewBuilder func platformScrollDismissesKeyboardInteractively() -> some View {
        #if os(iOS)
        scrollDismissesKeyboard(.interactively)
        #else
        self
        #endif
    }

    @ViewBuilder func platformScrollDismissesKeyboardImmediately() -> some View {
        #if os(iOS)
        scrollDismissesKeyboard(.immediately)
        #else
        self
        #endif
    }

    @ViewBuilder func platformAutocapitalizationDisabled() -> some View {
        #if os(iOS)
        textInputAutocapitalization(.never)
        #else
        self
        #endif
    }

    @ViewBuilder func platformSearchable(
        text: Binding<String>,
        isPresented: Binding<Bool>? = nil,
        prompt: String,
        alwaysVisible: Bool = false
    ) -> some View {
        #if os(iOS)
        let placement: SearchFieldPlacement = .navigationBarDrawer(displayMode: alwaysVisible ? .always : .automatic)
        if let isPresented {
            searchable(text: text, isPresented: isPresented, placement: placement, prompt: prompt)
        } else {
            searchable(text: text, placement: placement, prompt: prompt)
        }
        #else
        if let isPresented {
            searchable(text: text, isPresented: isPresented, prompt: prompt)
        } else {
            searchable(text: text, prompt: prompt)
        }
        #endif
    }

    @ViewBuilder func platformKeyboardType(_ kind: PlatformKeyboardKind) -> some View {
        #if os(iOS)
        switch kind {
        case .emailAddress: keyboardType(.emailAddress)
        case .url: keyboardType(.URL)
        case .numberPad: keyboardType(.numberPad)
        }
        #else
        self
        #endif
    }

    @ViewBuilder func onPlatformScrollVisibilityChange(
        threshold: Double = 0.01,
        _ action: @escaping (Bool) -> Void
    ) -> some View {
        if #available(iOS 18, macOS 15, *) {
            onScrollVisibilityChange(threshold: threshold, action)
        } else {
            onAppear { action(true) }
                .onDisappear { action(false) }
        }
    }
}
