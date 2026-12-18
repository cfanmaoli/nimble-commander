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

private enum SidebarRowItem {
    case sectionHeader(String)
    case pane(SettingsPaneController)
    case searchMatch(NCSettingsSearchMatch)
}

private func localizedPrefs(_ key: String, comment: String = "") -> String {
    NSLocalizedString(key, tableName: "Preferences", bundle: .main, value: key, comment: comment)
}

private enum SettingsPalette {
    static var sidebarBackground: NSColor { NCSettingsPalette.sidebarBackground }
    static var detailBackground: NSColor { NCSettingsPalette.detailBackground }
    static var cardBackground: NSColor { NCSettingsPalette.cardBackground }
    static var cardBorder: NSColor { NCSettingsPalette.cardBorder }
    static var divider: NSColor { NCSettingsPalette.divider }
    static var accentBar: NSColor { NCSettingsPalette.accentBar }
    static var rowSelection: NSColor { NCSettingsPalette.rowSelection }
    static var rowSelectionBorder: NSColor { NCSettingsPalette.rowSelectionBorder }
    static var rowHover: NSColor { NCSettingsPalette.rowHover }
    static var searchBackground: NSColor { NCSettingsPalette.searchBackground }
    static var searchBorder: NSColor { NCSettingsPalette.searchBorder }
    static var badgeBackground: NSColor { NCSettingsPalette.badgeBackground }
    static var textPrimary: NSColor { NCSettingsPalette.primaryText }
    static var textSelected: NSColor { NCSettingsPalette.selectedText }
    static var iconSelected: NSColor { NCSettingsPalette.selectedIcon }
    static var textNav: NSColor { NCSettingsPalette.navText }
    static var iconNav: NSColor { NCSettingsPalette.navIcon }
    static var textSecondary: NSColor { NCSettingsPalette.secondaryText }
    static var textMuted: NSColor { NCSettingsPalette.mutedText }
}

private func pageSubtitle(for identifier: String) -> String? {
    switch identifier {
    case "General", "PreferencesWindowGeneralTab":
        return localizedPrefs(
            "Configure system integration, external folder opening, and settings migration.",
            comment: "General settings page description"
        )
    case "Language", "PreferencesWindowLanguageTab":
        return localizedPrefs(
            "Choose the interface language and manage installed language packs.",
            comment: "Language settings page description"
        )
    case "Panels", "PreferencesWindowPanelsTab", "PanelsBehaviour", "PreferencesWindowPanelsBehaviourTab":
        return localizedPrefs(
            "Control startup restoration, file operation confirmations, and notifications.",
            comment: "Panels behaviour settings page description"
        )
    case "PanelsLayouts", "PreferencesWindowPanelsLayoutsTab":
        return localizedPrefs(
            "Customize list columns, brief/gallery views, and per-layout defaults.",
            comment: "Panels layouts settings page description"
        )
    case "PanelsPresentation", "PreferencesWindowPanelsPresentationTab":
        return localizedPrefs(
            "Adjust listing appearance, file size formatting, and preview behavior.",
            comment: "Panels presentation settings page description"
        )
    case "PanelsQuickSearch", "PreferencesWindowPanelsQuickSearchTab":
        return localizedPrefs(
            "Configure interactive keyboard filtering and matching rules.",
            comment: "Panels quick search settings page description"
        )
    case "PanelsTags", "PreferencesWindowPanelsTagsTab":
        return localizedPrefs(
            "Manage Finder tags and panel coloring rules.",
            comment: "Panels tags settings page description"
        )
    case "Viewer", "PreferencesWindowViewerTab":
        return localizedPrefs(
            "Set default fonts, text encodings, and internal viewer history.",
            comment: "Viewer settings page description"
        )
    case "Terminal", "PreferencesWindowTerminalTab":
        return localizedPrefs(
            "Configure the integrated terminal shell and display behavior.",
            comment: "Terminal settings page description"
        )
    case "Compression", "PreferencesWindowCompressionTab":
        return localizedPrefs(
            "Manage archive format presets and compression tool options.",
            comment: "Compression settings page description"
        )
    default:
        return nil
    }
}

private func symbolName(for identifier: String) -> String? {
    switch identifier {
    case "General", "PreferencesWindowGeneralTab":
        return "gearshape"
    case "Themes", "PreferencesWindowThemesTab":
        return "paintbrush"
    case "Language", "PreferencesWindowLanguageTab":
        return "globe"
    case "Panels", "PreferencesWindowPanelsTab", "PanelsBehaviour", "PreferencesWindowPanelsBehaviourTab":
        return "slider.horizontal.3"
    case "PanelsLayouts", "PreferencesWindowPanelsLayoutsTab":
        return "rectangle.3.group"
    case "PanelsPresentation", "PreferencesWindowPanelsPresentationTab":
        return "eye"
    case "PanelsQuickSearch", "PreferencesWindowPanelsQuickSearchTab":
        return "magnifyingglass"
    case "PanelsTags", "PreferencesWindowPanelsTagsTab":
        return "tag"
    case "Viewer", "PreferencesWindowViewerTab":
        return "doc.text.magnifyingglass"
    case "ExternalEditors", "PreferencesWindowExternalEditorsTab":
        return "pencil"
    case "Terminal", "PreferencesWindowTerminalTab":
        return "terminal"
    case "Compression", "PreferencesWindowCompressionTab":
        return "archivebox"
    case "Tools", "PreferencesWindowToolsTab":
        return "wrench.and.screwdriver"
    case "Hotkeys", "PreferencesWindowHotkeysTab":
        return "command"
    default:
        return nil
    }
}

@MainActor
private final class SettingsSurfaceView: NSView {
    private let fillColor: NSColor
    private let isOpaqueSurface: Bool

    init(frame frameRect: NSRect = .zero, fillColor: NSColor, isOpaqueSurface: Bool = false) {
        self.fillColor = fillColor
        self.isOpaqueSurface = isOpaqueSurface
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { isOpaqueSurface }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = fillColor.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

@MainActor
private final class SettingsSplitView: NSSplitView {
    override var dividerColor: NSColor {
        SettingsPalette.divider
    }

    override var dividerThickness: CGFloat {
        1.0
    }
}

@MainActor
private final class SettingsNavStepperView: NSView {
    let backButton = NSButton()
    let forwardButton = NSButton()
    private let divider = SettingsSurfaceView(fillColor: SettingsPalette.divider)

    var onBack: (() -> Void)?
    var onForward: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay

        configureButton(
            backButton,
            symbol: "chevron.left",
            label: localizedPrefs("Back", comment: "Settings navigation back button"),
            tooltip: "\(localizedPrefs("Back", comment: "Settings navigation back button")) (⌘[)",
            action: #selector(handleBack)
        )
        configureButton(
            forwardButton,
            symbol: "chevron.right",
            label: localizedPrefs("Forward", comment: "Settings navigation forward button"),
            tooltip: "\(localizedPrefs("Forward", comment: "Settings navigation forward button")) (⌘])",
            action: #selector(handleForward)
        )
        divider.translatesAutoresizingMaskIntoConstraints = false

        addSubview(backButton)
        addSubview(divider)
        addSubview(forwardButton)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),

            backButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            backButton.topAnchor.constraint(equalTo: topAnchor),
            backButton.bottomAnchor.constraint(equalTo: bottomAnchor),
            backButton.widthAnchor.constraint(equalToConstant: 24),

            divider.leadingAnchor.constraint(equalTo: backButton.trailingAnchor),
            divider.centerYAnchor.constraint(equalTo: centerYAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.heightAnchor.constraint(equalToConstant: 13),

            forwardButton.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            forwardButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            forwardButton.topAnchor.constraint(equalTo: topAnchor),
            forwardButton.bottomAnchor.constraint(equalTo: bottomAnchor),
            forwardButton.widthAnchor.constraint(equalToConstant: 24),
        ])

        updateEnabled(canGoBack: false, canGoForward: false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configureButton(_ button: NSButton, symbol: String, label: String, tooltip: String, action: Selector) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.isBordered = false
        button.bezelStyle = .inline
        button.title = ""
        button.toolTip = tooltip
        button.setAccessibilityLabel(label)
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label) {
            button.image = image.withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
            )
        }
        button.target = self
        button.action = action
    }

    func updateEnabled(canGoBack: Bool, canGoForward: Bool) {
        backButton.isEnabled = canGoBack
        forwardButton.isEnabled = canGoForward
        backButton.contentTintColor = canGoBack ? SettingsPalette.textPrimary : SettingsPalette.textMuted
        forwardButton.contentTintColor = canGoForward ? SettingsPalette.textPrimary : SettingsPalette.textMuted
        backButton.alphaValue = canGoBack ? 0.9 : 0.35
        forwardButton.alphaValue = canGoForward ? 0.9 : 0.35
    }

    @objc private func handleBack() { onBack?() }
    @objc private func handleForward() { onForward?() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = SettingsPalette.searchBackground.cgColor
            layer?.borderColor = SettingsPalette.searchBorder.cgColor
            layer?.borderWidth = 1.0
            layer?.cornerRadius = 6.0
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

@MainActor
private final class SettingsSearchTextField: NSTextField {
    var onFocusChanged: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            onFocusChanged?(true)
        }
        return accepted
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        onFocusChanged?(false)
    }
}

@MainActor
private final class SettingsSearchFieldContainer: NSView {
    let iconView = NSImageView()
    let textField = SettingsSearchTextField()
    let clearButton = NSButton()
    private let shortcutBadgeContainer = SettingsSurfaceView(fillColor: SettingsPalette.badgeBackground)
    private let shortcutBadge = NSTextField(labelWithString: "⌘F")
    var isFocused: Bool = false {
        didSet {
            if isFocused != oldValue {
                updateRightAccessoryVisibility()
                needsDisplay = true
            }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay

        iconView.translatesAutoresizingMaskIntoConstraints = false
        if let sym = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil) {
            iconView.image = sym.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11.5, weight: .medium))
        }
        iconView.contentTintColor = SettingsPalette.textMuted
        iconView.imageScaling = .scaleProportionallyDown

        textField.translatesAutoresizingMaskIntoConstraints = false
        textField.isBezeled = false
        textField.drawsBackground = false
        textField.focusRingType = .none
        textField.font = .systemFont(ofSize: 12)
        textField.textColor = SettingsPalette.textPrimary
        textField.lineBreakMode = .byTruncatingTail
        textField.usesSingleLineMode = true
        textField.cell?.isScrollable = true
        textField.cell?.wraps = false
        textField.onFocusChanged = { [weak self] focused in
            self?.isFocused = focused
        }
        let placeholderText = localizedPrefs(
            "Search settings",
            comment: "Settings sidebar search field placeholder"
        )
        textField.placeholderAttributedString = NSAttributedString(
            string: placeholderText,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: SettingsPalette.textMuted,
            ]
        )

        shortcutBadgeContainer.translatesAutoresizingMaskIntoConstraints = false
        shortcutBadgeContainer.layer?.cornerRadius = 4.0
        shortcutBadgeContainer.layer?.masksToBounds = true

        shortcutBadge.translatesAutoresizingMaskIntoConstraints = false
        shortcutBadge.font = .monospacedSystemFont(ofSize: 10, weight: .medium)
        shortcutBadge.textColor = SettingsPalette.textMuted
        shortcutBadge.alignment = .center
        shortcutBadgeContainer.addSubview(shortcutBadge)

        let clearLabel = localizedPrefs("Clear search", comment: "Settings search clear button accessibility label")
        clearButton.translatesAutoresizingMaskIntoConstraints = false
        clearButton.isBordered = false
        clearButton.bezelStyle = .inline
        clearButton.title = ""
        clearButton.toolTip = clearLabel
        clearButton.setAccessibilityLabel(clearLabel)
        if let xmark = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: clearLabel) {
            clearButton.image = xmark.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .regular))
        }
        clearButton.contentTintColor = SettingsPalette.textMuted
        clearButton.isHidden = true

        addSubview(iconView)
        addSubview(textField)
        addSubview(shortcutBadgeContainer)
        addSubview(clearButton)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 28),

            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),

            textField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 6),
            textField.trailingAnchor.constraint(equalTo: shortcutBadgeContainer.leadingAnchor, constant: -4),
            textField.centerYAnchor.constraint(equalTo: centerYAnchor),

            shortcutBadgeContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            shortcutBadgeContainer.centerYAnchor.constraint(equalTo: centerYAnchor),
            shortcutBadgeContainer.widthAnchor.constraint(equalToConstant: 22),
            shortcutBadgeContainer.heightAnchor.constraint(equalToConstant: 16),

            shortcutBadge.centerXAnchor.constraint(equalTo: shortcutBadgeContainer.centerXAnchor),
            shortcutBadge.centerYAnchor.constraint(equalTo: shortcutBadgeContainer.centerYAnchor),

            clearButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            clearButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            clearButton.widthAnchor.constraint(equalToConstant: 16),
            clearButton.heightAnchor.constraint(equalToConstant: 16),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateRightAccessoryVisibility() {
        let hasText = !textField.stringValue.isEmpty
        clearButton.isHidden = !hasText
        shortcutBadgeContainer.isHidden = hasText || isFocused
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = SettingsPalette.searchBackground.cgColor
            let border = isFocused
                ? SettingsPalette.accentBar.withAlphaComponent(0.70)
                : SettingsPalette.searchBorder
            layer?.borderColor = border.cgColor
            layer?.borderWidth = isFocused ? 1.25 : 1.0
            layer?.cornerRadius = 7.0
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

@MainActor
private protocol SidebarSelectableCell: AnyObject {
    func applySelectedAppearance(_ selected: Bool)
}

@MainActor
private final class SidebarRowView: NSTableRowView {
    var allowsHoverHighlight: Bool = true {
        didSet {
            if !allowsHoverHighlight && isHovered {
                isHovered = false
            }
        }
    }
    var isHovered: Bool = false {
        didSet {
            if oldValue != isHovered {
                needsDisplay = true
            }
        }
    }

    override var isEmphasized: Bool {
        get { false }
        set {}
    }

    override var isSelected: Bool {
        didSet {
            updateCellAppearance()
            needsDisplay = true
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        isHovered = false
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        isHovered = false
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        updateCellAppearance()
    }

    private func updateCellAppearance() {
        for subview in subviews {
            if let cell = subview as? SidebarSelectableCell {
                cell.applySelectedAppearance(isSelected)
            }
        }
    }

    override func drawBackground(in dirtyRect: NSRect) {
        if allowsHoverHighlight && isHovered && !isSelected {
            let pillRect = bounds.insetBy(dx: 10, dy: 1)
            let path = NSBezierPath(roundedRect: pillRect, xRadius: 7, yRadius: 7)
            SettingsPalette.rowHover.setFill()
            path.fill()
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let pillRect = bounds.insetBy(dx: 10, dy: 1)
        let path = NSBezierPath(roundedRect: pillRect, xRadius: 7, yRadius: 7)
        SettingsPalette.rowSelection.setFill()
        path.fill()
        SettingsPalette.rowSelectionBorder.setStroke()
        path.lineWidth = 1.0
        path.stroke()

        // Signature Plan B studio left accent bar tucked cleanly inside the pill.
        let barHeight = max(12.0, pillRect.height - 10.0)
        let barRect = NSRect(
            x: pillRect.minX + 1.5,
            y: pillRect.midY - barHeight * 0.5,
            width: 2.5,
            height: barHeight
        )
        let barPath = NSBezierPath(roundedRect: barRect, xRadius: 1.25, yRadius: 1.25)
        SettingsPalette.accentBar.setFill()
        barPath.fill()
    }
}

@MainActor
private final class SidebarPaneCellView: NSTableCellView, SidebarSelectableCell {
    let iconView = NSImageView()
    let titleField = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown

        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.font = .systemFont(ofSize: 13, weight: .regular)
        titleField.textColor = SettingsPalette.textNav
        titleField.lineBreakMode = .byTruncatingTail
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        addSubview(iconView)
        addSubview(titleField)
        textField = titleField

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),

            titleField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 9),
            titleField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configureIcon(for identifier: String, fallbackImage: NSImage?) {
        if let name = symbolName(for: identifier),
           let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
            iconView.image = symbol.withSymbolConfiguration(config)
        } else {
            fallbackImage?.isTemplate = true
            iconView.image = fallbackImage
        }
    }

    func applySelectedAppearance(_ selected: Bool) {
        iconView.contentTintColor = selected ? SettingsPalette.iconSelected : SettingsPalette.iconNav
        titleField.textColor = selected ? SettingsPalette.textSelected : SettingsPalette.textNav
        titleField.font = .systemFont(ofSize: 13, weight: selected ? .medium : .regular)
    }
}

@MainActor
private final class SidebarSearchCellView: NSTableCellView, SidebarSelectableCell {
    let iconView = NSImageView()
    let titleField = NSTextField(labelWithString: "")
    let subtitleField = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown

        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.font = .systemFont(ofSize: 13, weight: .medium)
        titleField.textColor = SettingsPalette.textPrimary
        titleField.lineBreakMode = .byTruncatingTail
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        subtitleField.translatesAutoresizingMaskIntoConstraints = false
        subtitleField.font = .systemFont(ofSize: 11)
        subtitleField.textColor = SettingsPalette.textSecondary
        subtitleField.lineBreakMode = .byTruncatingTail
        subtitleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        addSubview(iconView)
        addSubview(titleField)
        addSubview(subtitleField)
        textField = titleField

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),

            titleField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 9),
            titleField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            titleField.topAnchor.constraint(equalTo: topAnchor, constant: 5),

            subtitleField.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            subtitleField.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),
            subtitleField.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 1),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configureIcon(for identifier: String, fallbackImage: NSImage?) {
        if let name = symbolName(for: identifier),
           let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
            iconView.image = symbol.withSymbolConfiguration(config)
        } else {
            fallbackImage?.isTemplate = true
            iconView.image = fallbackImage
        }
    }

    func applySelectedAppearance(_ selected: Bool) {
        iconView.contentTintColor = selected ? SettingsPalette.iconSelected : SettingsPalette.iconNav
        titleField.textColor = selected ? SettingsPalette.textSelected : SettingsPalette.textNav
        subtitleField.textColor = selected ? SettingsPalette.textNav : SettingsPalette.textSecondary
    }
}

@MainActor
private final class SidebarSectionCellView: NSTableCellView {
    let titleField = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.font = .systemFont(ofSize: 11, weight: .semibold)
        titleField.textColor = SettingsPalette.textMuted
        titleField.lineBreakMode = .byTruncatingTail
        addSubview(titleField)
        textField = titleField

        NSLayoutConstraint.activate([
            titleField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            titleField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            titleField.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

@MainActor
private final class SettingsDetailDocumentView: NSView {
    var onAppearanceChanged: (() -> Void)?

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChanged?()
    }
}

@MainActor
private final class SidebarTableView: NSTableView {
    private var hoveredRow: Int = -1
    private var hoverTrackingArea: NSTrackingArea?
    private var windowResignToken: NotificationToken?
    private var scrollToken: NotificationToken?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
        updateHoveredRowFromCurrentMouse()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowResignToken = nil
        scrollToken = nil
        clearHoveredRow()

        if let window {
            let token = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.clearHoveredRow()
                }
            }
            windowResignToken = NotificationToken(token)
        }

        if let clipView = enclosingScrollView?.contentView {
            clipView.postsBoundsChangedNotifications = true
            let token = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateHoveredRowFromCurrentMouse()
                }
            }
            scrollToken = NotificationToken(token)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        updateHoveredRow(from: event)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        updateHoveredRow(from: event)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        clearHoveredRow()
    }

    override func reloadData() {
        clearHoveredRow()
        super.reloadData()
        updateHoveredRowFromCurrentMouse()
    }

    private func updateHoveredRow(from event: NSEvent) {
        guard let window, window.isKeyWindow else {
            clearHoveredRow()
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        guard visibleRect.contains(point) else {
            clearHoveredRow()
            return
        }
        setHoveredRow(row(at: point))
    }

    private func updateHoveredRowFromCurrentMouse() {
        guard let window, window.isKeyWindow else {
            clearHoveredRow()
            return
        }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard visibleRect.contains(point) else {
            clearHoveredRow()
            return
        }
        setHoveredRow(row(at: point))
    }

    private func clearHoveredRow() {
        setHoveredRow(-1)
    }

    private func setHoveredRow(_ candidate: Int) {
        var effectiveRow = -1
        if candidate >= 0 && candidate < numberOfRows,
           let rowView = rowView(atRow: candidate, makeIfNecessary: false) as? SidebarRowView,
           rowView.allowsHoverHighlight {
            effectiveRow = candidate
        }
        guard effectiveRow != hoveredRow else { return }

        if hoveredRow >= 0 && hoveredRow < numberOfRows,
           let previous = rowView(atRow: hoveredRow, makeIfNecessary: false) as? SidebarRowView {
            previous.isHovered = false
        }
        hoveredRow = effectiveRow
        if hoveredRow >= 0 && hoveredRow < numberOfRows,
           let current = rowView(atRow: hoveredRow, makeIfNecessary: false) as? SidebarRowView {
            current.isHovered = true
        }
    }
}

@MainActor
private final class SettingsSidebarViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    private let searchContainer = SettingsSearchFieldContainer()
    private let scrollView = NSScrollView()
    private let tableView = SidebarTableView()
    private let emptyLabel = NSTextField(labelWithString: "")

    private var rows: [SidebarRowItem] = []
    private var normalRows: [SidebarRowItem] = []
    private var panesByIdentifier: [String: SettingsPaneController] = [:]
    private var isUpdatingSelection = false
    private var selectionChangedDuringClick = false

    var onSelectPane: ((String) -> Void)?
    var onSearchTextChanged: ((String) -> Void)?
    var onSelectSearchMatch: ((NCSettingsSearchMatch) -> Void)?

    override func loadView() {
        let root = SettingsSurfaceView(
            frame: NSRect(x: 0, y: 0, width: 212, height: 640),
            fillColor: SettingsPalette.sidebarBackground,
            isOpaqueSurface: true
        )

        searchContainer.translatesAutoresizingMaskIntoConstraints = false
        searchContainer.textField.delegate = self
        searchContainer.clearButton.target = self
        searchContainer.clearButton.action = #selector(onClearSearchClicked(_:))

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("SidebarColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.backgroundColor = .clear
        tableView.intercellSpacing = NSSize(width: 0, height: 1)
        tableView.allowsEmptySelection = false
        tableView.allowsMultipleSelection = false
        tableView.floatsGroupRows = false
        tableView.delegate = self
        tableView.dataSource = self
        tableView.target = self
        tableView.action = #selector(onSidebarTableClicked(_:))

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = true
        scrollView.backgroundColor = SettingsPalette.sidebarBackground
        scrollView.borderType = .noBorder
        scrollView.scrollerStyle = .overlay
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.documentView = tableView

        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.stringValue = localizedPrefs("No Matching Settings", comment: "Settings search empty state")
        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.textColor = SettingsPalette.textSecondary
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true

        root.addSubview(searchContainer)
        root.addSubview(scrollView)
        root.addSubview(emptyLabel)

        NSLayoutConstraint.activate([
            searchContainer.topAnchor.constraint(equalTo: root.topAnchor, constant: 38),
            searchContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            searchContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),

            scrollView.topAnchor.constraint(equalTo: searchContainer.bottomAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),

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
        selectionChangedDuringClick = false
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
        guard searchContainer.textField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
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
        view.window?.makeFirstResponder(searchContainer.textField)
        searchContainer.textField.currentEditor()?.selectAll(nil)
    }

    @objc private func onSidebarTableClicked(_ sender: Any?) {
        if selectionChangedDuringClick {
            selectionChangedDuringClick = false
            return
        }
        let row = tableView.clickedRow
        guard row >= 0 && row < rows.count else { return }
        if case let .searchMatch(match) = rows[row] {
            onSelectSearchMatch?(match)
        }
    }

    @objc private func onClearSearchClicked(_ sender: Any?) {
        searchContainer.textField.stringValue = ""
        searchContainer.updateRightAccessoryVisibility()
        onSearchTextChanged?("")
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidBeginEditing(_ obj: Notification) {
        searchContainer.isFocused = true
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        searchContainer.isFocused = false
    }

    func controlTextDidChange(_ obj: Notification) {
        let text = searchContainer.textField.stringValue
        searchContainer.updateRightAccessoryVisibility()
        onSearchTextChanged?(text)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if textView.hasMarkedText() {
            return false
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            if !searchContainer.textField.stringValue.isEmpty {
                onClearSearchClicked(nil)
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

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let rowView = SidebarRowView()
        if case .sectionHeader = rows[row] {
            rowView.allowsHoverHighlight = false
        }
        return rowView
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        false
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
            return 26
        case .pane:
            return 28
        case .searchMatch:
            return 42
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let selected = tableView.selectedRow == row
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
            cell.configureIcon(for: paneIdentifier(pane), fallbackImage: pane.toolbarItemImage)
            cell.applySelectedAppearance(selected)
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
            cell.configureIcon(for: match.paneIdentifier, fallbackImage: fallback)
            cell.applySelectedAppearance(selected)
            return cell
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isUpdatingSelection else { return }
        selectionChangedDuringClick = true
        DispatchQueue.main.async { [weak self] in
            self?.selectionChangedDuringClick = false
        }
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
private final class IntegralWidthLabel: NSTextField {
    override var intrinsicContentSize: NSSize {
        let size = super.intrinsicContentSize
        return NSSize(
            width: size.width == NSView.noIntrinsicMetric ? size.width : ceil(size.width),
            height: size.height == NSView.noIntrinsicMetric ? size.height : ceil(size.height)
        )
    }
}

@MainActor
private final class SettingsDetailViewController: NSViewController {
    private let headerView = NSView()
    private let navStepper = SettingsNavStepperView()
    private let rootBreadcrumbLabel = IntegralWidthLabel(labelWithString: "")
    private let chevronView = NSImageView()
    private let pageTitleLabel = NSTextField(labelWithString: "")
    private let headerDivider = SettingsSurfaceView(fillColor: SettingsPalette.divider)
    private let scrollView = NSScrollView()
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
        scrollView.scrollerStyle = .overlay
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

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Let active responders (e.g. NCShortcutRecorderView recording shortcuts) handle key equivalents first.
        if super.performKeyEquivalent(with: event) {
            return true
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "f":
                onFocusSearch?()
                return true
            case "[":
                onNavigateBack?()
                return true
            case "]":
                onNavigateForward?()
                return true
            default:
                break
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
