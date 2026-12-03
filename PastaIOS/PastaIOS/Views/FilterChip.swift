import SwiftUI

struct FilterChip: View {
    let title: String
    var icon: String?
    var count: Int?
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption2.bold())
                        .accessibilityHidden(true)
                }
                if let icon {
                    Image(systemName: icon)
                        .font(.caption2)
                }
                Text(title)
                    .font(.caption)
                    .fontWeight(.medium)
                if let count {
                    Text("\(count)")
                        .font(.caption2)
                        .fontWeight(.semibold)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(isSelected ? Color("FilterSelection") : Color(.systemGray5))
            .foregroundStyle(isSelected ? Color(.systemBackground) : Color(.label))
            .clipShape(Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title)\(count.map { ", \($0) items" } ?? "")")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
