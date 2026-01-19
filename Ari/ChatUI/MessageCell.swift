import Textual
import SwiftUI

struct MessageCell: View {
    var contentMessage: String
    var isCurrentUser: Bool
    var timestamp: Date? = nil
    var onRetry: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil
    var onRepeat: (() -> Void)? = nil

    var body: some View {
        Group {
            if isCurrentUser {
                // User messages: display as plain text (no markdown parsing)
                Text(contentMessage)
                    .textSelection(.enabled)
                    .padding(10)
                    .font(.system(size: 14))
            } else {
                // Bot messages: parse as markdown for formatting
                StructuredText(markdown: contentMessage)
                    .textual.textSelection(.enabled)
                    .textual.overflowMode(.scroll)
                    .padding(10)
                    .font(.system(size: 14))
            }
        }
        .background(isCurrentUser ? Color.accentColor : .gray.opacity(0.4))
        .foregroundColor(isCurrentUser ? .white : Color.primary)
        .cornerRadius(20)
            .contextMenu {
                // Timestamp label at the top
                if let timestamp = timestamp {
                    Label(formatTimestamp(timestamp), systemImage: "clock")
                    Divider()
                }

                Button {
                    #if os(macOS)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(contentMessage, forType: .string)
                    #else
                        UIPasteboard.general.string = contentMessage
                    #endif
                } label: {
                    HStack {
                        Image(systemName: "doc.on.doc")
                        Text("Copy")
                    }
                }

                if isCurrentUser, let onRetry = onRetry {
                    Button {
                        onRetry()
                    } label: {
                        HStack {
                            Image(systemName: "arrow.clockwise")
                            Text("Retry Query")
                        }
                    }
                }

                if isCurrentUser, let onRepeat = onRepeat {
                    Button {
                        onRepeat()
                    } label: {
                        HStack {
                            Image(systemName: "repeat")
                            Text("Repeat Prompt")
                        }
                    }
                }

                if let onDelete = onDelete {
                    Button(role: .destructive) {
                        onDelete()
                    } label: {
                        HStack {
                            Image(systemName: "trash")
                            Text("Delete Message")
                        }
                    }
                }
            }
            .onTapGesture {}
            .onLongPressGesture(perform: {})
    }
    

    private func formatTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        let calendar = Calendar.current

        if calendar.isDateInToday(date) {
            formatter.dateFormat = "h:mm a"
            return "Today at \(formatter.string(from: date))"
        } else if calendar.isDateInYesterday(date) {
            formatter.dateFormat = "h:mm a"
            return "Yesterday at \(formatter.string(from: date))"
        } else {
            formatter.dateFormat = "MMM d, h:mm a"
            return formatter.string(from: date)
        }
    }
}

#Preview {
    VStack {
        MessageCell(contentMessage: "This is a single message cell.", isCurrentUser: false)

        MessageCell(contentMessage: "This is a single message cell.", isCurrentUser: true)
    }
}

