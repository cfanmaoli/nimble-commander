// Copyright (C) 2024-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.

import Cocoa

@MainActor
private final class SettingsDetailViewController: NSViewController {
    private let headerView = NSView()
    private let navStepper = SettingsNavStepperView()
    private let rootBreadcrumbLabel = IntegralWidthLabel(labelWithString: "")
    private let chevronView = NSImageView()
    private let pageTitleLabel = NSTextField(labelWithString: "")
    private let headerDivider = SettingsSurfaceView(fillColor: SettingsPalette.divider)
    private let scrollView = NCOverlayScrollView()
    private let documentView = SettingsDetailDocumentView()

    private var activeController: SettingsPaneController?
    private var clipFrameObserver: NotificationToken?
    private var clipBoundsObserver: NotificationToken?
    private var paneFrameObserver: NotificationToken?
    private var isRelayingOut = false
    private var hasExplicitScrollTarget = false
    private var lastLayoutSize: NSSize = .zero

    var onNavigateBack: (() -> Void)? {
        didSet { navStepper.onBack = onNavigateBack }
    }

    var onNavigateForward: (() -> Void)? {
        didSet { navStepper.onForward = onNavigateForward }
    }

    override func loadView() {
        let root = SettingsSurfaceView(
            frame: NSRect(x: 0, y: 0, width: 746, height: 650),
            fillColor: SettingsPalette.detailBackground,
            isOpaqueSurface: true
        )

        headerView.translatesAutoresizingMaskIntoConstraints = false
        navStepper.translatesAutoresizingMaskIntoConstraints = false
        navStepper.onBack = onNavigateBack
        navStepper.onForward = onNavigateForward

        rootBreadcrumbLabel.translatesAutoresizingMaskIntoConstraints = false
        rootBreadcrumbLabel.stringValue = localizedPrefs("Settings", comment: "Settings window breadcrumb root title")
        rootBreadcrumbLabel.font = .systemFont(ofSize: 13, weight: .regular)
        rootBreadcrumbLabel.textColor = SettingsPalette.textMuted
        rootBreadcrumbLabel.setContentHuggingPriority(.required, for: .horizontal)

        chevronView.translatesAutoresizingMaskIntoConstraints = false
        if let chevron = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil) {
            chevronView.image = chevron.withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
            )
        }
        chevronView.contentTintColor = SettingsPalette.textMuted
        chevronView.imageAlignment = .alignCenter
        chevronView.imageScaling = .scaleNone
        chevronView.setContentHuggingPriority(.required, for: .horizontal)

        pageTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        pageTitleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        pageTitleLabel.textColor = SettingsPalette.textPrimary
        pageTitleLabel.lineBreakMode = .byTruncatingTail
        pageTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        headerDivider.translatesAutoresizingMaskIntoConstraints = false
        headerDivider.alphaValue = 0.0

        headerView.addSubview(navStepper)
        headerView.addSubview(rootBreadcrumbLabel)
        headerView.addSubview(chevronView)
        headerView.addSubview(pageTitleLabel)
        headerView.addSubview(headerDivider)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = true
        scrollView.backgroundColor = SettingsPalette.detailBackground
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.documentView = documentView

        documentView.onAppearanceChanged = { [weak self] in
            guard let self, let paneView = self.activeController?.view else { return }
            self.harmonizeHostedControls(in: paneView)
        }

        root.addSubview(headerView)
        root.addSubview(scrollView)

        NSLayoutConstraint.activate([
            headerView.topAnchor.constraint(equalTo: root.topAnchor),
            headerView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            headerView.heightAnchor.constraint(equalToConstant: 46),

            navStepper.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: 24),
            navStepper.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),

            rootBreadcrumbLabel.leadingAnchor.constraint(equalTo: navStepper.trailingAnchor, constant: 12),
            rootBreadcrumbLabel.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),

            chevronView.leadingAnchor.constraint(equalTo: rootBreadcrumbLabel.trailingAnchor, constant: 5),
            chevronView.widthAnchor.constraint(equalToConstant: 8),
            chevronView.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),

            pageTitleLabel.leadingAnchor.constraint(equalTo: chevronView.trailingAnchor, constant: 5),
            pageTitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: headerView.trailingAnchor, constant: -24),
            pageTitleLabel.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),

            headerDivider.leadingAnchor.constraint(equalTo: headerView.leadingAnchor),
            headerDivider.trailingAnchor.constraint(equalTo: headerView.trailingAnchor),
            headerDivider.bottomAnchor.constraint(equalTo: headerView.bottomAnchor),
            headerDivider.heightAnchor.constraint(equalToConstant: 1),

            scrollView.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        scrollView.contentView.postsFrameChangedNotifications = true
        scrollView.contentView.postsBoundsChangedNotifications = true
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
        clipBoundsObserver = NotificationToken(
            NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateHeaderDividerVisibility()
                }
            }
        )

        view = root
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        relayoutActivePane()
    }

    func updateHeaderTitle(_ title: String) {
        pageTitleLabel.stringValue = title
    }

    func updateNavigationState(canGoBack: Bool, canGoForward: Bool) {
        navStepper.updateEnabled(canGoBack: canGoBack, canGoForward: canGoForward)
    }

    private func updateHeaderDividerVisibility() {
        let scrolled = scrollView.contentView.bounds.origin.y > 4.0
        headerDivider.alphaValue = scrolled ? 1.0 : 0.0
    }

    func show(controller: SettingsPaneController) {
        if activeController === controller {
            relayoutActivePane()
            return
        }

        paneFrameObserver = nil

        if let current = activeController {
            current.view.removeFromSuperview()
            current.removeFromParent()
        }

        activeController = controller
        addChild(controller)
        let paneView = controller.view
        paneView.translatesAutoresizingMaskIntoConstraints = true
        paneView.postsFrameChangedNotifications = true

        if let formView = paneView as? NCSettingsFormView {
            formView.setPageTitle(
                controller.toolbarItemLabel,
                subtitle: pageSubtitle(for: paneIdentifier(controller))
            )
        }

        hasExplicitScrollTarget = false
        documentView.addSubview(paneView)
        harmonizeHostedControls(in: paneView)
        relayoutActivePane(force: true)
        scrollView.contentView.setBoundsOrigin(.zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        updateHeaderDividerVisibility()
        view.window?.recalculateKeyViewLoop()

        DispatchQueue.main.async { [weak self, weak paneView] in
            guard let self, !self.hasExplicitScrollTarget, self.activeController?.view === paneView else { return }
            self.scrollView.contentView.setBoundsOrigin(.zero)
            self.scrollView.reflectScrolledClipView(self.scrollView.contentView)
            self.updateHeaderDividerVisibility()
        }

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

    private func harmonizeHostedControls(in root: NSView) {
        let appearance = view.effectiveAppearance
        var stack: [(NSView, Bool)] = [(root, false)]
        while let (current, insideCard) = stack.popLast() {
            let nowInsideCard = insideCard || (current is NCSettingsCard)
            if let sv = current as? NSScrollView, let tv = sv.documentView as? NSTableView {
                if sv is NCSettingsTableScrollView {
                    if tv.columnAutoresizingStyle == .lastColumnOnlyAutoresizingStyle {
                        tv.tableColumns.last?.maxWidth = 10000
                        tv.sizeLastColumnToFit()
                    }
                } else {
                    sv.borderType = .noBorder
                    sv.drawsBackground = true
                    sv.backgroundColor = SettingsPalette.cardBackground
                    sv.scrollerStyle = .overlay
                    sv.wantsLayer = true
                    sv.layer?.cornerRadius = nowInsideCard ? 7 : 10
                    sv.layer?.borderWidth = nowInsideCard ? 0 : 1
                    sv.layer?.masksToBounds = true
                    appearance.performAsCurrentDrawingAppearance {
                        sv.layer?.borderColor = SettingsPalette.cardBorder.cgColor
                    }
                    let isFlatTable = !(tv is NSOutlineView)
                    if isFlatTable {
                        tv.style = .plain
                    }
                    tv.usesAlternatingRowBackgroundColors = isFlatTable && tv.tableColumns.count > 1
                    tv.backgroundColor = isFlatTable ? SettingsPalette.cardBackground : .clear
                    tv.gridColor = SettingsPalette.divider
                    if tv.columnAutoresizingStyle == .lastColumnOnlyAutoresizingStyle {
                        tv.tableColumns.last?.maxWidth = 10000
                        tv.sizeLastColumnToFit()
                    }
                }
            }
            for subview in current.subviews {
                stack.append((subview, nowInsideCard))
            }
        }
    }

    private func resizeAutoFitTables(in root: NSView) {
        var stack: [NSView] = [root]
        while let current = stack.popLast() {
            if let tv = current as? NSTableView,
               tv.columnAutoresizingStyle == .lastColumnOnlyAutoresizingStyle {
                tv.sizeLastColumnToFit()
            }
            stack.append(contentsOf: current.subviews)
        }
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
            resizeAutoFitTables(in: paneView)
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
        scrollView.reflectScrolledClipView(scrollView.contentView)
        scrollView.tile()
        let settledSize = currentAvailableSize()
        if abs(settledSize.width - firstSize.width) >= 0.5 || abs(settledSize.height - firstSize.height) >= 0.5 {
            applyLayout(paneView: paneView, availableSize: settledSize)
            lastLayoutSize = settledSize
            scrollView.reflectScrolledClipView(scrollView.contentView)
            scrollView.tile()
        }
    }

    private func syncDocumentSizeToActivePane() {
        guard !isRelayingOut, let paneView = activeController?.view else { return }
        let availableSize = currentAvailableSize()

        let size = paneView.frame.size
        let targetHeight = max(availableSize.height, size.height)
        let targetWidth = max(availableSize.width, size.width)
        if abs(documentView.frame.height - targetHeight) > 0.5 || abs(documentView.frame.width - targetWidth) > 0.5 {
            isRelayingOut = true
            documentView.frame = NSRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
            scrollView.reflectScrolledClipView(scrollView.contentView)
            scrollView.tile()
            isRelayingOut = false

            let settledSize = currentAvailableSize()
            if abs(settledSize.width - lastLayoutSize.width) >= 0.5 ||
                abs(settledSize.height - lastLayoutSize.height) >= 0.5 {
                relayoutActivePane(force: true)
            }
        }
    }

    func reveal(targetView: NSView?) {
        guard let targetView, targetView.isDescendant(of: documentView) else { return }
        hasExplicitScrollTarget = true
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
    var onNavigateBack: (() -> Void)?
    var onNavigateForward: (() -> Void)?
    var onResolveShortcutAction: ((NSEvent) -> Int?)?

    private static let relevantModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    private static func findMenuItem(in menu: NSMenu, tag: Int) -> NSMenuItem? {
        for item in menu.items {
            if item.tag == tag {
                return item
            }
            if let submenu = item.submenu, let found = findMenuItem(in: submenu, tag: tag) {
                return found
            }
        }
        return nil
    }

    private func dispatchAction(_ action: Int) -> Bool {
        switch action {
        case 1:
            onFocusSearch?()
            return true
        case 2:
            onNavigateBack?()
            return true
        case 3:
            onNavigateForward?()
            return true
        default:
            return false
        }
    }

    private static func menuItemMatches(event: NSEvent, item: NSMenuItem) -> Bool {
        guard !item.keyEquivalent.isEmpty else { return false }
        let eventFlags = event.modifierFlags.intersection(relevantModifiers)
        let itemFlags = item.keyEquivalentModifierMask.intersection(relevantModifiers)
        guard eventFlags == itemFlags else { return false }
        let target = item.keyEquivalent.lowercased()
        if event.charactersIgnoringModifiers?.lowercased() == target {
            return true
        }
        if eventFlags.contains(.shift),
           event.characters(byApplyingModifiers: [])?.lowercased() == target
        {
            return true
        }
        return false
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Let active responders (e.g. NCShortcutRecorderView recording shortcuts) handle key equivalents first.
        if super.performKeyEquivalent(with: event) {
            return true
        }
        if let resolver = onResolveShortcutAction {
            if let action = resolver(event) {
                return dispatchAction(action)
            }
            return false
        }
        let bindings: [(tag: Int, action: Int, fallbackKey: String)] = [
            (11050, 1, "f"), // menu.file.find
            (14000, 2, "["), // menu.go.back
            (14010, 3, "]"), // menu.go.forward
        ]
        if let mainMenu = NSApp.mainMenu {
            var foundAnyMenuItem = false
            for binding in bindings {
                if let item = Self.findMenuItem(in: mainMenu, tag: binding.tag) {
                    foundAnyMenuItem = true
                    if Self.menuItemMatches(event: event, item: item) {
                        return dispatchAction(binding.action)
                    }
                }
            }
            if foundAnyMenuItem {
                return false
            }
        }
        let flags = event.modifierFlags.intersection(Self.relevantModifiers)
        if flags == .command, let key = event.charactersIgnoringModifiers?.lowercased() {
            for binding in bindings where key == binding.fallbackKey {
                return dispatchAction(binding.action)
            }
        }
        return false
    }

    @objc func performFindPanelAction(_ sender: Any?) {
        onFocusSearch?()
    }

    @objc func onMainMenuPerformFindAction(_ sender: Any?) {
        onFocusSearch?()
    }
}

@MainActor
@objc class PreferencesWindowController: NSWindowController {
    private let retainedProviders: [NSViewController]
    private let panes: [SettingsPaneController]
    private let panesByIdentifier: [String: SettingsPaneController]

    private let splitViewController = NSSplitViewController()
    private let sidebarVC = SettingsSidebarViewController()
    private let detailVC = SettingsDetailViewController()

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

        let window = SettingsWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 650),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        window.title = title
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = SettingsPalette.detailBackground
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.autorecalculatesKeyViewLoop = true
        window.minSize = NSSize(width: 862, height: 520)

        super.init(window: window)
        self.shouldCascadeWindows = false

        window.onFocusSearch = { [weak self] in
            self?.sidebarVC.focusSearchField()
        }
        window.onNavigateBack = { [weak self] in
            self?.navigateBack()
        }
        window.onNavigateForward = { [weak self] in
            self?.navigateForward()
        }
        let shortcutSelector = NSSelectorFromString("settingsNavigationActionForKeyEquivalent:")
        if let resolverController = controllers.first(where: { $0.responds(to: shortcutSelector) }) {
            window.onResolveShortcutAction = { [weak resolverController] event in
                guard let resolverController,
                      let number = resolverController.perform(shortcutSelector, with: event)?
                          .takeUnretainedValue() as? NSNumber
                else {
                    return nil
                }
                return number.intValue
            }
        }
        detailVC.onNavigateBack = { [weak self] in
            self?.navigateBack()
        }
        detailVC.onNavigateForward = { [weak self] in
            self?.navigateForward()
        }

        let customSplit = SettingsSplitView()
        customSplit.isVertical = true
        customSplit.dividerStyle = .thin
        splitViewController.splitView = customSplit

        let sidebarItem = NSSplitViewItem(viewController: sidebarVC)
        sidebarItem.minimumThickness = 200
        sidebarItem.maximumThickness = 248
        sidebarItem.holdingPriority = .defaultHigh
        sidebarItem.canCollapse = false

        let detailItem = NSSplitViewItem(viewController: detailVC)
        detailItem.minimumThickness = 660

        splitViewController.addSplitViewItem(sidebarItem)
        splitViewController.addSplitViewItem(detailItem)
        window.contentViewController = splitViewController

        // Ensure sidebar and detail views are loaded before configuring rows.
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
        detailVC.updateHeaderTitle(controller.toolbarItemLabel)
        detailVC.show(controller: controller)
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
        detailVC.updateNavigationState(canGoBack: canNavigateBack, canGoForward: canNavigateForward)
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
}
