import SwiftUI

/// Label row for a byte limit. Navigation is driven by the owning screen's
/// typed route so the picker stays a pure control.
struct ResourceByteLimitRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let title: String
    let value: Int64

    var body: some View {
        HStack(spacing: 12) {
            let vertical = dynamicTypeSize.isAccessibilitySize
            let layout = vertical ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
            layout {
                Text(title).frame(maxWidth: .infinity, alignment: .leading)
                Text(ResourceFormatting.bytes(value))
                    .multilineTextAlignment(vertical ? .leading : .trailing)
            }
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold)).accessibilityHidden(true)
        }
        .font(.body)
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(Color.primary)
        .accessibilityLabel(title)
        .accessibilityValue(ResourceFormatting.bytes(value))
    }
}

struct ResourceByteLimitOptions: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let value: Int64
    let options: [Int64]
    let optionPrefix: String
    let select: (Int64) -> Void

    var body: some View {
        List(options, id: \.self) { bytes in
            Button {
                select(bytes)
                dismiss()
            } label: {
                HStack {
                    Text(ResourceFormatting.bytes(bytes))
                    Spacer()
                    if bytes == value { Image(systemName: "checkmark").accessibilityHidden(true) }
                }.foregroundStyle(Color.primary).frame(minHeight: 44)
            }
            .accessibilityIdentifier(optionPrefix + String(bytes))
            .accessibilityAddTraits(bytes == value ? .isSelected : [])
        }
        .groupedPageSurface().listRowSpacing(0)
        .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
    }
}
