import SwiftUI
import PastaCore

struct EntryRowView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let entry: ClipboardEntry

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: entry.contentType.iconName)
                .font(.subheadline.weight(.medium))
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(entry.contentType.tintColor)
                .frame(width: 28, height: 28)
                .background(entry.contentType.tintColor.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(entry.content.prefix(200))
                    .font(.subheadline)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 4 : 2)
                    .foregroundStyle(.primary)

                if dynamicTypeSize.isAccessibilitySize {
                    metadata(layout: verticalMetadata, includesSource: true)
                } else {
                    ViewThatFits(in: .horizontal) {
                        metadata(layout: horizontalMetadata, includesSource: true)
                            .fixedSize(horizontal: true, vertical: false)
                        metadata(layout: horizontalMetadata, includesSource: false)
                            .fixedSize(horizontal: true, vertical: false)
                        metadata(layout: verticalMetadata, includesSource: false)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var horizontalMetadata: AnyLayout { AnyLayout(HStackLayout(spacing: 6)) }
    private var verticalMetadata: AnyLayout { AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) }

    private func metadata(layout: AnyLayout, includesSource: Bool) -> some View {
        layout {
            Text(entry.isMixedContent ? "Mixed · \(entry.contentType.displayName)" : entry.contentType.displayName)
                .fontWeight(.medium)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(entry.contentType.tintColor.opacity(0.12))
                .foregroundStyle(entry.contentType.tintColor)
                .clipShape(Capsule())

            if !entry.allowsCloudUpload {
                Image(systemName: "lock.fill")
                    .accessibilityLabel("Kept on this device")
                    .accessibilityIdentifier("history.row.localOnly")
            }

            if includesSource, let sourceApp = entry.sourceApp {
                Text(sourceApp.components(separatedBy: ".").last ?? sourceApp)
            }

            Text(entry.timestamp, style: .relative)

            if entry.copyCount > 1 {
                Text("×\(entry.copyCount)")
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }
}
