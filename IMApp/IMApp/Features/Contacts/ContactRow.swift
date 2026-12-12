import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI

struct ContactRow: View {
    let item: ContactListItem
    var showsHandle: Bool = false

    var body: some View {
        let key = ProfileViewLookupKey(userID: item.userID, context: .relationship)
        let avatarSize: CGFloat = showsHandle ? 44 : 38
        ProfilePresentationView(key: key, size: avatarSize) { profile in
            HStack(spacing: 12) {
                ProfileAvatar(user: profile, size: avatarSize)
                VStack(alignment: .leading, spacing: 2) {
                    Text(profile.name ?? "资料暂不可用")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if showsHandle, let handle = profile.identity?.handle {
                        Text(verbatim: handle.description)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, showsHandle ? 8 : 6)
            .contentShape(Rectangle())
        }
    }
}
