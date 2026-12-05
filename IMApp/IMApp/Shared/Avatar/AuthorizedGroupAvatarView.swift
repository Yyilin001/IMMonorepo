import IMClientKit
import IMCore
import SwiftUI
import OSLog

/// Rows may reuse a live page-owned grant across tab and sheet transitions.
/// Disk content alone never authorizes display after page exit or revocation.
struct AuthorizedGroupAvatarView: View {
    let roomID: RoomID
    var size: CGFloat = 36
    var fallbackTitle: String? = nil
    @Environment(\.avatarPipeline) private var pipeline
    @Environment(\.authorPresentationPageScope) private var pageScope
    @Environment(\.scenePhase) private var phase
    @Environment(\.displayScale) private var scale
    #if DEBUG
    @Environment(\.groupAvatarDisplayObservation) private var displayObservation
    #endif
    @State private var model = GroupAvatarModel()

    private static let logger = Logger(subsystem: "com.stskcxfz.imapp", category: "GroupAvatarDisplay")

    private func trace(_ event: String) {
        #if DEBUG
        print("GroupAvatarDisplay event=\(event) size=\(size) visible=\(model.isVisible) pixels=\(model.snapshot?.image != nil) refresh=\(model.refresh)")
        #endif
        Self.logger.debug("event=\(event, privacy: .public) size=\(size) visible=\(model.isVisible) pixels=\(model.snapshot?.image != nil) refresh=\(model.refresh)")
    }

    private var pixels: Int { min(512, max(1, Int(size * scale))) }
    private var displayed: AvatarPipeline.GroupSnapshot? {
        model.displayed(pipeline: pipeline, pageScope: pageScope, roomID: roomID, pixels: pixels)
    }

    var body: some View {
        Group {
            if let image = displayed?.image {
                Image(uiImage: image.image).resizable().scaledToFill()
            } else {
                AvatarPlaceholder(symbol: "person.2.fill", title: fallbackTitle, size: size)
            }
        }
        .frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: size * 0.32))
        #if DEBUG
        .onChange(of: displayed?.image != nil, initial: true) { _, hasImage in
            displayObservation?(size, hasImage)
        }
        #endif
        .accessibilityLabel("群头像")
        .accessibilityIdentifier("im.group.avatar.image")
        .task(id: LoadKey(pipeline: pipeline.map(ObjectIdentifier.init), phase: phase, room: roomID,
                          visible: model.isVisible, generation: pipeline?.generation ?? 0, refresh: model.refresh,
                          page: pageScope?.activation)) {
            trace("load-task-start")
            if displayed == nil { model.clearSnapshot() }
            guard model.isVisible, phase == .active, let pipeline, !pipeline.isSuspending else { return }
            await model.load(pipeline: pipeline, roomID: roomID, pixels: pixels, isActive: phase == .active,
                             pageScope: pageScope)
        }
        .task(id: model.invalidationActivation) {
            guard let activation = model.invalidationActivation, let updates = model.invalidationUpdates() else { return }
            for await _ in updates {
                guard !Task.isCancelled, model.consumeInvalidation(activation) else { return }
                trace("invalidation")
                return
            }
        }
        .task(id: model.deadline) {
            guard let deadline = model.deadline else { return }
            do {
                try await ContinuousClock().sleep(until: deadline)
                try Task.checkCancellation()
                model.clearIfExpired(deadline)
            } catch { }
        }
        .onChange(of: phase) { _, value in
            if value == .active { model.invalidateIfExpired() }
        }
        .onAppear { trace("appear"); model.setVisible(true) }
        .avatarVisibility { trace($0 ? "scroll-visible" : "scroll-hidden"); model.setVisible($0) }
        .onDisappear { trace("disappear"); model.setVisible(false) }
    }

    private struct LoadKey: Equatable {
        let pipeline: ObjectIdentifier?
        let phase: ScenePhase
        let room: RoomID
        let visible: Bool
        let generation: UInt64
        let refresh: UInt64
        let page: ProfilePageActivation?
    }
}

#if DEBUG
private struct GroupAvatarDisplayObservationKey: EnvironmentKey {
    static let defaultValue: (@Sendable (CGFloat, Bool) -> Void)? = nil
}
extension EnvironmentValues {
    /// Observes the actual image/placeholder branch for presentation regression tests.
    var groupAvatarDisplayObservation: (@Sendable (CGFloat, Bool) -> Void)? {
        get { self[GroupAvatarDisplayObservationKey.self] }
        set { self[GroupAvatarDisplayObservationKey.self] = newValue }
    }
}
#endif
