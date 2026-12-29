import SwiftUI
import AppKit

/// The user's sent message owns its preview; the composer can be cleared independently.
struct SentQuestion: View {
    let text: String
    let preview: Data?
    var compact = false
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let preview {
                SentImageView(data: preview, compact: compact).equatable()
            }
            if !text.isEmpty {
                Text(verbatim: text).textSelection(.enabled)
                    .font(compact ? .callout : .system(size: 15)).lineSpacing(2)
                    .lineLimit(compact ? 3 : nil)
            }
        }
        .padding(.vertical, 8).padding(.horizontal, 12)
        .background(Color.primary.opacity(0.065), in: .rect(cornerRadius: 9))
        .frame(maxWidth: compact ? 410 : 530, alignment: .trailing)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sentQuestion")
    }
}

/// Equality avoids decoding the same preview on each streamed answer fragment.
struct SentImageView: View, Equatable {
    let data: Data
    let compact: Bool
    var body: some View {
        if let image = NSImage(data: data) {
            Image(nsImage: image).resizable().scaledToFit()
                .frame(maxWidth: compact ? 180 : 260, maxHeight: compact ? 105 : 190)
                .clipShape(.rect(cornerRadius: 10))
                .accessibilityLabel("Отправленное изображение")
                .accessibilityIdentifier("sentImagePreview")
        }
    }
}
