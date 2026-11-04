import AppKit
import SwiftUI

struct SearchView: View {
    @Bindable var model: SearchModel

    @Environment(\.uiScale) private var scale
    @FocusState private var focus: Field?

    private enum Field { case pattern, filter }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(scale(12))
            Divider()
            SearchResultsTable(model: model, version: model.rowsVersion, scale: scale)
            Divider()
            footer
        }
        .font(.system(size: scale(12)))
        .defaultFocus($focus, .pattern)
        .onAppear(perform: focusPattern)
        .onChange(of: model.focusRequest) { focusPattern() }
    }

    private var header: some View {
        HStack(spacing: scale(8)) {
            TextField("Name pattern, e.g. *.swift; report*", text: $model.pattern)
                .textFieldStyle(.roundedBorder)
                .focused($focus, equals: .pattern)
                .onSubmit(search)
                .frame(width: scale(260))
            Toggle("Hidden files", isOn: $model.includeHidden)
            if model.isSearching {
                Button("Stop", action: model.stop)
            } else {
                Button("Search", action: search)
                    .keyboardShortcut(.defaultAction)
                    .disabled(FileSearcher.globs(from: model.pattern).isEmpty)
            }
            Spacer(minLength: scale(16))
            Image(systemName: "line.3.horizontal.decrease")
                .foregroundStyle(.secondary)
            TextField("Filter results", text: $model.filter)
                .textFieldStyle(.roundedBorder)
                .focused($focus, equals: .filter)
                .onSubmit { model.focusTable() }
                .frame(minWidth: scale(140), maxWidth: scale(320))
                .help("Text matches anywhere in the path; wildcards match the name")
        }
    }

    /// Tinted so it reads as the window's status bar rather than as one more row of results.
    private var footer: some View {
        HStack(spacing: scale(8)) {
            if model.isSearching { ProgressView().controlSize(.small) }
            Text(model.status)
                .monospacedDigit()
                .layoutPriority(1)
            if model.isSearching {
                Text(model.currentDirectory)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(model.currentDirectory)
            }
            Spacer(minLength: scale(8))
            Button("Preview", action: model.preview)
                .disabled(model.selection.isEmpty)
            Button("Go to File", action: model.goToFile)
                .disabled(model.selection.isEmpty)
            Button("Open in Panel", action: model.openInPanel)
                .disabled(model.rows.isEmpty)
                .help("List the results shown in a new tab of the active pane")
        }
        .padding(.horizontal, scale(12))
        .padding(.vertical, scale(8))
        .background(Color.accentColor.opacity(0.14))
    }

    /// Focuses the pattern and selects it, so typing replaces the last search outright.
    ///
    /// Deferred twice: the hosting view is not in a window yet on first appearance, and the field
    /// editor only exists once focus has actually moved.
    private func focusPattern() {
        DispatchQueue.main.async {
            focus = .pattern
            DispatchQueue.main.async {
                if let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
                    editor.selectAll(nil)
                }
            }
        }
    }

    private func search() {
        model.start()
        focus = nil
        model.focusTable()
    }
}
