// Copyright (C) 2024-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.

import Cocoa

@objc protocol PreferencesViewControllerProtocol {
    @objc var identifier: String { get }
    @objc var toolbarItemImage: NSImage { get }
    @objc var toolbarItemLabel: String { get }
}

@objc(NCSettingsPagesProvider)
protocol SettingsPagesProvider {
    @objc var settingsPages: [NSViewController & PreferencesViewControllerProtocol] { get }
}

private typealias SettingsPaneController = NSViewController & PreferencesViewControllerProtocol

private func paneIdentifier(_ pane: SettingsPaneController) -> String {
    (pane as PreferencesViewControllerProtocol).identifier
}

private struct SidebarIconStyle {
    let symbolName: String
    let tintColor: NSColor
}

private enum SidebarRowItem {
    case sectionHeader(String)
    case pane(SettingsPaneController)
    case searchMatch(NCSettingsSearchMatch)
}

private func localizedPrefs(_ key: String, comment: String = "") -> String {
    NSLocalizedString(key, tableName: "Preferences", bundle: .main, value: key, comment: comment)
}

private func iconStyle(for identifier: String) -> SidebarIconStyle? {
    switch identifier {
    case "General", "PreferencesWindowGeneralTab":
        return SidebarIconStyle(symbolName: "gearshape.fill", tintColor: .systemGray)
    case "Themes", "PreferencesWindowThemesTab":
        return SidebarIconStyle(symbolName: "paintbrush.fill", tintColor: .systemPink)
    case "Language", "PreferencesWindowLanguageTab":
        return SidebarIconStyle(symbolName: "globe", tintColor: .systemBlue)
    case "Panels", "PreferencesWindowPanelsTab", "PanelsBehaviour", "PreferencesWindowPanelsBehaviourTab":
        return SidebarIconStyle(symbolName: "slider.horizontal.3", tintColor: .systemBlue)
    case "PanelsLayouts", "PreferencesWindowPanelsLayoutsTab":
        return SidebarIconStyle(symbolName: "rectangle.3.group.fill", tintColor: .systemIndigo)
    case "PanelsPresentation", "PreferencesWindowPanelsPresentationTab":
        return SidebarIconStyle(symbolName: "eye.fill", tintColor: .systemTeal)
    case "PanelsQuickSearch", "PreferencesWindowPanelsQuickSearchTab":
        return SidebarIconStyle(symbolName: "magnifyingglass", tintColor: .systemPurple)
    case "PanelsTags", "PreferencesWindowPanelsTagsTab":
        return SidebarIconStyle(symbolName: "tag.fill", tintColor: .systemOrange)
    case "Viewer", "PreferencesWindowViewerTab":
        return SidebarIconStyle(symbolName: "doc.text.magnifyingglass", tintColor: .systemTeal)
    case "ExternalEditors", "PreferencesWindowExternalEditorsTab":
        return SidebarIconStyle(symbolName: "pencil.and.outline", tintColor: .systemOrange)
    case "Terminal", "PreferencesWindowTerminalTab":
        return SidebarIconStyle(symbolName: "terminal.fill", tintColor: NSColor(calibratedWhite: 0.24, alpha: 1.0))
    case "Compression", "PreferencesWindowCompressionTab":
        return SidebarIconStyle(symbolName: "archivebox.fill", tintColor: .systemBrown)
    case "Tools", "PreferencesWindowToolsTab":
        return SidebarIconStyle(symbolName: "wrench.and.screwdriver.fill", tintColor: .systemGreen)
    case "Hotkeys", "PreferencesWindowHotkeysTab":
        return SidebarIconStyle(symbolName: "command", tintColor: .systemRed)
    default:
        return nil
    }
}

@MainActor
private final class SidebarBadgeView: NSView {
    private let imageView = NSImageView()
    private var badgeColor: NSColor = .systemGray

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 5.5
        layer?.masksToBounds = true

        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.imageScaling = .scaleProportionallyDown
        imageView.contentTintColor = .white
        addSubview(imageView)

        NSLayoutConstraint.activate([
            imageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            imageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            imageView.widthAnchor.constraint(equalToConstant: 14),
            imageView.heightAnchor.constraint(equalToConstant: 14),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = badgeColor.cgColor
    }

    func configure(for identifier: String, fallbackImage: NSImage?) {
        if let style = iconStyle(for: identifier),
           let symbol = NSImage(systemSymbolName: style.symbolName, accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            imageView.image = symbol.withSymbolConfiguration(config)
            imageView.contentTintColor = .white
            badgeColor = style.tintColor
        } else {
            imageView.image = fallbackImage
            imageView.contentTintColor = nil
            badgeColor = .clear
        }
        needsDisplay = true
    }
}

@MainActor
private final class SidebarPaneCellView: NSTableCellView {
    let badgeView = SidebarBadgeView(frame: .zero)
    let titleField = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        badgeView.translatesAutoresizingMaskIntoConstraints = false
        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.font = .systemFont(ofSize: 13)
        titleField.lineBreakMode = .byTruncatingTail
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        addSubview(badgeView)
        addSubview(titleField)
        textField = titleField

        NSLayoutConstraint.activate([
            badgeView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            badgeView.centerYAnchor.constraint(equalTo: centerYAnchor),
            badgeView.widthAnchor.constraint(equalToConstant: 20),
            badgeView.heightAnchor.constraint(equalToConstant: 20),

            titleField.leadingAnchor.constraint(equalTo: badgeView.trailingAnchor, constant: 8),
            titleField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

@MainActor
private final class SidebarSearchCellView: NSTableCellView {
    let badgeView = SidebarBadgeView(frame: .zero)
    let titleField = NSTextField(labelWithString: "")
    let subtitleField = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        badgeView.translatesAutoresizingMaskIntoConstraints = false
        titleField.translatesAutoresizingMaskIntoConstraints = false
        subtitleField.translatesAutoresizingMaskIntoConstraints = false

        titleField.font = .systemFont(ofSize: 12.5, weight: .medium)
        titleField.lineBreakMode = .byTruncatingTail
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        subtitleField.font = .systemFont(ofSize: 10.5)
        subtitleField.textColor = .secondaryLabelColor
        subtitleField.lineBreakMode = .byTruncatingTail
        subtitleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        addSubview(badgeView)
        addSubview(titleField)
        addSubview(subtitleField)
        textField = titleField

        NSLayoutConstraint.activate([
            badgeView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            badgeView.centerYAnchor.constraint(equalTo: centerYAnchor),
            badgeView.widthAnchor.constraint(equalToConstant: 20),
            badgeView.heightAnchor.constraint(equalToConstant: 20),

            titleField.leadingAnchor.constraint(equalTo: badgeView.trailingAnchor, constant: 8),
            titleField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            titleField.topAnchor.constraint(equalTo: topAnchor, constant: 4),

            subtitleField.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            subtitleField.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),
            subtitleField.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 1),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

@MainActor
private final class SidebarSectionCellView: NSTableCellView {
    let titleField = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.font = .systemFont(ofSize: 11, weight: .semibold)
        titleField.textColor = .secondaryLabelColor
        titleField.lineBreakMode = .byTruncatingTail
        addSubview(titleField)
        textField = titleField

        NSLayoutConstraint.activate([
            titleField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            titleField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            titleField.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

@MainActor
private final class SettingsDetailDocumentView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class SettingsSidebarViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    let searchField = NSSearchField()
    private let scrollView = NSScrollView()
    private let tableView = NSTableView()
    private let emptyLabel = NSTextField(labelWithString: "")

    private var rows: [SidebarRowItem] = []
    private var normalRows: [SidebarRowItem] = []
    private var panesByIdentifier: [String: SettingsPaneController] = [:]
    private var isUpdatingSelection = false

    var onSelectPane: ((String) -> Void)?
    var onSearchTextChanged: ((String) -> Void)?
    var onSelectSearchMatch: ((NCSettingsSearchMatch) -> Void)?

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 216, height: 640))

        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.placeholderString = localizedPrefs("Search", comment: "Settings sidebar search field placeholder")
        searchField.sendsSearchStringImmediately = true
        searchField.sendsWholeSearchString = false
        searchField.delegate = self

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("SidebarColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .sourceList
        tableView.backgroundColor = .clear
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.allowsEmptySelection = false
        tableView.allowsMultipleSelection = false
        tableView.floatsGroupRows = false
        tableView.delegate = self
        tableView.dataSource = self

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.documentView = tableView

        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.stringValue = localizedPrefs("No Matching Settings", comment: "Settings search empty state")
        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true

        root.addSubview(searchField)
        root.addSubview(scrollView)
        root.addSubview(emptyLabel)

        let topGuide = root.safeAreaLayoutGuide.topAnchor
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: topGuide, constant: 8),
            searchField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            searchField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),

            scrollView.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyLabel.topAnchor.constraint(equalTo: scrollView.topAnchor, constant: 32),
            emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: root.leadingAnchor, constant: 16),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -16),
        ])

        view = root
    }

    func configure(groups: [(String?, [SettingsPaneController])]) {
        var built: [SidebarRowItem] = []
        var lookup: [String: SettingsPaneController] = [:]
        for (header, panes) in groups where !panes.isEmpty {
            if let header, !header.isEmpty {
                built.append(.sectionHeader(header))
            }
            for pane in panes {
                built.append(.pane(pane))
                lookup[paneIdentifier(pane)] = pane
            }
        }
        normalRows = built
        panesByIdentifier = lookup
        rows = built
        emptyLabel.isHidden = true
        tableView.reloadData()
    }

    func showSearchResults(_ matches: [NCSettingsSearchMatch], activeQuery: Bool) {
        if !activeQuery {
            rows = normalRows
            emptyLabel.isHidden = true
            tableView.reloadData()
            return
        }
        rows = matches.map { .searchMatch($0) }
        emptyLabel.isHidden = !matches.isEmpty
        tableView.reloadData()
        if !matches.isEmpty {
            isUpdatingSelection = true
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            isUpdatingSelection = false
        }
    }

    func highlightPane(identifier: String) {
        guard searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        for (index, item) in rows.enumerated() {
            if case let .pane(pane) = item, paneIdentifier(pane) == identifier {
                isUpdatingSelection = true
                tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                tableView.scrollRowToVisible(index)
                isUpdatingSelection = false
                return
            }
        }
    }

    func focusSearchField() {
        view.window?.makeFirstResponder(searchField)
        searchField.currentEditor()?.selectAll(nil)
    }

    // MARK: - NSSearchFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        onSearchTextChanged?(searchField.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            if !searchField.stringValue.isEmpty {
                searchField.stringValue = ""
                onSearchTextChanged?("")
                return true
            }
            return false
        }
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            moveSearchSelection(delta: 1)
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) {
            moveSearchSelection(delta: -1)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            activateSelectedSearchMatch()
            return true
        }
        return false
    }

    private func moveSearchSelection(delta: Int) {
        guard !rows.isEmpty else { return }
        let current = tableView.selectedRow
        let start = current < 0 ? (delta > 0 ? -1 : rows.count) : current
        var next = start + delta
        while next >= 0 && next < rows.count {
            if case .sectionHeader = rows[next] {
                next += delta
                continue
            }
            tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
            tableView.scrollRowToVisible(next)
            return
        }
    }

    private func activateSelectedSearchMatch() {
        let row = tableView.selectedRow
        guard row >= 0 && row < rows.count else { return }
        if case let .searchMatch(match) = rows[row] {
            onSelectSearchMatch?(match)
        }
    }

    // MARK: - NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .sectionHeader = rows[row] {
            return true
        }
        return false
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .sectionHeader = rows[row] {
            return false
        }
        return true
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        switch rows[row] {
        case .sectionHeader:
            return 22
        case .pane:
            return 28
        case .searchMatch:
            return 40
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case let .sectionHeader(title):
            let id = NSUserInterfaceItemIdentifier("SidebarSectionCell")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? SidebarSectionCellView)
                ?? SidebarSectionCellView()
            cell.identifier = id
            cell.titleField.stringValue = title
            return cell

        case let .pane(pane):
            let id = NSUserInterfaceItemIdentifier("SidebarPaneCell")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? SidebarPaneCellView)
                ?? SidebarPaneCellView()
            cell.identifier = id
            cell.titleField.stringValue = pane.toolbarItemLabel
            cell.badgeView.configure(for: paneIdentifier(pane), fallbackImage: pane.toolbarItemImage)
            return cell

        case let .searchMatch(match):
            let id = NSUserInterfaceItemIdentifier("SidebarSearchCell")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? SidebarSearchCellView)
                ?? SidebarSearchCellView()
            cell.identifier = id
            cell.titleField.stringValue = match.title
            if !match.sectionTitle.isEmpty {
                cell.subtitleField.stringValue = "\(match.paneTitle) · \(match.sectionTitle)"
            } else {
                cell.subtitleField.stringValue = match.paneTitle
            }
            let fallback = panesByIdentifier[match.paneIdentifier]?.toolbarItemImage
            cell.badgeView.configure(for: match.paneIdentifier, fallbackImage: fallback)
            return cell
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isUpdatingSelection else { return }
        let row = tableView.selectedRow
        guard row >= 0 && row < rows.count else { return }
        switch rows[row] {
        case .sectionHeader:
            break
        case let .pane(pane):
            onSelectPane?(paneIdentifier(pane))
        case let .searchMatch(match):
            onSelectSearchMatch?(match)
        }
    }
}

private final class NotificationToken {
    private let token: NSObjectProtocol

    init(_ token: NSObjectProtocol) {
        self.token = token
    }

    deinit {
        NotificationCenter.default.removeObserver(token)
    }
}

@MainActor
private final class SettingsDetailViewController: NSViewController {
    private let scrollView = NSScrollView()
    private let documentView = SettingsDetailDocumentView()
    private var activeController: SettingsPaneController?
    private var clipFrameObserver: NotificationToken?
    private var paneFrameObserver: NotificationToken?
    private var isRelayingOut = false
    private var lastLayoutSize: NSSize = .zero

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 734, height: 640))

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = true
        scrollView.documentView = documentView

        root.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        scrollView.contentView.postsFrameChangedNotifications = true
        clipFrameObserver = NotificationToken(
            NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.relayoutActivePane()
                }
            }
        )

        view = root
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        relayoutActivePane()
    }

    func show(controller: SettingsPaneController) {
        if activeController === controller {
            relayoutActivePane()
            return
        }

        paneFrameObserver = nil

        if let current = activeController {
            current.viewWillDisappear()
            current.view.removeFromSuperview()
            current.removeFromParent()
            current.viewDidDisappear()
        }

        activeController = controller
        addChild(controller)
        let paneView = controller.view
        paneView.translatesAutoresizingMaskIntoConstraints = true
        paneView.postsFrameChangedNotifications = true

        controller.viewWillAppear()
        documentView.addSubview(paneView)
        relayoutActivePane(force: true)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: -scrollView.contentInsets.top))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        controller.viewDidAppear()

        paneFrameObserver = NotificationToken(
            NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: paneView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncDocumentSizeToActivePane()
                }
            }
        )
    }

    private func currentAvailableSize() -> NSSize {
        let clipSize = scrollView.contentView.frame.size
        let insets = scrollView.contentInsets
        return NSSize(
            width: max(360.0, floor(clipSize.width - insets.left - insets.right)),
            height: max(240.0, floor(clipSize.height - insets.top - insets.bottom))
        )
    }

    private func applyLayout(paneView: NSView, availableSize: NSSize) {
        if let responsive = paneView as? NCSettingsResponsiveView {
            responsive.settingsLayout(forWidth: availableSize.width, minimumHeight: availableSize.height)
            let size = paneView.frame.size
            paneView.frame = NSRect(origin: .zero, size: size)
            documentView.frame = NSRect(
                x: 0,
                y: 0,
                width: max(availableSize.width, size.width),
                height: max(availableSize.height, size.height)
            )
        } else {
            let size = paneView.frame.size
            let xOffset = max(0.0, floor((availableSize.width - size.width) * 0.5))
            paneView.frame = NSRect(x: xOffset, y: 0, width: size.width, height: size.height)
            documentView.frame = NSRect(
                x: 0,
                y: 0,
                width: max(availableSize.width, size.width),
                height: max(availableSize.height, size.height)
            )
        }
    }

    func relayoutActivePane(force: Bool = false) {
        guard !isRelayingOut, let paneView = activeController?.view else { return }
        let firstSize = currentAvailableSize()
        if !force,
           abs(firstSize.width - lastLayoutSize.width) < 0.5,
           abs(firstSize.height - lastLayoutSize.height) < 0.5 {
            return
        }

        isRelayingOut = true
        defer { isRelayingOut = false }

        applyLayout(paneView: paneView, availableSize: firstSize)
        lastLayoutSize = firstSize

        // Settle autohiding legacy vertical scroller immediately so width never jumps when scrolling starts.
        scrollView.tile()
        let settledSize = currentAvailableSize()
        if abs(settledSize.width - firstSize.width) >= 0.5 || abs(settledSize.height - firstSize.height) >= 0.5 {
            applyLayout(paneView: paneView, availableSize: settledSize)
            lastLayoutSize = settledSize
        }
    }

    private func syncDocumentSizeToActivePane() {
        guard !isRelayingOut, let paneView = activeController?.view else { return }
        let availableSize = currentAvailableSize()

        let size = paneView.frame.size
        let targetHeight = max(availableSize.height, size.height)
        let targetWidth = max(availableSize.width, size.width)
        if abs(documentView.frame.height - targetHeight) > 0.5 || abs(documentView.frame.width - targetWidth) > 0.5 {
            documentView.frame = NSRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
            scrollView.tile()
            let settledSize = currentAvailableSize()
            if abs(settledSize.width - lastLayoutSize.width) >= 0.5 {
                relayoutActivePane(force: true)
            }
        }
    }

    func reveal(targetView: NSView?) {
        guard let targetView, targetView.isDescendant(of: documentView) else { return }
        relayoutActivePane()
        let rect = documentView.convert(targetView.bounds, from: targetView)
        let padded = rect.insetBy(dx: 0, dy: -28)
        documentView.scrollToVisible(padded)
        if let row = targetView as? NCSettingsRow {
            row.highlightBriefly()
        }
    }
}

@MainActor
private final class SettingsWindow: NSWindow {
    var onFocusSearch: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "f" {
            onFocusSearch?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    @objc func performFindPanelAction(_ sender: Any?) {
        onFocusSearch?()
    }
}

private extension NSToolbarItem.Identifier {
    static let settingsBackForward = NSToolbarItem.Identifier("NCSettingsBackForward")
    static let settingsTitle = NSToolbarItem.Identifier("NCSettingsTitle")
}

@MainActor
@objc class PreferencesWindowController: NSWindowController, NSToolbarDelegate {
    private let retainedProviders: [NSViewController]
    private let panes: [SettingsPaneController]
    private let panesByIdentifier: [String: SettingsPaneController]

    private let splitViewController = NSSplitViewController()
    private let sidebarVC = SettingsSidebarViewController()
    private let detailVC = SettingsDetailViewController()

    private let toolbar = NSToolbar(identifier: "NCSettingsToolbar")
    private let backForwardControl: NSSegmentedControl
    private let titleLabel = NSTextField(labelWithString: "")

    private let searchIndex = NCSettingsSearchIndex()
    private var searchIndexBuilt = false

    private var history: [String] = []
    private var historyIndex: Int = -1
    private var selectedPane: SettingsPaneController?

    @objc init(controllers: [NSViewController & PreferencesViewControllerProtocol], title: String) {
        self.retainedProviders = controllers

        var expanded: [SettingsPaneController] = []
        for controller in controllers {
            if let provider = controller as? SettingsPagesProvider {
                expanded.append(contentsOf: provider.settingsPages)
            } else {
                expanded.append(controller)
            }
        }
        self.panes = expanded

        var byId: [String: SettingsPaneController] = [:]
        for pane in expanded {
            byId[paneIdentifier(pane)] = pane
        }
        self.panesByIdentifier = byId

        let backImage = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Back")
            ?? NSImage(named: NSImage.goBackTemplateName)!
        let forwardImage = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Forward")
            ?? NSImage(named: NSImage.goForwardTemplateName)!
        self.backForwardControl = NSSegmentedControl(
            images: [backImage, forwardImage],
            trackingMode: .momentary,
            target: nil,
            action: nil
        )
        self.backForwardControl.segmentStyle = .separated

        let window = SettingsWindow(
            contentRect: NSRect(x: 0, y: 0, width: 950, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        window.title = title
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 860, height: 500)
        window.toolbarStyle = .unified

        super.init(window: window)
        self.shouldCascadeWindows = false

        backForwardControl.target = self
        backForwardControl.action = #selector(onBackForwardClicked(_:))
        backForwardControl.setEnabled(false, forSegment: 0)
        backForwardControl.setEnabled(false, forSegment: 1)

        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail

        window.onFocusSearch = { [weak self] in
            self?.sidebarVC.focusSearchField()
        }

        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarVC)
        sidebarItem.minimumThickness = 190
        sidebarItem.maximumThickness = 260
        sidebarItem.canCollapse = false
        sidebarItem.allowsFullHeightLayout = true

        let detailItem = NSSplitViewItem(viewController: detailVC)
        detailItem.minimumThickness = 660

        splitViewController.addSplitViewItem(sidebarItem)
        splitViewController.addSplitViewItem(detailItem)
        window.contentViewController = splitViewController

        // Ensure sidebar view is loaded before configuring rows.
        _ = sidebarVC.view
        _ = detailVC.view

        sidebarVC.configure(groups: buildSidebarGroups(from: expanded))
        sidebarVC.onSelectPane = { [weak self] identifier in
            self?.selectPane(withIdentifier: identifier, recordHistory: true)
        }
        sidebarVC.onSearchTextChanged = { [weak self] query in
            self?.handleSearchQueryChanged(query)
        }
        sidebarVC.onSelectSearchMatch = { [weak self] match in
            self?.navigateToSearchMatch(match)
        }

        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.delegate = self
        window.toolbar = toolbar

        if let first = expanded.first {
            selectPane(withIdentifier: paneIdentifier(first), recordHistory: true)
        }

        window.setFrameAutosaveName("PreferencesWindowModernV2")
        if !window.setFrameUsingName(window.frameAutosaveName) {
            window.setContentSize(NSSize(width: 950, height: 640))
            window.center()
        } else {
            var frame = window.frame
            if frame.width < window.minSize.width || frame.height < window.minSize.height {
                frame.size.width = max(frame.width, window.minSize.width)
                frame.size.height = max(frame.height, window.minSize.height)
                window.setFrame(frame, display: false)
            }
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func buildSidebarGroups(from allPanes: [SettingsPaneController]) -> [(String?, [SettingsPaneController])] {
        let layout: [(String?, [String])] = [
            (
                nil,
                [
                    "PreferencesWindowGeneralTab", "General",
                    "PreferencesWindowThemesTab", "Themes",
                    "PreferencesWindowLanguageTab", "Language",
                ]
            ),
            (
                localizedPrefs("File Panels", comment: "Settings sidebar group title"),
                [
                    "PanelsBehaviour", "PreferencesWindowPanelsBehaviourTab",
                    "PanelsLayouts", "PreferencesWindowPanelsLayoutsTab",
                    "PanelsPresentation", "PreferencesWindowPanelsPresentationTab",
                    "PanelsQuickSearch", "PreferencesWindowPanelsQuickSearchTab",
                    "PanelsTags", "PreferencesWindowPanelsTagsTab",
                    "PreferencesWindowPanelsTab", "Panels",
                ]
            ),
            (
                localizedPrefs("Viewer & Editors", comment: "Settings sidebar group title"),
                [
                    "PreferencesWindowViewerTab", "Viewer",
                    "PreferencesWindowExternalEditorsTab", "ExternalEditors",
                ]
            ),
            (
                localizedPrefs("Tools & Terminal", comment: "Settings sidebar group title"),
                [
                    "PreferencesWindowTerminalTab", "Terminal",
                    "PreferencesWindowCompressionTab", "Compression",
                    "PreferencesWindowToolsTab", "Tools",
                ]
            ),
            (
                localizedPrefs("Keyboard", comment: "Settings sidebar group title"),
                [
                    "PreferencesWindowHotkeysTab", "Hotkeys",
                ]
            ),
        ]

        var used = Set<String>()
        var groups: [(String?, [SettingsPaneController])] = []
        for (header, ids) in layout {
            var matched: [SettingsPaneController] = []
            for id in ids {
                if let pane = panesByIdentifier[id], !used.contains(id) {
                    matched.append(pane)
                    used.insert(id)
                }
            }
            if !matched.isEmpty {
                groups.append((header, matched))
            }
        }

        let extras = allPanes.filter { !used.contains(paneIdentifier($0)) }
        if !extras.isEmpty {
            groups.append((nil, extras))
        }
        return groups
    }

    // MARK: - Public Navigation & Search API

    @objc var selectedPaneIdentifier: String? {
        selectedPane.map(paneIdentifier)
    }

    @objc var allPaneIdentifiers: [String] {
        panes.map(paneIdentifier)
    }

    @objc var canNavigateBack: Bool {
        historyIndex > 0
    }

    @objc var canNavigateForward: Bool {
        historyIndex >= 0 && historyIndex + 1 < history.count
    }

    @objc func selectPane(withIdentifier identifier: String) {
        selectPane(withIdentifier: identifier, recordHistory: true)
    }

    @objc func navigateBack() {
        guard canNavigateBack else { return }
        historyIndex -= 1
        selectPane(withIdentifier: history[historyIndex], recordHistory: false)
    }

    @objc func navigateForward() {
        guard canNavigateForward else { return }
        historyIndex += 1
        selectPane(withIdentifier: history[historyIndex], recordHistory: false)
    }

    @objc func performSearch(query: String) -> [NCSettingsSearchMatch] {
        ensureSearchIndexBuilt()
        return searchIndex.matches(forQuery: query)
    }

    // MARK: - Internal Selection & Search

    private func selectPane(withIdentifier identifier: String, recordHistory: Bool) {
        guard let controller = panesByIdentifier[identifier] else { return }
        if let selectedPane, paneIdentifier(selectedPane) == identifier {
            sidebarVC.highlightPane(identifier: identifier)
            return
        }

        selectedPane = controller
        detailVC.show(controller: controller)
        titleLabel.stringValue = controller.toolbarItemLabel
        titleLabel.sizeToFit()
        window?.title = controller.toolbarItemLabel
        sidebarVC.highlightPane(identifier: identifier)

        if recordHistory {
            if historyIndex + 1 < history.count {
                history.removeSubrange((historyIndex + 1)..<history.count)
            }
            if history.last != identifier {
                history.append(identifier)
                historyIndex = history.count - 1
            }
        }
        updateNavigationButtons()
    }

    private func updateNavigationButtons() {
        backForwardControl.setEnabled(canNavigateBack, forSegment: 0)
        backForwardControl.setEnabled(canNavigateForward, forSegment: 1)
    }

    @objc private func onBackForwardClicked(_ sender: NSSegmentedControl) {
        if sender.selectedSegment == 0 {
            navigateBack()
        } else if sender.selectedSegment == 1 {
            navigateForward()
        }
    }

    private func ensureSearchIndexBuilt() {
        guard !searchIndexBuilt else { return }
        searchIndexBuilt = true
        searchIndex.reset()
        for pane in panes {
            searchIndex.indexPane(withIdentifier: paneIdentifier(pane), title: pane.toolbarItemLabel, rootView: pane.view)
        }
    }

    private func handleSearchQueryChanged(_ rawQuery: String) {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            sidebarVC.showSearchResults([], activeQuery: false)
            if let selectedPane {
                sidebarVC.highlightPane(identifier: paneIdentifier(selectedPane))
            }
            return
        }
        let matches = performSearch(query: trimmed)
        sidebarVC.showSearchResults(matches, activeQuery: true)
    }

    private func navigateToSearchMatch(_ match: NCSettingsSearchMatch) {
        selectPane(withIdentifier: match.paneIdentifier, recordHistory: true)
        detailVC.reveal(targetView: match.targetView)
    }

    // MARK: - NSToolbarDelegate

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            .sidebarTrackingSeparator,
            .settingsBackForward,
            .settingsTitle,
            .flexibleSpace,
        ]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            .sidebarTrackingSeparator,
            .settingsBackForward,
            .settingsTitle,
            .flexibleSpace,
        ]
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case .settingsBackForward:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.view = backForwardControl
            item.label = localizedPrefs("Back/Forward", comment: "Settings navigation toolbar item")
            return item

        case .settingsTitle:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.view = titleLabel
            item.label = localizedPrefs("Title", comment: "Settings title toolbar item")
            return item

        default:
            return nil
        }
    }
}
