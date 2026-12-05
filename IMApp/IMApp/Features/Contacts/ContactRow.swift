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
        HStack(spacing: 14) {
            AuthorizedAvatarView(key: key, size: 48)
            AuthorizedProfileNameView(key: key, placeholder: "资料暂不可用")
                .font(.body.weight(.medium))
                .frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, 6)
    }
}
