import MarkdownUI
import SwiftUI
import Splash

struct MessageCell: View {
    var contentMessage: String
    var isCurrentUser: Bool

    @Environment(\.colorScheme) var colorScheme
    var body: some View {
        Markdown(contentMessage)
            .padding(10)
            .markdownBlockStyle(\.codeBlock) {
                codeBlock($0)
            }
            .markdownCodeSyntaxHighlighter(.splash(theme: self.theme))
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
                    HStack {
                        Image(systemName: "doc.on.doc")
                        Text("Copy")
                    }
                }
            }
            .onTapGesture {}
            .onLongPressGesture(perform: {})
    }
    
    @ViewBuilder
      private func codeBlock(_ configuration: CodeBlockConfiguration) -> some View {
        VStack(spacing: 0) {
          HStack {
            Text(configuration.language ?? "plain text")
                  .font(.system(.headline, design: .monospaced))
              .fontWeight(.semibold)
              .foregroundColor(Color(theme.plainTextColor))
              .padding(.leading, 20)
            Spacer()
              Button {
                  copyToClipboard(configuration.content)
              } label: {
                 Image(systemName: "clipboard")
                      .resizable()
                      .aspectRatio(contentMode: .fit)
                      .frame(width: 20, height: 20, alignment: .center)
                      .padding(10)
              }.background(.secondary.opacity(0.2))
                  .cornerRadius(30).padding(0).buttonStyle(PlainButtonStyle())
          }
          .padding(.horizontal, 10)
          .padding(.vertical, 10)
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
              .padding(30)
          }
        }
        .background(Color.secondarySystemBackground)
        .clipShape(RoundedRectangle(cornerRadius: 30))
        .markdownMargin(top: .zero, bottom: .em(0.8))
      }

      private var theme: Splash.Theme {
        // NOTE: We are ignoring the Splash theme font
        switch self.colorScheme {
        case .dark:
            return .wwdc18(withFont: .init(size: 16))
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
