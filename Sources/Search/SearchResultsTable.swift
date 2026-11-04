import AppKit
import SwiftUI

/// The result list, as a plain `NSTableView`.
///
/// SwiftUI's `Table` decides column widths for itself: it handed every window resize to the last
/// column, then to all of them, and reshuffled the columns once on first display. Here the Path
/// column is sized by hand to take whatever the fixed columns leave, so the others stay packed
/// against the right edge.
struct SearchResultsTable: NSViewRepresentable {
    let model: SearchModel
    /// `model.rowsVersion`, passed in so a change re-runs `updateNSView`.
    let version: Int
    let scale: UIScale

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> FittingScrollView {
        let coordinator = context.coordinator
        let table = NSTableView()
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.usesAlternatingRowBackgroundColors = true
        table.style = .plain
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsColumnReordering = false

        for column in Column.allCases {
            let tableColumn = NSTableColumn(identifier: column.identifier)
            tableColumn.title = column.title
            tableColumn.sortDescriptorPrototype = NSSortDescriptor(
                key: column.identifier.rawValue, ascending: true)
            tableColumn.resizingMask = .userResizingMask
            tableColumn.headerCell.alignment = column.alignment
            table.addTableColumn(tableColumn)
        }

        table.dataSource = coordinator
        table.delegate = coordinator
        table.target = coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked)
        table.menu = coordinator.makeMenu()

        let scroll = FittingScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.onLayout = { [weak coordinator] in coordinator?.fitPathColumn() }

        coordinator.table = table
        model.tableView = table
        coordinator.apply(scale)
        coordinator.syncSortIndicator()
        coordinator.reload()
        return scroll
    }

    func updateNSView(_ scroll: FittingScrollView, context: Context) {
        let coordinator = context.coordinator
        if coordinator.scale != scale { coordinator.apply(scale) }
        if coordinator.version != version {
            coordinator.version = version
            coordinator.syncSortIndicator()
            coordinator.reload()
        }
    }

    enum Column: String, CaseIterable {
        case path, ext, size, modified

        var identifier: NSUserInterfaceItemIdentifier { .init(rawValue) }

        var title: String {
            switch self {
            case .path: return "Path"
            case .ext: return "Ext"
            case .size: return "Size"
            case .modified: return "Modified"
            }
        }

        var alignment: NSTextAlignment { self == .size ? .right : .left }

        var field: SearchResultComparator.Field {
            switch self {
            case .path: return .path
            case .ext: return .ext
            case .size: return .size
            case .modified: return .modified
            }
        }

        /// Fixed widths, in unscaled points; nil for Path, which takes the rest, and for
        /// Modified, which is measured from the date text itself.
        var width: CGFloat? {
            switch self {
            case .path, .modified: return nil
            case .ext: return 46
            case .size: return 76
            }
        }
    }

    /// Calls back after every layout, which is when the visible width may have changed.
    final class FittingScrollView: NSScrollView {
        var onLayout: (() -> Void)?

        override func layout() {
            super.layout()
            onLayout?()
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        let model: SearchModel
        weak var table: NSTableView?
        var version = -1
        private(set) var scale = UIScale.standard
        /// Set while the table is being changed from the model, so the change does not echo
        /// back into the model as a user selection.
        private var isSyncing = false
        private var rows: [SearchResult] = []
        private var font = NSFont.systemFont(ofSize: 12)
        private var numericFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)

        init(model: SearchModel) {
            self.model = model
        }

        // MARK: Layout

        func apply(_ scale: UIScale) {
            self.scale = scale
            font = .systemFont(ofSize: scale(12))
            numericFont = .monospacedDigitSystemFont(ofSize: scale(12), weight: .regular)
            guard let table else { return }
            table.rowHeight = scale(20)
            for column in Column.allCases {
                guard let width = column.width,
                    let tableColumn = table.tableColumn(withIdentifier: column.identifier)
                else { continue }
                tableColumn.width = scale(width)
                tableColumn.minWidth = scale(30)
            }
            table.tableColumn(withIdentifier: Column.path.identifier)?.minWidth = scale(160)
            if let modified = table.tableColumn(withIdentifier: Column.modified.identifier) {
                modified.minWidth = scale(30)
                modified.width = Self.dateWidth(in: numericFont)
            }
            fitPathColumn()
            table.reloadData()
        }

        /// Exactly what the widest date needs: its text in the row font, plus the cell's own
        /// insets and the text field's padding. Guessing a fixed number either clipped it or
        /// left a gap.
        static func dateWidth(in font: NSFont) -> CGFloat {
            let sample = "8888-88-88 88:88"
            let field = NSTextField(labelWithString: sample)
            field.font = font
            // 2 pt leading and trailing inside the cell, as laid out in `cell(for:in:)`.
            return ceil(field.intrinsicContentSize.width) + 4 + 2
        }

        /// Gives Path every point the other columns do not use.
        func fitPathColumn() {
            guard let table, let clip = table.enclosingScrollView?.contentView,
                let path = table.tableColumn(withIdentifier: Column.path.identifier)
            else { return }
            let others = table.tableColumns.filter { $0 !== path }
            let used = others.reduce(0) { $0 + $1.width }
            let spacing = table.intercellSpacing.width * CGFloat(table.tableColumns.count)
            let width = max(path.minWidth, clip.bounds.width - used - spacing)
            if abs(path.width - width) > 0.5 { path.width = width }
        }

        func tableViewColumnDidResize(_ notification: Notification) {
            let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn
            if column?.identifier != Column.path.identifier { fitPathColumn() }
        }

        // MARK: Data

        func reload() {
            guard let table else { return }
            isSyncing = true
            defer { isSyncing = false }
            rows = model.rows
            table.reloadData()
            let selected = model.selection
            guard !selected.isEmpty else { return }
            let indexes = IndexSet(rows.indices.filter { selected.contains(rows[$0].id) })
            table.selectRowIndexes(indexes, byExtendingSelection: false)
        }

        func syncSortIndicator() {
            guard let table, let order = model.sortOrder.first,
                let column = Column.allCases.first(where: { $0.field == order.field })
            else { return }
            let descriptor = NSSortDescriptor(
                key: column.identifier.rawValue, ascending: order.order == .forward)
            guard table.sortDescriptors.first != descriptor else { return }
            isSyncing = true
            table.sortDescriptors = [descriptor]
            isSyncing = false
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(
            _ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int
        ) -> NSView? {
            guard let tableColumn, let column = Column(rawValue: tableColumn.identifier.rawValue),
                rows.indices.contains(row)
            else { return nil }
            let result = rows[row]
            let cell = self.cell(for: column, in: tableView)
            let field = cell.textField
            switch column {
            case .path:
                field?.stringValue = result.path
                field?.toolTip = result.path
                cell.imageView?.image = NSWorkspace.shared.icon(forFile: result.path)
            case .ext:
                field?.stringValue = result.ext
            case .size:
                field?.stringValue = result.isDirectory ? "<DIR>" : Formatters.size(result.size)
            case .modified:
                field?.stringValue = Formatters.timestamp.string(from: result.modified)
            }
            field?.font = column == .path || column == .ext ? font : numericFont
            return cell
        }

        private func cell(for column: Column, in tableView: NSTableView) -> NSTableCellView {
            if let reused = tableView.makeView(withIdentifier: column.identifier, owner: nil)
                as? NSTableCellView
            {
                updateIconSize(reused)
                return reused
            }
            let cell = NSTableCellView()
            cell.identifier = column.identifier

            let field = NSTextField(labelWithString: "")
            field.lineBreakMode = .byTruncatingTail
            field.alignment = column.alignment
            field.translatesAutoresizingMaskIntoConstraints = false
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            cell.addSubview(field)
            cell.textField = field

            var constraints = [
                field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            ]
            if column == .path {
                let icon = NSImageView()
                icon.translatesAutoresizingMaskIntoConstraints = false
                icon.imageScaling = .scaleProportionallyUpOrDown
                cell.addSubview(icon)
                cell.imageView = icon
                constraints += [
                    icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 4),
                ]
            } else {
                constraints.append(
                    field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2))
            }
            NSLayoutConstraint.activate(constraints)
            updateIconSize(cell)
            return cell
        }

        /// Icon constraints are swapped rather than edited, so a zoom change resizes reused cells.
        private func updateIconSize(_ cell: NSTableCellView) {
            guard let icon = cell.imageView else { return }
            let side = scale(16)
            for constraint in icon.constraints where constraint.firstAttribute == .width
                || constraint.firstAttribute == .height
            {
                constraint.constant = side
            }
            if icon.constraints.isEmpty {
                NSLayoutConstraint.activate([
                    icon.widthAnchor.constraint(equalToConstant: side),
                    icon.heightAnchor.constraint(equalToConstant: side),
                ])
            }
        }

        // MARK: Selection and sorting

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncing, let table else { return }
            model.selection = Set(table.selectedRowIndexes.compactMap {
                rows.indices.contains($0) ? rows[$0].id : nil
            })
        }

        func tableView(
            _ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]
        ) {
            guard !isSyncing, let descriptor = tableView.sortDescriptors.first,
                let key = descriptor.key, let column = Column(rawValue: key)
            else { return }
            model.sortOrder = [
                SearchResultComparator(
                    field: column.field, order: descriptor.ascending ? .forward : .reverse)
            ]
        }

        @objc func doubleClicked() {
            guard let table, table.clickedRow >= 0 else { return }
            model.goToFile()
        }

        // MARK: Context menu

        func makeMenu() -> NSMenu {
            let menu = NSMenu()
            menu.delegate = self
            let items: [(String, Selector)] = [
                ("Preview", #selector(preview)),
                ("View as Text", #selector(viewAsText)),
                ("Go to File", #selector(goToFile)),
                ("", Selector(("separator"))),
                ("Open", #selector(open)),
                ("Reveal in Finder", #selector(reveal)),
                ("Copy Path", #selector(copyPath)),
            ]
            for (title, action) in items {
                if title.isEmpty {
                    menu.addItem(.separator())
                    continue
                }
                let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            }
            return menu
        }

        /// A right-click on a row outside the selection acts on that row alone, as in the Finder.
        func menuNeedsUpdate(_ menu: NSMenu) {
            guard let table, table.clickedRow >= 0,
                !table.selectedRowIndexes.contains(table.clickedRow)
            else { return }
            table.selectRowIndexes(IndexSet(integer: table.clickedRow), byExtendingSelection: false)
        }

        @objc private func preview() { model.preview() }
        @objc private func viewAsText() { model.viewAsText() }
        @objc private func goToFile() { model.goToFile() }
        @objc private func open() { model.open() }
        @objc private func reveal() { model.revealInFinder() }
        @objc private func copyPath() { model.copyPaths() }
    }
}
