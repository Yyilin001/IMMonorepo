import IMClientKit
import IMCore
import SwiftUI

/// Rows may reuse a live page-owned grant across tab and sheet transitions.
/// Disk content alone never authorizes display after page exit or revocation.
struct AuthorizedGroupAvatarView: View {
    let roomID: RoomID
    var size: CGFloat = 36
    var fallbackTitle: String? = nil
    @Environment(\.avatarPipeline) private var pipeline
    @Environment(\.authorPresentationPageScope) private var pageScope
    @Environment(\.scenePhase) private var phase
    #if DEBUG
    @Environment(\.groupAvatarDisplayObservation) private var displayObservation
    #endif
    @State private var standalone = GroupAvatarDirectory()

    private var directory: GroupAvatarDirectory { pageScope?.groupDirectory ?? standalone }
    private var displayed: AvatarPipeline.GroupSnapshot? {
        guard let pipeline, !pipeline.isClosed, phase != .background else { return nil }
        return directory.snapshot(roomID, pipeline: pipeline)
    }

    var body: some View {
        ZStack {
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
        .task(id: LoadKey(pipeline: pipeline.map(ObjectIdentifier.init), room: roomID,
                          active: phase == .active, page: pageScope?.activation)) {
            guard phase == .active, let pipeline, !pipeline.isClosed,
                  pageScope == nil || pageScope?.activation != nil else { return }
            await directory.observe(roomID, pipeline: pipeline)
        }
        .onChange(of: phase) { _, phase in
            if phase == .background { standalone.clear() }
        }
    }

    private struct LoadKey: Equatable {
        let pipeline: ObjectIdentifier?
        let room: RoomID
        let active: Bool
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
