import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI
import UIKit

struct ContactRow: View {
    let item: ContactListItem

    var body: some View {
        let key = ProfileViewLookupKey(userID: item.userID, context: .relationship)
        ProfilePresentationView(key: key, size: 48) { profile in
            HStack(spacing: 14) {
                ProfileAvatar(user: profile, size: 48)
                VStack(alignment: .leading, spacing: 3) {
                    Text(profile.name ?? "资料暂不可用")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let handle = profile.identity?.handle {
                        Text(verbatim: handle.description)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
    }
}
