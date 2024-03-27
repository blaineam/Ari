import MarkdownUI
import SwiftUI

struct MessageCell: View {
    var contentMessage: String
    var isCurrentUser: Bool

    var body: some View {
        Markdown(contentMessage)
            .padding(10)
            .markdownTextStyle(\.text) {
                FontFamilyVariant(.normal)
                FontSize(.em(0.85))
                ForegroundColor(isCurrentUser ? .white : Color.primary)
            }
            .background(isCurrentUser ? Color.accentColor : .gray.opacity(0.4))
            .cornerRadius(20)
            .contextMenu {
                Button {
                    #if os(macOS)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(contentMessage, forType: .string)
                    #else
                        UIPasteboard.general.string = contentMessage
                    #endif
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
            }
            .onTapGesture {}
            .onLongPressGesture(perform: {})
    }
}

#Preview {
    VStack {
        MessageCell(contentMessage: "This is a single message cell.", isCurrentUser: false)

        MessageCell(contentMessage: "This is a single message cell.", isCurrentUser: true)
    }
}
