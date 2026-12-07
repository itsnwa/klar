import SwiftUI

/// A history entry, an earlier pick or a site shortcut's earlier search.
struct URLSuggestionRow: View {
    let suggestion: HistoryEntryData
    let isSelected: Bool
    @State private var isHovering: Bool = false
    @EnvironmentObject var tabManager: TabManager
    
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                .font(.system(size: 16, weight: .medium))
                .foregroundColor(isSelected ? .white.opacity(0.8) : .primary.opacity(0.6))
                .frame(width: 22, height: 22, alignment: .center)

            VStack(alignment: .leading, spacing: 2) {
                Text(suggestion.title)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(isSelected ? .white : .primary)
                    .lineLimit(1)
                
                Text(URLUtilities.cleanURL(suggestion.url))
                    .font(.system(size: 12))
                    .foregroundColor(isSelected ? .white.opacity(0.6) : .primary.opacity(0.6))
                    .lineLimit(1)
            }
            
            Spacer()
            
            // Delete button (visible on hover)
            if isHovering {
                Button(action: {
                    tabManager.deleteHistoryEntry(suggestion)
                    // Post notification to update suggestions
                    NotificationCenter.default.post(name: .commandPaletteUpdateSelection, object: tabManager)
                }) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .onHover { hovering in
            if isHovering != hovering {
                isHovering = hovering
            }
        }
    }
} 
