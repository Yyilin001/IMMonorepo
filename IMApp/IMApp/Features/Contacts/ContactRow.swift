import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI
import UIKit

struct ContactRow: View {
    let item: ContactListItem
    var display: ProfileDisplay? = nil
    var avatarImage: SendableImage? = nil

    var body: some View {
        let key = ProfileViewLookupKey(userID: item.userID, context: .relationship)
        HStack(spacing: 14) {
            if let avatarImage {
                Image(uiImage: avatarImage.image).resizable().scaledToFill()
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 15.36))
                    .accessibilityHidden(true)
            } else {
                AuthorizedAvatarView(key: key, size: 48)
            }
            if let display {
                Text(display.name ?? item.displayName)
                    .font(.body.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                AuthorizedProfileNameView(key: key, placeholder: "资料暂不可用")
                    .font(.body.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(.vertical, 6)
    }
}
