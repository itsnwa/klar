import SwiftUI

/// A site's front page whose host the typed text is the start of: one
/// whose pages were visited, or a popular one (`PopularSites`) not yet.
struct PopularSiteRow: View {
    let host: String
    let isVisited: Bool
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 12) {
            // Downloaded if it isn't cached (a site not visited yet)
            FaviconView(url: "https://\(host)", size: 22, fallbackText: host)

            VStack(alignment: .leading, spacing: 2) {
                Text(host)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(isSelected ? .white : .primary)
                    .lineLimit(1)

                Text(isVisited ? "Visited Site" : "Suggested Site")
                    .font(.system(size: 12))
                    .foregroundColor(isSelected ? .white.opacity(0.6) : .primary.opacity(0.6))
                    .lineLimit(1)
            }

            Spacer()
        }
    }
}
