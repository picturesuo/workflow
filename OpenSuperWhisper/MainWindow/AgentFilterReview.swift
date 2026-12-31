import SwiftUI

/// New filter showing a filter another program proposed in a
/// `.workflowfilter` file: who made it, the filter in the page's own editor,
/// its paste style and the files it trains from after Save filter.
struct AgentFilterReview: View {
    let file: AgentFilterFile
    /// What Save filter sends of the listed files to the provider.
    var privacyLine = ""
    var defaults: UserDefaults = .standard
    /// The saved filter and the readable files to train it from; nil after Cancel.
    let onDone: (CustomCleanupFilter?, [URL]) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        FilterPanel {
            FilterPanelTitle("New filter").accessibilityAddTraits(.isHeader)
            Text(Self.madeByLine(file.madeBy))
                .font(.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            FilterEditor(draft: file.filter, saveTitle: "Save filter", savesOnReturn: false, beforeButtons: AnyView(fileDetails), defaults: defaults) { saved in
                onDone(saved, saved == nil ? [] : usableFiles)
            }
        }
        // Nothing here is saved yet, so leaving always asks.
        .unsavedFilterWork(true)
    }

    /// The paste style and the files to train from, which the editor has no fields for.
    @ViewBuilder
    private var fileDetails: some View {
        if let style = file.filter.pasteStyle {
            VStack(alignment: .leading, spacing: 6) {
                Text("Pastes as \(style.summary)").font(.body)
                PasteStyleSample(style: style)
            }
        }
        if !file.trainFrom.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("After you save, it trains from").font(.body)
                ForEach(file.trainFrom, id: \.self) { url in
                    trainingRow(url)
                }
                // Nothing is sent when no listed file can be used.
                if !privacyLine.isEmpty, !usableFiles.isEmpty {
                    PrivacyLineText(text: privacyLine, font: .body)
                }
            }
        }
    }

    private var usableFiles: [URL] { file.trainFrom.filter { Self.problem(with: $0) == nil } }

    static func madeByLine(_ madeBy: String) -> String {
        "Made by \(madeBy). Nothing is saved until you press Save filter."
    }

    /// Why a listed file can't train the filter, or nil when it can.
    static func problem(with url: URL) -> String? {
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            return "\(url.lastPathComponent) can’t be found or read, so it won’t be used."
        }
        guard DocumentTextExtractor.isSupported(url) else {
            return "\(url.lastPathComponent) isn’t a PDF, Word, RTF, OpenDocument or plain text file, so it won’t be used."
        }
        return nil
    }

    @ViewBuilder
    private func trainingRow(_ url: URL) -> some View {
        if let problem = Self.problem(with: url) {
            Label(problem, systemImage: "exclamationmark.triangle.fill")
                .font(.body)
                .foregroundStyle(ThemePalette.caution(colorScheme))
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Label(url.lastPathComponent, systemImage: "doc.text")
                .font(.body)
                .help(url.path)
        }
    }
}

/// Why WorkFlow didn't open a filter file, above New filter's usual box.
struct AgentFilterRefusal: View {
    let fileName: String
    let reason: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        FilterPanel {
            Label("WorkFlow didn’t open \(fileName). \(reason) Nothing was saved.", systemImage: "exclamationmark.triangle.fill")
                .font(.body)
                .foregroundStyle(ThemePalette.caution(colorScheme))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
