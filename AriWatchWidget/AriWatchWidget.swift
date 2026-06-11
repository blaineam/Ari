//
//  AriWatchWidget.swift
//  AriWatchWidget
//
//  "Ask Ari" complication / Smart Stack widget. Tapping it deep-launches
//  the watch app straight into the question input (ari://ask).
//

import SwiftUI
import WidgetKit

struct AskAriEntry: TimelineEntry {
    let date: Date
}

struct AskAriProvider: TimelineProvider {
    func placeholder(in context: Context) -> AskAriEntry {
        AskAriEntry(date: .now)
    }

    func getSnapshot(in context: Context, completion: @escaping (AskAriEntry) -> Void) {
        completion(AskAriEntry(date: .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<AskAriEntry>) -> Void) {
        // Static complication — one entry, never refreshed.
        completion(Timeline(entries: [AskAriEntry(date: .now)], policy: .never))
    }
}

struct AskAriWidgetView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        content
            .widgetURL(URL(string: "ari://ask"))
            .containerBackground(.fill.tertiary, for: .widget)
    }

    @ViewBuilder
    private var content: some View {
        switch family {
        case .accessoryCorner, .accessoryCircular:
            Image(systemName: "bubble.left.and.bubble.right.fill")
                .font(.title3)
                .widgetLabel("Ask Ari")
        case .accessoryInline:
            Label("Ask Ari", systemImage: "bubble.left.and.bubble.right.fill")
        default: // .accessoryRectangular (Smart Stack)
            HStack(spacing: 8) {
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .font(.title3)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Ask Ari")
                        .font(.headline)
                    Text("Dictate a question")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        }
    }
}

struct AskAriWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "AskAriWidget", provider: AskAriProvider()) { _ in
            AskAriWidgetView()
        }
        .configurationDisplayName("Ask Ari")
        .description("Jump straight into a question for Ari on your iPhone.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryInline, .accessoryRectangular])
    }
}

@main
struct AriWatchWidgetBundle: WidgetBundle {
    var body: some Widget {
        AskAriWidget()
    }
}
