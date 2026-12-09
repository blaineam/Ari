import MarkdownUI
import SwiftUI
import Splash

struct MessageCell: View {
    var contentMessage: String
    var isCurrentUser: Bool
    var timestamp: Date? = nil
    var onRetry: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil
    var onRepeat: (() -> Void)? = nil

    @Environment(\.colorScheme) var colorScheme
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
                Markdown(contentMessage)
                    .textSelection(.enabled)
                    .padding(10)
                    .markdownBlockStyle(\.codeBlock) {
                        codeBlock($0)
                    }
                    .markdownCodeSyntaxHighlighter(.splash(theme: self.theme))
                    .markdownImageProvider(DataURLImageProvider())
                    // A link in model text opens only if it is a web or mail link.
                    // `file:` (a .command or .app the model just wrote), `ari:`,
                    // `shortcuts:`, `x-apple.systempreferences:` and the rest
                    // would otherwise be launched by one tap.
                    .environment(\.openURL, OpenURLAction { url in
                        MarkdownLinkPolicy.allows(url) ? .systemAction : .discarded
                    })
                    .markdownTextStyle(\.text) {
                        FontFamilyVariant(.normal)
                        FontSize(.em(0.85))
                        ForegroundColor(Color.primary)
                    }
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

    @ViewBuilder
      private func codeBlock(_ configuration: CodeBlockConfiguration) -> some View {
        if let proposal = SongProposal.from(language: configuration.language, content: configuration.content) {
            SongProposalCard(proposal: proposal)
        } else {
            plainCodeBlock(configuration)
        }
    }

    @ViewBuilder
      private func plainCodeBlock(_ configuration: CodeBlockConfiguration) -> some View {
        VStack(spacing: 0) {
          HStack {
            Text(configuration.language ?? "plain text")
                  .font(.system(.headline, design: .monospaced))
              .fontWeight(.semibold)
              .foregroundColor(Color(theme.plainTextColor))
              .padding(.leading,5)
            Spacer()
              Button {
                  copyToClipboard(configuration.content)
              } label: {
                 Image(systemName: "clipboard")
                      .resizable()
                      .aspectRatio(contentMode: .fit)
                      .frame(width: 15, height: 15, alignment: .center)
                      .padding(5)
              }.background(.secondary.opacity(0.2))
                  .cornerRadius(20).padding(0).buttonStyle(PlainButtonStyle())
          }
          .padding(.horizontal, 5)
          .padding(.vertical, 5)
          .background {
            Color(theme.backgroundColor)
          }

          Divider()

          ScrollView(.horizontal) {
            configuration.label
              .relativeLineSpacing(.em(0.25))
              .markdownTextStyle {
                FontFamilyVariant(.monospaced)
                FontSize(.em(0.85))
              }
              .padding(10)
          }
        }
        .background(Color.secondarySystemBackground)
        .clipShape(RoundedRectangle(cornerRadius: 15))
        .markdownMargin(top: .zero, bottom: .em(0.8))
      }

      private var theme: Splash.Theme {
        // NOTE: We are ignoring the Splash theme font
        switch self.colorScheme {
        case .dark:
            return .midnight(withFont: .init(size: 16))
        default:
            return .presentation(withFont: .init(size: 16))
        }
      }

    private func copyToClipboard(_ string: String) {
        #if os(macOS)
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(string, forType: .string)
        #elseif os(iOS)
          UIPasteboard.general.string = string
        #endif
      }

    func formatTimestamp(_ date: Date) -> String {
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

extension SwiftUICore.Color {
    #if os(macOS)
    static let secondarySystemBackground: SwiftUICore.Color = .init(NSColor.underPageBackgroundColor)
    static let systemBackground: SwiftUICore.Color = .init(NSColor.textBackgroundColor)
    #elseif os(iOS)
    static let secondarySystemBackground: SwiftUICore.Color = .init(UIColor.secondarySystemBackground)
    static let systemBackground: SwiftUICore.Color = .init(UIColor.systemBackground)
    #endif
}


/// A song the assistant proposed. Making it spends Suno credits, so it only
/// happens after the person taps Make and agrees.
struct SongProposalCard: View {
    let proposal: SongProposal
    @ObservedObject private var board = SoundboardModel.shared
    @State private var asking = false
    @State private var started = false
    @State private var showsLyrics = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "music.note")
                Text(verbatim: proposal.title ?? String(localized: "New song")).font(.headline).lineLimit(2)
            }
            if let style = proposal.style ?? proposal.description {
                Text(verbatim: style).font(.subheadline).foregroundStyle(.secondary)
            }
            if proposal.instrumental {
                Text("No vocals").font(.caption).foregroundStyle(.secondary)
            } else if proposal.voice != .any {
                Text(proposal.voice == .male ? "Male voice" : "Female voice")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let lyrics = proposal.lyrics {
                DisclosureGroup("Lyrics", isExpanded: $showsLyrics) {
                    Text(verbatim: lyrics).font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .font(.subheadline)
            }
            if started {
                Label("Suno is making 2 songs. Open Soundboard to listen.", systemImage: "checkmark.circle")
                    .font(.subheadline)
            }
            if let message = board.message, started || asking {
                Text(verbatim: message).font(.footnote).foregroundStyle(.orange)
            }
            HStack {
                Button {
                    asking = true
                } label: {
                    Label(board.isStarting ? "Making…" : "Make with Suno", systemImage: "wand.and.stars")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!board.sunoIsReady || board.isStarting || started)
                Button {
                    board.load(proposal)
                    NotificationCenter.default.post(name: .openSoundboard, object: nil)
                } label: {
                    Text(started ? "Open Soundboard" : "Edit in Soundboard")
                }
                .buttonStyle(.bordered)
            }
            if !board.sunoIsReady {
                Text("Connect Suno in Soundboard to make this song.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondarySystemBackground)
        .clipShape(RoundedRectangle(cornerRadius: 15))
        .confirmationDialog("Make 2 songs with Suno?", isPresented: $asking, titleVisibility: .visible) {
            Button("Make 2 Songs") {
                Task { started = await board.make(proposal) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This uses your Suno credits.")
        }
    }
}


/// Which links in model-written markdown a tap may open.
enum MarkdownLinkPolicy {
    static func allows(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "https", "http", "mailto": return true
        default: return false
        }
    }
}
