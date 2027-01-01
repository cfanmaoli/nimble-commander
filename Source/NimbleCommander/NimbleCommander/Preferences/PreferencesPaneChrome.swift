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

typealias SettingsPaneController = NSViewController & PreferencesViewControllerProtocol

func paneIdentifier(_ pane: SettingsPaneController) -> String {
    (pane as PreferencesViewControllerProtocol).identifier
}

enum SidebarRowItem {
    case sectionHeader(String)
    case pane(SettingsPaneController)
    case searchMatch(NCSettingsSearchMatch)
}

func localizedPrefs(_ key: String, comment: String = "") -> String {
    NSLocalizedString(key, tableName: "Preferences", bundle: .main, value: key, comment: comment)
}

enum SettingsPalette {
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

func pageSubtitle(for identifier: String) -> String? {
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
            "Adjust listing appearance, file size formatting, and folder change menu.",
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
            "Configure preview display, default file modes, encodings, and viewer history.",
            comment: "Viewer settings page description"
        )
    case "Terminal", "PreferencesWindowTerminalTab":
        return localizedPrefs(
            "Configure the integrated terminal and external terminal application.",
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

func symbolName(for identifier: String) -> String? {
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
final class SettingsSurfaceView: NSView {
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
final class SettingsSplitView: NSSplitView {
    override var dividerColor: NSColor {
        SettingsPalette.divider
    }

    override var dividerThickness: CGFloat {
        1.0
    }
}

@MainActor
final class SettingsNavStepperView: NSView {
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
final class SettingsSearchTextField: NSTextField {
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
final class SettingsSearchFieldContainer: NSView {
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


final class NotificationToken {
    private let token: NSObjectProtocol

    init(_ token: NSObjectProtocol) {
        self.token = token
    }

    deinit {
        NotificationCenter.default.removeObserver(token)
    }
}

@MainActor
final class IntegralWidthLabel: NSTextField {
    override var intrinsicContentSize: NSSize {
        let size = super.intrinsicContentSize
        return NSSize(
            width: size.width == NSView.noIntrinsicMetric ? size.width : ceil(size.width),
            height: size.height == NSView.noIntrinsicMetric ? size.height : ceil(size.height)
        )
    }
}

