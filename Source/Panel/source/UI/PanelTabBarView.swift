// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
import Cocoa
import QuartzCore

private let kMinTabWidth: CGFloat = 120.0
private let kTabHeight: CGFloat = 23.0
private let kTabEdgeFadeWidth: CGFloat = 18.0
private let kTabWheelLineStepPt: CGFloat = 28.0
private let kTabAutoScrollEdgeWidth: CGFloat = 24.0
private let kTabAutoScrollStepPt: CGFloat = 8.0
private let kTabScrollIntoViewPadding: CGFloat = 18.0
private let kTrailingAddChromeWidth: CGFloat = 24.0
private let kOverflowButtonWidth: CGFloat = 23.0

let NCPanelTabBarDraggingUTI = NSPasteboard.PasteboardType("com.magnumbytes.nimblecommander.NCPanelTabBarDraggingUTI")

@objc
public protocol NCPanelTabBarViewDelegate: NSTabViewDelegate {
    @objc optional func tabView(_ tabView: NSTabView, didCloseTabViewItem tabViewItem: NSTabViewItem)
    @objc optional func tabView(_ tabView: NSTabView, didDropTabViewItem tabViewItem: NSTabViewItem, inTabBarView tabBarView: NCPanelTabBarView)
    @objc optional func tabView(_ tabView: NSTabView, menuForTabViewItem tabViewItem: NSTabViewItem) -> NSMenu?
    @objc optional func tabView(_ tabView: NSTabView, overflowMenuForTabBarView tabBarView: NCPanelTabBarView) -> NSMenu?
    @objc optional func addNewTabToTabView(_ view: NSTabView)
    @objc optional func showAddTabMenuForTabView(_ view: NSTabView)
}

@objc
public protocol NCPanelTabBarThemeProvider: AnyObject {
    @objc var font: NSFont { get }
    @objc var textColor: NSColor { get }
    @objc var selectedKeyWndActiveBackgroundColor: NSColor { get }
    @objc var selectedKeyWndInactiveBackgroundColor: NSColor { get }
    @objc var selectedNotKeyWndBackgroundColor: NSColor { get }
    @objc var regularKeyWndBackgroundColor: NSColor { get }
    @objc var regularKeyWndHoverBackgroundColor: NSColor { get }
    @objc var regularNotKeyWndBackgroundColor: NSColor { get }
    @objc var separatorColor: NSColor { get }
    @objc var pictogramColor: NSColor { get }
    @objc func observeChangesWith(_ callback: @escaping () -> Void)
}

private class TabBarItemView: NSView {
    public var backgroundColor: NSColor = NSColor.windowBackgroundColor {
        didSet {
            if backgroundColor.isEqual(to: oldValue) { return }
            needsDisplay = true
        }
    }
    
    public var separatorColor: NSColor = NSColor.separatorColor  {
        didSet {
            if separatorColor.isEqual(to: oldValue) { return }
            needsDisplay = true
        }
    }
    
    override func draw(_ dirtyRect: NSRect) {
        backgroundColor.set()
        
        var backgroundRect = self.bounds
        if self.frame.origin.x > 0 {
            backgroundRect.origin.x += 1
            backgroundRect.size.width -= 1
        }
        if backgroundColor.alphaComponent == 1.0 {
            backgroundRect.fill()
        }
        else {
            backgroundRect.fill(using: .sourceOver)
        }
        
        if self.frame.origin.x > 0 {
            separatorColor.set()
            let separatorRect = NSRect(x: 0, y: 0, width: 1, height: self.bounds.height)
            if separatorColor.alphaComponent == 1.0 {
                separatorRect.fill()
            }
            else {
                separatorRect.fill(using: .sourceOver)
            }
        }
    }
    
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override var acceptsFirstResponder: Bool {
        return false
    }
}

@MainActor
private class TabBarItem: NSCollectionViewItem {
    public var selectedKeyWndActiveBackgroundColor: NSColor = NSColor.darkGray {
        didSet {
            if selectedKeyWndActiveBackgroundColor.isEqual(to: oldValue) { return }
            updateColors()
        }
    }
    
    public var selectedKeyWndInactiveBackgroundColor: NSColor = NSColor.blue {
        didSet {
            if selectedKeyWndInactiveBackgroundColor.isEqual(to: oldValue) { return }
            updateColors()
        }
    }
    
    public var selectedNotKeyWndBackgroundColor: NSColor = NSColor.cyan {
        didSet {
            if selectedNotKeyWndBackgroundColor.isEqual(to: oldValue) { return }
            updateColors()
        }
    }
    
    public var regularKeyWndHoverBackgroundColor: NSColor = NSColor.gray {
        didSet {
            if regularKeyWndHoverBackgroundColor.isEqual(to: oldValue) { return }
            updateColors()
        }
    }
    
    public var regularKeyWndBackgroundColor: NSColor = NSColor.windowBackgroundColor {
        didSet {
            if regularKeyWndBackgroundColor.isEqual(to: oldValue) { return }
            updateColors()
        }
    }
    
    public var regularNotKeyWndBackgroundColor: NSColor = NSColor.windowBackgroundColor {
        didSet {
            if regularNotKeyWndBackgroundColor.isEqual(to: oldValue) { return }
            updateColors()
        }
    }
    
    public var separatorColor: NSColor = NSColor.separatorColor {
        didSet {
            if separatorColor.isEqual(to: oldValue) { return }
            updateColors()
        }
    }
    
    public var pictogramColor: NSColor = NSColor.separatorColor {
        didSet {
            if pictogramColor.isEqual(to: oldValue) { return }
            updateColors()
        }
    }
    
    public var titleFont: NSFont = NSFont.systemFont(ofSize: 12) {
        didSet {
            if titleFont.isEqual(to: oldValue) { return }
            titleField.font = titleFont
        }
    }
    
    public var titleColor: NSColor = NSColor.labelColor {
        didSet {
            if titleColor.isEqual(to: oldValue) { return }
            updateColors()
        }
    }
    
    public var isActive: Bool = false {
        didSet {
            if isActive == oldValue { return }
            updateColors()
        }
    }
    
    private var isHovered: Bool = false
    
    private let titleField: NSTextField = {
        let tf = NSTextField(labelWithString: "")
        tf.font = NSFont.systemFont(ofSize: 12)
        tf.lineBreakMode = .byTruncatingMiddle
        tf.alignment = .center
        tf.translatesAutoresizingMaskIntoConstraints = false
        return tf
    }()
    
    @objc public weak var tabBarView: NCPanelTabBarView?
    
    private var labelObservation: NSKeyValueObservation?
    private var toolTipObservation: NSKeyValueObservation?
        
    @objc public weak var tabViewItem: NSTabViewItem? {
        didSet {
            // Stop observing old
            labelObservation?.invalidate()
            labelObservation = nil
            toolTipObservation?.invalidate()
            toolTipObservation = nil
            
            // Update current title and tooltip immediately
            if let title = tabViewItem?.label {
                titleField.stringValue = title
            }
            updateToolTip()
            
            // Observe label and tooltip changes on the new item
            if let item = tabViewItem {
                labelObservation = item.observe(\NSTabViewItem.label, options: [.initial, .new]) {
                    [weak self] _, change in
                    guard let self = self else { return }
                    if let newTitle = change.newValue {
                        Task { @MainActor in
                            self.titleField.stringValue = newTitle
                            self.updateToolTip()
                        }
                    }
                }
                toolTipObservation = item.observe(\NSTabViewItem.toolTip, options: [.initial, .new]) {
                    [weak self] _, _ in
                    guard let self = self else { return }
                    Task { @MainActor in
                        self.updateToolTip()
                    }
                }
            }
        }
    }

    private func updateToolTip() {
        if let tip = tabViewItem?.toolTip, !tip.isEmpty {
            view.toolTip = tip
        }
        else {
            view.toolTip = tabViewItem?.label
        }
    }
    
    fileprivate let closeButton: CloseTabButton = {
        let button = CloseTabButton()
        button.action = #selector(closeTapped)
        button.isHidden = true
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }()
    
    public override func loadView() {
        self.view = TabBarItemView()
    }
    
    public override func viewDidLoad() {
        super.viewDidLoad()
        view.wantsLayer = true
        view.translatesAutoresizingMaskIntoConstraints = false
        closeButton.target = self
        installCloseButton()
        view.addSubview(titleField)
        NSLayoutConstraint.activate([
            titleField.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 22),
            titleField.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -22),
            titleField.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }
    
    public override var isSelected: Bool {
        didSet {
            if isSelected == oldValue { return }
            updateColors()
        }
    }
    
    func setHovered(_ hovered: Bool, showCloseButton: Bool) {
        let shouldShowClose = hovered && showCloseButton
        if isHovered != hovered {
            isHovered = hovered
            updateColors()
        }
        if closeButton.isHidden == shouldShowClose {
            closeButton.isHidden = !shouldShowClose
        }
        if !shouldShowClose {
            closeButton.resetHoverState()
        }
    }

    func updateCloseButtonHover(atWindowPoint windowPoint: NSPoint?) {
        guard !closeButton.isHidden, let windowPoint else {
            closeButton.resetHoverState()
            return
        }
        let local = closeButton.convert(windowPoint, from: nil)
        closeButton.setHoverHighlighted(closeButton.bounds.contains(local))
    }
    
    public override func viewWillAppear() {
        super.viewWillAppear()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowBecameKey(_:)),
            name: NSWindow.didBecomeKeyNotification,
            object: view.window
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowResignedKey(_:)),
            name: NSWindow.didResignKeyNotification,
            object: view.window
        )
        updateColors()
    }
    
    public override func viewWillDisappear() {
        super.viewWillDisappear()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: view.window)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: view.window)
    }
    
    @objc private func windowBecameKey(_ note: Notification) {
        updateColors()
    }
    @objc private func windowResignedKey(_ note: Notification) {
        updateColors()
    }
    
    private func updateColors() {
        guard let view = self.view as? TabBarItemView else { return }
        view.backgroundColor = determineBackgroundColor()
        view.separatorColor = separatorColor
        
        titleField.textColor = titleColor
        closeButton.contentTintColor = pictogramColor
    }
    
    func determineBackgroundColor() -> NSColor {
        let windowActive = view.window?.isKeyWindow ?? false
        if isSelected {
            if windowActive {
                if isActive {
                    return selectedKeyWndActiveBackgroundColor
                }
                else {
                    return selectedKeyWndInactiveBackgroundColor
                }
            }
            else {
                return selectedNotKeyWndBackgroundColor
            }
        }
        else {
            if windowActive {
                if isHovered {
                    return regularKeyWndHoverBackgroundColor
                }
                else {
                    return regularKeyWndBackgroundColor
                }
            }
            else {
                return regularNotKeyWndBackgroundColor
                
            }
        }
    }
    
    @objc public func configure(with title: String) {
        titleField.stringValue = title
    }
    
    private func installCloseButton() {
        view.addSubview(closeButton)
        NSLayoutConstraint.activate([
            closeButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
            closeButton.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 16),
            closeButton.heightAnchor.constraint(equalToConstant: 16),
        ])
    }

    @objc private func closeTapped() {
        guard let tabViewItem = tabViewItem, let tabBarView = tabBarView else { return }
        // Detach and reattach closeButton so AppKit's NSView._setWindow(nil) clears
        // NSWindow's cached multi-click target (_lastLeftHit). Without this, rapid
        // consecutive clicks (clickCount >= 2) at the same pixel after this cell is
        // recycled or shifted by NSCollectionView are still routed to this button
        // instead of hit-testing the next tab's close button under the cursor.
        closeButton.removeFromSuperview()
        installCloseButton()
        tabBarView.tabBarItemCloseButtonClicked(tabViewItem)
    }
    
    public override func prepareForReuse() {
        super.prepareForReuse()
        labelObservation?.invalidate()
        labelObservation = nil
        toolTipObservation?.invalidate()
        toolTipObservation = nil
        tabViewItem = nil
        titleField.stringValue = ""
        view.toolTip = nil
        setHovered(false, showCloseButton: false)
        isActive = false
        updateColors()
    }
    
    private static let dragShadowPadding: CGFloat = 8

    public override var draggingImageComponents: [NSDraggingImageComponent] {
        let img = buildDraggingImage()
        let comp = NSDraggingImageComponent(key: .icon)
        comp.contents = img
        comp.frame = NSRect(origin: NSPoint(x: -Self.dragShadowPadding, y: -Self.dragShadowPadding), size: img.size)
        return [comp]
    }
    
    func buildDraggingImage() -> NSImage {
        let shadowPadding = Self.dragShadowPadding
        let rawSize = NSSize(width: 160, height: 23)
        let size = NSSize(width: rawSize.width + shadowPadding * 2,
                          height: rawSize.height + shadowPadding * 2)
        let contentRect = NSRect(x: shadowPadding, y: shadowPadding, width: rawSize.width, height: rawSize.height)
        let cornerRadius: CGFloat = 6
        let title = titleField.stringValue
        let font = titleFont
        let fgColor = titleColor
        let bgColor = regularKeyWndBackgroundColor.withAlphaComponent(0.7)
        let strokeColor = separatorColor.withAlphaComponent(0.2)
        let appearance = view.effectiveAppearance

        let image = NSImage(size: size, flipped: false) { _ in
            appearance.performAsCurrentDrawingAppearance {
                let shadow = NSShadow()
                shadow.shadowBlurRadius = 6
                shadow.shadowOffset = NSSize(width: 0, height: -2)
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)

                // Background (with shadow)
                NSGraphicsContext.saveGraphicsState()
                shadow.set()
                let bgPath = NSBezierPath(roundedRect: contentRect, xRadius: cornerRadius, yRadius: cornerRadius)
                bgColor.setFill()
                bgPath.fill()
                NSGraphicsContext.restoreGraphicsState()

                // Border (no shadow)
                let borderRect = contentRect.insetBy(dx: 0.5, dy: 0.5)
                let borderPath = NSBezierPath(roundedRect: borderRect,
                                              xRadius: cornerRadius - 0.5,
                                              yRadius: cornerRadius - 0.5)
                strokeColor.setStroke()
                borderPath.lineWidth = 1
                borderPath.stroke()

                // Label
                let margin: CGFloat = 8
                let style = NSMutableParagraphStyle()
                style.lineBreakMode = .byTruncatingMiddle
                style.alignment = .center
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: fgColor,
                    .paragraphStyle: style
                ]
                let attrString = NSAttributedString(string: title, attributes: attrs)
                let textHeight = attrString.size().height
                let textRect = NSRect(
                    x: contentRect.minX + margin,
                    y: contentRect.minY + (contentRect.height - textHeight) / 2,
                    width: contentRect.width - margin * 2,
                    height: textHeight
                )
                attrString.draw(in: textRect)
            }
            return true
        }
        return image
    }
}

private class CollectionView: NSCollectionView {
    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        if let tabBarView = delegate as? NCPanelTabBarView {
            tabBarView.collectionView(self, draggingExited: sender)
        }
        super.draggingExited(sender)
    }
    
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override var acceptsFirstResponder: Bool {
        return false
    }
}

private class HiddenScroller: NSScroller {
    // let NSScroller tell NSScrollView that its own width is 0, so that it will not really occupy the drawing area.
    override class func scrollerWidth(for controlSize: ControlSize, scrollerStyle: Style) -> CGFloat {
        0
    }
}

private class ColorSeparatorLine : NSView {
    var borderColor : NSColor = NSColor.separatorColor {
        didSet { needsDisplay = true }
    }
    
    override func draw(_ dirtyRect: NSRect) {
        let b = self.bounds
        let rc = b.size.width > b.size.height ? NSMakeRect(0, 0, b.size.width, 1) : NSMakeRect(0, 0, 1, b.size.height)
        borderColor.set()
        if borderColor.alphaComponent == 1.0 {
            rc.fill()
        }
        else {
            rc.fill(using: .sourceOver)
        }
    }
}


@MainActor
private class CloseTabButton: NSButton {
    
    private static let defaultImage : NSImage! = NSImage(systemSymbolName: "xmark", accessibilityDescription: "")?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 8, weight: .regular))
    
    private static let hoverImage : NSImage = makeHoverImage()
    
    private static func makeHoverImage() -> NSImage {
        let conf = NSImage.SymbolConfiguration.preferringHierarchical().applying(NSImage.SymbolConfiguration(pointSize: 14, weight: .regular))
        return NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "")!.withSymbolConfiguration(conf)!
    }
    
    private var isHoverHighlighted: Bool = false
    
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.isBordered = false
        self.image = CloseTabButton.defaultImage
        self.imagePosition = .imageOnly
        self.imageScaling = .scaleNone
        self.setButtonType(.momentaryChange)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    func setHoverHighlighted(_ highlighted: Bool) {
        guard isHoverHighlighted != highlighted else { return }
        isHoverHighlighted = highlighted
        self.image = highlighted ? CloseTabButton.hoverImage : CloseTabButton.defaultImage
    }

    func resetHoverState() {
        setHoverHighlighted(false)
    }
    
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override var alignmentRectInsets: NSEdgeInsets {
        return NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
    }

    override var acceptsFirstResponder: Bool {
        return false
    }
}

@MainActor
private class TabBarScrollView: NSScrollView {
    private var fadeMaskLayer: CAGradientLayer?
    private var dragScrollTimer: Timer?
    private var dragScrollVelocity: CGFloat = 0
    private var hoverTrackingArea: NSTrackingArea?
    private(set) var isPointerInside: Bool = false
    private var isReconcilingScrollLayout: Bool = false
    var onHoverLocationChanged: ((NSPoint?) -> Void)?
    var onScrollBoundsChanged: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        drawsBackground = false
        scrollerStyle = .overlay
        horizontalScroller = HiddenScroller()
        hasHorizontalScroller = true
        hasVerticalScroller = false
        horizontalScrollElasticity = .automatic
        verticalScrollElasticity = .none
        borderType = .noBorder
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(contentViewBoundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification,
            object: contentView
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            stopAutoScroll()
            isPointerInside = false
            onHoverLocationChanged?(nil)
        }
    }

    func syncPointerInside(_ inside: Bool) {
        isPointerInside = inside
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = hoverTrackingArea {
            if ta.rect == bounds {
                return
            }
            removeTrackingArea(ta)
        }
        let options: NSTrackingArea.Options = [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect]
        let ta = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
        hoverTrackingArea = ta
        addTrackingArea(ta)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isPointerInside = true
        onHoverLocationChanged?(event.locationInWindow)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        isPointerInside = true
        onHoverLocationChanged?(event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isPointerInside = false
        onHoverLocationChanged?(nil)
    }

    var canScrollLeft: Bool {
        return contentView.bounds.origin.x > 0.5
    }

    var canScrollRight: Bool {
        let docWidth = documentView?.bounds.width ?? 0
        let visWidth = contentView.bounds.width
        let maxX = max(0, docWidth - visWidth)
        return contentView.bounds.origin.x < maxX - 0.5
    }

    private func reconcileDocumentLayoutForVisibleRect() {
        guard !isReconcilingScrollLayout, let doc = documentView else { return }
        isReconcilingScrollLayout = true
        defer { isReconcilingScrollLayout = false }
        let vis = doc.visibleRect
        if !vis.isEmpty {
            doc.prepareContent(in: vis)
        }
        doc.layoutSubtreeIfNeeded()
    }

    override func reflectScrolledClipView(_ cView: NSClipView) {
        super.reflectScrolledClipView(cView)
        if cView === contentView {
            reconcileDocumentLayoutForVisibleRect()
        }
    }

    @objc private func contentViewBoundsDidChange(_ note: Notification) {
        updateEdgeFadeMask()
        reconcileDocumentLayoutForVisibleRect()
        onScrollBoundsChanged?()
    }

    override func layout() {
        super.layout()
        updateEdgeFadeMask()
    }

    func clampHorizontalScrollOffset() {
        scrollToHorizontalOffset(contentView.bounds.origin.x)
    }

    func scrollToHorizontalOffset(_ offset: CGFloat) {
        let docWidth = documentView?.bounds.width ?? 0
        let visWidth = contentView.bounds.width
        let maxX = max(0, docWidth - visWidth)
        let clamped = max(0, min(offset, maxX))
        if abs(contentView.bounds.origin.x - clamped) > 0.1 {
            contentView.scroll(to: NSPoint(x: clamped, y: 0))
            reflectScrolledClipView(contentView)
            reconcileDocumentLayoutForVisibleRect()
        }
        updateEdgeFadeMask()
    }

    func scrollRectToVisibleHorizontally(_ rect: NSRect, padding: CGFloat) {
        let visX = contentView.bounds.origin.x
        let visWidth = contentView.bounds.width
        guard visWidth > 0 else { return }
        let effectivePadding = min(padding, max(0, (visWidth - rect.width) * 0.5))
        let visMax = visX + visWidth
        if rect.minX < visX + effectivePadding {
            scrollToHorizontalOffset(rect.minX - effectivePadding)
        }
        else if rect.maxX > visMax - effectivePadding {
            scrollToHorizontalOffset(rect.maxX + effectivePadding - visWidth)
        }
        else {
            scrollToHorizontalOffset(visX)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let docWidth = documentView?.bounds.width ?? 0
        let visWidth = contentView.bounds.width
        let maxX = max(0, docWidth - visWidth)
        guard maxX > 0.5 else {
            super.scrollWheel(with: event)
            return
        }
        let deltaX = event.scrollingDeltaX
        let deltaY = event.scrollingDeltaY
        let raw = abs(deltaX) >= abs(deltaY) ? deltaX : deltaY
        guard abs(raw) >= 0.01 else {
            super.scrollWheel(with: event)
            return
        }
        let dx = event.hasPreciseScrollingDeltas ? -raw : (-raw * kTabWheelLineStepPt)
        scrollToHorizontalOffset(contentView.bounds.origin.x + dx)
    }

    func updateEdgeFadeMask() {
        guard let layer = self.layer else { return }
        let width = bounds.width
        let fadeLeft = canScrollLeft
        let fadeRight = canScrollRight

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard (fadeLeft || fadeRight), width > 1.0 else {
            layer.mask = nil
            return
        }
        let maskLayer: CAGradientLayer
        if let existing = fadeMaskLayer {
            maskLayer = existing
        }
        else {
            maskLayer = CAGradientLayer()
            maskLayer.startPoint = CGPoint(x: 0.0, y: 0.5)
            maskLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
            fadeMaskLayer = maskLayer
        }
        maskLayer.frame = bounds
        let fadeFrac = min(kTabEdgeFadeWidth, width * 0.25) / width
        let clearColor = NSColor.clear.cgColor
        let opaqueColor = NSColor.black.cgColor
        if fadeLeft && fadeRight {
            maskLayer.colors = [clearColor, opaqueColor, opaqueColor, clearColor]
            maskLayer.locations = [0.0, NSNumber(value: fadeFrac), NSNumber(value: 1.0 - fadeFrac), 1.0]
        }
        else if fadeLeft {
            maskLayer.colors = [clearColor, opaqueColor, opaqueColor]
            maskLayer.locations = [0.0, NSNumber(value: fadeFrac), 1.0]
        }
        else {
            maskLayer.colors = [opaqueColor, opaqueColor, clearColor]
            maskLayer.locations = [0.0, NSNumber(value: 1.0 - fadeFrac), 1.0]
        }
        if layer.mask !== maskLayer {
            layer.mask = maskLayer
        }
    }

    func updateAutoScroll(forDragLocationInWindow locationInWindow: NSPoint) {
        let pt = convert(locationInWindow, from: nil)
        let sz = bounds.size
        if pt.y < -8.0 || pt.y > sz.height + 8.0 || pt.x < -8.0 || pt.x > sz.width + 8.0 {
            stopAutoScroll()
            return
        }
        var velocity: CGFloat = 0
        if pt.x < kTabAutoScrollEdgeWidth && canScrollLeft {
            velocity = -kTabAutoScrollStepPt
        }
        else if pt.x > sz.width - kTabAutoScrollEdgeWidth && canScrollRight {
            velocity = kTabAutoScrollStepPt
        }
        guard velocity != 0 else {
            stopAutoScroll()
            return
        }
        dragScrollVelocity = velocity
        if dragScrollTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
                guard let self else {
                    timer.invalidate()
                    return
                }
                MainActor.assumeIsolated {
                    let docWidth = self.documentView?.bounds.width ?? 0
                    let visWidth = self.contentView.bounds.width
                    let maxX = max(0, docWidth - visWidth)
                    let curX = self.contentView.bounds.origin.x
                    let nextX = max(0, min(curX + self.dragScrollVelocity, maxX))
                    if abs(nextX - curX) <= 0.01 {
                        self.stopAutoScroll()
                        return
                    }
                    self.scrollToHorizontalOffset(nextX)
                }
            }
            dragScrollTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    func stopAutoScroll() {
        dragScrollTimer?.invalidate()
        dragScrollTimer = nil
        dragScrollVelocity = 0
    }
}

@MainActor
private class TabBarActionButton: NSButton {
    var trackingArea: NSTrackingArea?

    var backgroundColor = NSColor.clear {
        didSet {
            (self.cell as? NSButtonCell)?.backgroundColor = backgroundColor
            needsDisplay = true
        }
    }

    var hoverColor = NSColor.separatorColor.withAlphaComponent(0.2) {
        didSet { needsDisplay = true }
    }

    init(symbolName: String, pointSize: CGFloat, weight: NSFont.Weight) {
        super.init(frame: .zero)
        (self.cell as? NSButtonCell)?.backgroundColor = backgroundColor
        self.controlSize = .mini
        self.bezelStyle = .smallSquare
        self.isBordered = false
        self.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight))
        self.imagePosition = .imageOnly
        self.imageScaling = .scaleNone
        self.setButtonType(.momentaryChange)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        (self.cell as? NSButtonCell)?.backgroundColor = backgroundColor
        needsDisplay = true
    }

    override var alignmentRectInsets: NSEdgeInsets {
        // Default implementation reports NSEdgeInsets(top: 2.0, left: 0.0, bottom: 1.5, right: 0.0),
        // which causes the frame of NSButton to be taller than we need (23x26.5 instead of 23x23)
        return NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()

        if let ta = trackingArea {
            if ta.rect == self.bounds {
                return // only rebuild the tracking area if there's a reason to
            }
            self.removeTrackingArea(ta)
        }
        let options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        trackingArea = NSTrackingArea(rect: self.bounds, options: options, owner: self, userInfo: nil)
        self.addTrackingArea(trackingArea!)
    }

    override func mouseEntered(with event: NSEvent) {
        (self.cell as? NSButtonCell)?.backgroundColor = hoverColor
    }

    override func mouseExited(with event: NSEvent) {
        (self.cell as? NSButtonCell)?.backgroundColor = backgroundColor
    }

    override var acceptsFirstResponder: Bool {
        return false
    }
}

@MainActor
private class AddTabButton: TabBarActionButton {
    var longPressAction: Selector?
    var longPressDelay: TimeInterval = 0.33
    var longPressScheduled: Bool = false
    var longPressFired: Bool = false

    init() {
        super.init(symbolName: "plus", pointSize: 13, weight: .regular)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc func fireLongPress() {
        guard let action = longPressAction, let target = self.target, longPressScheduled else { return }
        longPressScheduled = false
        longPressFired = true
        _ = self.sendAction(action, to: target)
    }

    override func mouseDown(with event: NSEvent) {
        if self.longPressAction != nil {
            longPressScheduled = true
            longPressFired = false
            self.perform(#selector(fireLongPress), with: nil, afterDelay: longPressDelay, inModes: [.common])
        }
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let action = longPressAction, let target = self.target else { return }
        _ = self.sendAction(action, to: target)
    }

    override func sendAction(_ action: Selector?, to target: Any?) -> Bool {
        if action == self.action && longPressFired {
            longPressFired = false
            return true
        }
        longPressScheduled = false
        return super.sendAction(action, to: target)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        longPressScheduled = false
        longPressFired = false
    }
}

private class SeparatorFlowLayout: NSCollectionViewFlowLayout {
    private var lastLayoutBoundsSize: NSSize = .zero

    override func prepare() {
        super.prepare()
        lastLayoutBoundsSize =
            collectionView?.enclosingScrollView?.contentView.bounds.size ?? collectionView?.bounds.size ?? .zero
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        return abs(newBounds.width - lastLayoutBoundsSize.width) > 0.5 ||
               abs(newBounds.height - lastLayoutBoundsSize.height) > 0.5
    }
    
    override func invalidationContext(forBoundsChange newBounds: NSRect) -> NSCollectionViewLayoutInvalidationContext {
        let context = super.invalidationContext(forBoundsChange: newBounds) as! NSCollectionViewFlowLayoutInvalidationContext
        context.invalidateFlowLayoutDelegateMetrics = true
        context.invalidateFlowLayoutAttributes = true
        return context
    }
}

@objc
private class DraggingItem: NSPasteboardItem {
    /// Index of the item inside the source collection view that's being dragged
    @objc public let sourceIndexPath: IndexPath
    
    /// The tab view item being dragged
    @objc public let tabViewItem: NSTabViewItem
    
    @objc public var didReinsertIntoInitial: Bool = false
    
    @objc public init(sourceIndexPath: IndexPath, tabViewItem: NSTabViewItem) {
        self.sourceIndexPath = sourceIndexPath
        self.tabViewItem = tabViewItem
        super.init()
        super.setString("", forType: NCPanelTabBarDraggingUTI)
    }
    
    required init?(pasteboardPropertyList propertyList: Any, ofType type: NSPasteboard.PasteboardType) {
        fatalError("init(pasteboardPropertyList:ofType:) has not been implemented")
    }
}

@objc
public class NCPanelTabBarView: NSView,
                                NSTabViewDelegate,
                                NSCollectionViewDelegate,
                                NSCollectionViewDelegateFlowLayout
{
    /// The NSTabView instance this TabBar represents
    @objc public var tabView: NSTabView?
    
    @objc public var themeProvider: NCPanelTabBarThemeProvider? {
        didSet {
            themeProviderWasUpdated()
        }
    }
    
    /// The delegate for both NSTabView and NCPanelTabBarView, events from NSTabView and received by this class and trampolined to this delegate
    @objc public weak var delegate: NCPanelTabBarViewDelegate?
    
    private let collectionView: CollectionView = CollectionView()
    private let scrollView: TabBarScrollView = TabBarScrollView()
    private let flowLayout: SeparatorFlowLayout = SeparatorFlowLayout()
    private var dataSource: NSCollectionViewDiffableDataSource<Int, NSTabViewItem>!
    
    /// When true, tabViewDidChangeNumberOfTabViewItems won't trigger a reload.
    private var suppressCollectionViewReload = false
    private var isUpdatingOverflowChrome = false
    private var lastTrackedWindowPoint: NSPoint?
    
    private var overflowTabsSeparator: ColorSeparatorLine!
    private var overflowTabsButtonView: TabBarActionButton!
    private var overflowSeparatorWidthConstraint: NSLayoutConstraint!
    private var overflowButtonWidthConstraint: NSLayoutConstraint!
    private var addTabPlusButton: AddTabButton!
    
    private var addTabPlusSeparator: ColorSeparatorLine!
    private var bottomSeparatorLine: ColorSeparatorLine!
    
    private var firstResponderObservation: NSKeyValueObservation?
    private weak var observedWindow: NSWindow?
    
    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupViews()
    }
    
    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupViews()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    public override func draw(_ dirtyRect: NSRect) {
        if let themeProvider {
            let isKey = window?.isKeyWindow ?? false
            let bg = isKey ? themeProvider.regularKeyWndBackgroundColor : themeProvider.regularNotKeyWndBackgroundColor
            bg.set()
            if bg.alphaComponent == 1.0 {
                bounds.fill()
            }
            else {
                bounds.fill(using: .sourceOver)
            }
        }
        else {
            super.draw(dirtyRect)
        }
    }
    
    private func setupViews() {
        wantsLayer = true
        
        flowLayout.scrollDirection = .horizontal
        flowLayout.minimumInteritemSpacing = 0
        flowLayout.minimumLineSpacing = 0
        flowLayout.itemSize = NSSize(width: kMinTabWidth, height: kTabHeight)
        flowLayout.sectionInset = .init(top: 0, left: 0, bottom: 0, right: 0)
        
        collectionView.collectionViewLayout = flowLayout
        collectionView.delegate = self
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = false
        collectionView.backgroundColors = [.clear]
        collectionView.register(
            TabBarItem.self,
            forItemWithIdentifier: NSUserInterfaceItemIdentifier("NCPanelTabBarItem")
        )
        collectionView.registerForDraggedTypes([NCPanelTabBarDraggingUTI])
        collectionView.setDraggingSourceOperationMask(.move, forLocal: true)
        collectionView.setDraggingSourceOperationMask([], forLocal: false)
        collectionView.autoresizingMask = [.width, .height]
        
        // Build the diffable data source.  The closure is the sole place that
        // dequeues and configures NCPanelTabBarItem cells.
        let identifier = NSUserInterfaceItemIdentifier("NCPanelTabBarItem")
        dataSource = NSCollectionViewDiffableDataSource<Int, NSTabViewItem>(collectionView: collectionView) { [weak self] cv, indexPath, tabViewItem in
            guard let self else { return NSCollectionViewItem() }
            let cell = cv.makeItem(withIdentifier: identifier, for: indexPath)
            if let barItem = cell as? TabBarItem {
                barItem.configure(with: tabViewItem.label)
                barItem.tabViewItem = tabViewItem
                barItem.tabBarView = self
                updateTabBarItemFromTheme(barItem)
            }
            return cell
        }
        
        // Embed in custom horizontal scroll view (edge fade mask, wheel -> horizontal, drag auto-scroll)
        scrollView.documentView = collectionView
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.onHoverLocationChanged = { [weak self] windowPoint in
            self?.lastTrackedWindowPoint = windowPoint
            self?.updateHover(atWindowPoint: windowPoint)
        }
        scrollView.onScrollBoundsChanged = { [weak self] in
            self?.reconcileHoverState()
        }
        addSubview(scrollView)

        overflowTabsSeparator = ColorSeparatorLine()
        overflowTabsSeparator.borderColor = NSColor.separatorColor
        overflowTabsSeparator.translatesAutoresizingMaskIntoConstraints = false
        overflowTabsSeparator.isHidden = true
        addSubview(overflowTabsSeparator)

        overflowTabsButtonView = TabBarActionButton(symbolName: "chevron.down", pointSize: 11, weight: .semibold)
        overflowTabsButtonView.action = #selector(overflowTabsButtonPressed)
        overflowTabsButtonView.target = self
        overflowTabsButtonView.translatesAutoresizingMaskIntoConstraints = false
        overflowTabsButtonView.isHidden = true
        addSubview(overflowTabsButtonView)
        
        addTabPlusSeparator = ColorSeparatorLine()
        addTabPlusSeparator.borderColor = NSColor.systemOrange
        addTabPlusSeparator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(addTabPlusSeparator)
        
        bottomSeparatorLine = ColorSeparatorLine()
        bottomSeparatorLine.borderColor = NSColor.systemOrange
        bottomSeparatorLine.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bottomSeparatorLine)
        
        addTabPlusButton = AddTabButton()
        addTabPlusButton.action = #selector(addTabButtonPressed)
        addTabPlusButton.longPressAction = #selector(addTabButtonLongPressed)
        addTabPlusButton.target = self
        addTabPlusButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(addTabPlusButton)

        overflowSeparatorWidthConstraint = overflowTabsSeparator.widthAnchor.constraint(equalToConstant: 0.0)
        overflowButtonWidthConstraint = overflowTabsButtonView.widthAnchor.constraint(equalToConstant: 0.0)
        
        NSLayoutConstraint.activate([
            bottomSeparatorLine.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomSeparatorLine.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomSeparatorLine.bottomAnchor.constraint(equalTo: bottomAnchor),
            bottomSeparatorLine.heightAnchor.constraint(equalToConstant: 1.0),
            
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: overflowTabsSeparator.leadingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomSeparatorLine.topAnchor),

            overflowTabsSeparator.topAnchor.constraint(equalTo: topAnchor),
            overflowTabsSeparator.trailingAnchor.constraint(equalTo: overflowTabsButtonView.leadingAnchor),
            overflowTabsSeparator.bottomAnchor.constraint(equalTo: bottomSeparatorLine.topAnchor),
            overflowSeparatorWidthConstraint,

            overflowTabsButtonView.topAnchor.constraint(equalTo: topAnchor),
            overflowTabsButtonView.trailingAnchor.constraint(equalTo: addTabPlusSeparator.leadingAnchor),
            overflowTabsButtonView.bottomAnchor.constraint(equalTo: bottomSeparatorLine.topAnchor),
            overflowButtonWidthConstraint,
            
            addTabPlusSeparator.topAnchor.constraint(equalTo: topAnchor),
            addTabPlusSeparator.trailingAnchor.constraint(equalTo: addTabPlusButton.leadingAnchor),
            addTabPlusSeparator.bottomAnchor.constraint(equalTo: bottomSeparatorLine.topAnchor),
            addTabPlusSeparator.widthAnchor.constraint(equalToConstant: 1.0),
            
            addTabPlusButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            addTabPlusButton.topAnchor.constraint(equalTo: topAnchor),
            addTabPlusButton.bottomAnchor.constraint(equalTo: bottomSeparatorLine.topAnchor),
            addTabPlusButton.widthAnchor.constraint(equalTo: addTabPlusButton.heightAnchor)
        ])
    }
    
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let prev = observedWindow {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: prev)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: prev)
            observedWindow = nil
        }
        if let window = self.window {
            observedWindow = window
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowKeyStateChanged(_:)),
                name: NSWindow.didBecomeKeyNotification,
                object: window
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowKeyStateChanged(_:)),
                name: NSWindow.didResignKeyNotification,
                object: window
            )
            firstResponderObservation = window.observe(\.firstResponder) { window, change in
                MainActor.assumeIsolated {
                    self.updateActiveFlags()
                }
            }
        }
        else {
            firstResponderObservation?.invalidate()
            firstResponderObservation = nil
        }
        needsDisplay = true
    }

    @objc private func windowKeyStateChanged(_ note: Notification) {
        needsDisplay = true
    }

    private var tabItemCount: Int {
        guard collectionView.numberOfSections > 0 else { return 0 }
        return collectionView.numberOfItems(inSection: 0)
    }

    public override func layout() {
        updateOverflowChrome(commitLayout: false)
        super.layout()
        scrollView.updateEdgeFadeMask()
        reconcileHoverState()
    }

    private func updateOverflowChrome(commitLayout: Bool) {
        guard !isUpdatingOverflowChrome else { return }
        isUpdatingOverflowChrome = true
        defer { isUpdatingOverflowChrome = false }

        let itemCount = tabItemCount
        let fullStripWidth = max(0, bounds.width - kTrailingAddChromeWidth)
        let overflowing = itemCount > 1 && (CGFloat(itemCount) * kMinTabWidth > fullStripWidth + 0.5)
        let sepWidth: CGFloat = overflowing ? 1.0 : 0.0
        let btnWidth: CGFloat = overflowing ? kOverflowButtonWidth : 0.0

        var changed = false
        if abs(overflowSeparatorWidthConstraint.constant - sepWidth) > 0.1 {
            overflowSeparatorWidthConstraint.constant = sepWidth
            changed = true
        }
        if abs(overflowButtonWidthConstraint.constant - btnWidth) > 0.1 {
            overflowButtonWidthConstraint.constant = btnWidth
            changed = true
        }
        if overflowTabsSeparator.isHidden == overflowing {
            overflowTabsSeparator.isHidden = !overflowing
        }
        if overflowTabsButtonView.isHidden == overflowing {
            overflowTabsButtonView.isHidden = !overflowing
        }
        if changed && commitLayout {
            layoutSubtreeIfNeeded()
        }
        scrollView.updateEdgeFadeMask()
    }
    
    // Returns either the selected tab if it's the first responder or it's ancestor, or nil otherwise
    private func getActiveTabItem() -> NSTabViewItem? {
        let firstResponder = self.window?.firstResponder
        if let tabView = tabView, let selected = tabView.selectedTabViewItem {
            if let view = selected.view {
                if view == firstResponder {
                    return selected
                }
                if let firstResponderView = firstResponder as? NSView, firstResponderView.isDescendant(of: view) {
                    return selected
                }
            }
        }
        return nil
    }
    
    private func updateActiveFlags() {
        let activeTab = getActiveTabItem()
        for item in collectionView.visibleItems() {
            if let tabBarItem = item as? TabBarItem {
                tabBarItem.isActive = tabBarItem.tabViewItem == activeTab
            }
        }
    }
    
    /// Reload when tabView changes
    @objc public func reloadTabs() {
        reloadTabs(ensureSelectedVisible: true, scrollPadding: kTabScrollIntoViewPadding)
    }

    private func reloadTabs(ensureSelectedVisible: Bool, scrollPadding: CGFloat) {
        rebuildCollectionViewFromTabView()
        updateOverflowChrome(commitLayout: true)
        collectionView.collectionViewLayout?.invalidateLayout()
        syncSelectionToCollectionView(ensureVisible: ensureSelectedVisible, scrollPadding: scrollPadding)
        updateActiveFlags()
        reconcileHoverState()
    }
    
    /// Fill the collection with the tabs of the underlying TabView
    private func rebuildCollectionViewFromTabView() {
        guard let tabView else { return }
        var snapshot = NSDiffableDataSourceSnapshot<Int, NSTabViewItem>()
        snapshot.appendSections([0])
        snapshot.appendItems(tabView.tabViewItems)
        dataSource.apply(snapshot, animatingDifferences: false)
    }
    
    private func syncSelectionToCollectionView(ensureVisible: Bool = true,
                                               scrollPadding: CGFloat = kTabScrollIntoViewPadding) {
        guard let tabView = tabView,
              let selected = tabView.selectedTabViewItem,
              let indexPath = dataSource.indexPath(for: selected) else { return }
        collectionView.selectionIndexPaths = [indexPath]
        updateOverflowChrome(commitLayout: true)
        collectionView.layoutSubtreeIfNeeded()
        if ensureVisible {
            let itemRect: NSRect
            if let attrs = flowLayout.layoutAttributesForItem(at: indexPath) {
                itemRect = attrs.frame
            }
            else {
                itemRect = NSRect(
                    x: CGFloat(indexPath.item) * kMinTabWidth,
                    y: 0,
                    width: kMinTabWidth,
                    height: kTabHeight
                )
            }
            scrollView.scrollRectToVisibleHorizontally(itemRect, padding: scrollPadding)
        }
        else {
            scrollView.clampHorizontalScrollOffset()
        }
        let vis = collectionView.visibleRect
        if !vis.isEmpty {
            collectionView.prepareContent(in: vis)
        }
        collectionView.layoutSubtreeIfNeeded()
    }
    
    @objc public func numberOfTabViewItems() -> Int {
        return tabView?.numberOfTabViewItems ?? 0
    }
    
    @objc public func indexOfTabViewItem(_ item: NSTabViewItem) -> Int {
        return tabView?.indexOfTabViewItem(item) ?? NSNotFound
    }
    
    @objc public func selectedTabViewItem() -> NSTabViewItem? {
        return tabView?.selectedTabViewItem
    }
    
    @objc public func selectTabViewItem(_ item: NSTabViewItem) {
        if let tab_index = tabView?.indexOfTabViewItem(item), tab_index != NSNotFound {
            tabView?.selectTabViewItem(item)
            syncSelectionToCollectionView()
        }
    }
    
    @objc public func removeTabViewItem(_ item: NSTabViewItem) {
        guard let tabView else { return }
        tabView.removeTabViewItem(item)
        self.tabViewDidChangeNumberOfTabViewItems(tabView)
    }

    @objc public func closeTabViewItem(_ item: NSTabViewItem) {
        closeTabViewItems([item])
    }

    @objc public func closeTabViewItems(_ items: [NSTabViewItem]) {
        guard let tabView, !items.isEmpty else { return }
        let existing = tabView.tabViewItems
        guard existing.count > 1 else { return }

        var seen = Set<ObjectIdentifier>()
        var toRemove: [NSTabViewItem] = []
        let maxRemovable = existing.count - 1
        for item in items {
            let oid = ObjectIdentifier(item)
            if seen.contains(oid) { continue }
            guard tabView.indexOfTabViewItem(item) != NSNotFound else { continue }
            seen.insert(oid)
            toRemove.append(item)
            if toRemove.count >= maxRemovable {
                break
            }
        }
        guard !toRemove.isEmpty else { return }

        let selectedBefore = tabView.selectedTabViewItem
        let closedSelected = (selectedBefore != nil) && toRemove.contains { $0 === selectedBefore }

        suppressCollectionViewReload = true
        for item in toRemove {
            tabView.removeTabViewItem(item)
        }
        suppressCollectionViewReload = false

        if let delegate = delegate,
           delegate.responds(to: #selector(NSTabViewDelegate.tabViewDidChangeNumberOfTabViewItems(_:)))
        {
            delegate.tabViewDidChangeNumberOfTabViewItems?(tabView)
        }
        reloadTabs(ensureSelectedVisible: closedSelected, scrollPadding: 0.0)
        if let delegate,
           delegate.responds(to: #selector(NCPanelTabBarViewDelegate.tabView(_:didCloseTabViewItem:))) {
            for item in toRemove {
                delegate.tabView?(tabView, didCloseTabViewItem: item)
            }
        }
    }
    
    public func tabView(_ tabView: NSTabView, shouldSelect tabViewItem: NSTabViewItem?) -> Bool {
        // Forward to delegate if implemented; default to true
        if let delegate = delegate, delegate.responds(to: #selector(NSTabViewDelegate.tabView(_:shouldSelect:))) {
            return delegate.tabView?(tabView, shouldSelect: tabViewItem) ?? true
        }
        return true
    }
    
    public func tabView(_ tabView: NSTabView, willSelect tabViewItem: NSTabViewItem?) {
        // Forward to delegate if implemented
        if let delegate = delegate, delegate.responds(to: #selector(NSTabViewDelegate.tabView(_:willSelect:))) {
            delegate.tabView?(tabView, willSelect: tabViewItem)
        }
    }
    
    public func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        // Forward to delegate if implemented
        if let delegate = delegate, delegate.responds(to: #selector(NSTabViewDelegate.tabView(_:didSelect:))) {
            delegate.tabView?(tabView, didSelect: tabViewItem)
        }
        guard !suppressCollectionViewReload else { return }
        syncSelectionToCollectionView()
        updateActiveFlags()
    }
    
    public func tabViewDidChangeNumberOfTabViewItems(_ tabView: NSTabView) {
        if let delegate = delegate,
           delegate.responds(to: #selector(NSTabViewDelegate.tabViewDidChangeNumberOfTabViewItems(_:)))
        {
            delegate.tabViewDidChangeNumberOfTabViewItems?(tabView)
        }
        guard !suppressCollectionViewReload else { return }
        reloadTabs()
    }
    
    public func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        guard let indexPath = indexPaths.first,
              let tabViewItem = dataSource.itemIdentifier(for: indexPath) else { return }
        tabView?.selectTabViewItem(tabViewItem)
    }
    
    public func collectionView(
        _ collectionView: NSCollectionView,
        layout collectionViewLayout: NSCollectionViewLayout,
        sizeForItemAt indexPath: IndexPath
    ) -> NSSize {
        let items: Int = tabItemCount
        guard items > 0 else { return flowLayout.itemSize }
        let boundsWidth = scrollView.bounds.width
        let available: Int = Int(boundsWidth.rounded())
        let integerWidth : Int = available
        let baseWidth : Int = integerWidth / items
        let remainder : Int = integerWidth % items
        let itemWidth : Int = baseWidth + (indexPath.item < remainder ? 1 : 0)
        let baseItemSize: NSSize = flowLayout.itemSize
        if( itemWidth < Int(baseItemSize.width)) {
            return baseItemSize
        }
        else {
            return NSSize(width: CGFloat(itemWidth), height: baseItemSize.height)
        }
    }
    
    public func collectionView(_ collectionView: NSCollectionView, canDragItemsAt indexPaths: Set<IndexPath>, with event: NSEvent) -> Bool {
        // Only allow dragging if there's more than one tab, since we can't leave the panel empty
        return tabItemCount > 1
    }
    
    public func collectionView(_ collectionView: NSCollectionView,
                               pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
        guard let tabViewItem = dataSource.itemIdentifier(for: indexPath) else { return nil }
        let item = DraggingItem(sourceIndexPath: indexPath, tabViewItem: tabViewItem)
        return item
    }
    
    public func collectionView(_ collectionView: NSCollectionView,
                               validateDrop draggingInfo: any NSDraggingInfo,
                               proposedIndexPath proposedDropIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                               dropOperation proposedDropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
        guard let pasteboardItem: DraggingItem = draggingItem(from: draggingInfo.draggingPasteboard) else { return [] }
        scrollView.updateAutoScroll(forDragLocationInWindow: draggingInfo.draggingLocation)
        let draggedItem: NSTabViewItem = pasteboardItem.tabViewItem
        
        // By default, if the dragged tab is not leaving the original and is only dragged inside it,
        // NSCollectionView shows it as a blank spot, which looks super weird.
        // To work around that, simply remove the element and place it back in the same spot once.
        if pasteboardItem.didReinsertIntoInitial == false {
            var snapshot = dataSource.snapshot()
            if snapshot.itemIdentifiers(inSection: 0).contains(draggedItem)  {
                let orig = snapshot
                snapshot.deleteItems([draggedItem])
                dataSource.apply(snapshot, animatingDifferences: false)
                dataSource.apply(orig, animatingDifferences: false)
            }
            pasteboardItem.didReinsertIntoInitial = true;
        }
        
        // The drop operation should use the index where the item is placed, not before it
        proposedDropOperation.pointee = .on
        
        // The collection of tabs in this collection prior to any transformations (possibly including the phantom one)
        let snapshotItems: [NSTabViewItem] = dataSource.snapshot().itemIdentifiers(inSection: 0)
        
        // Whether the dragged item is already inserted into this collection view
        let itemPresent: Bool = snapshotItems.contains(draggedItem)
        
        // The number of item this collection should have, including a phantom slot
        let targetSlotCount: Int = snapshotItems.count + (itemPresent ? 0 : 1)
        assert(targetSlotCount > 0)
        
        // Index where the dragged item should be in this collection
        let targetVisualIndex = computeTargetSlot(for: draggingInfo, slotCount: targetSlotCount)
        
        // Current index of the dragged item inside this collection, if any
        let currentIdx: Int = itemPresent ? snapshotItems.firstIndex(of: draggedItem)! : -1
        if targetVisualIndex != currentIdx {
            // Need to adjust this collection to reflect the changed drag position
            var snapshot = dataSource.snapshot()
            if itemPresent {
                snapshot.deleteItems([draggedItem])
            }
            let remaining : [NSTabViewItem] = snapshot.itemIdentifiers(inSection: 0)
            if targetVisualIndex < remaining.count {
                snapshot.insertItems([draggedItem], beforeItem: remaining[targetVisualIndex])
            } else {
                snapshot.appendItems([draggedItem], toSection: 0)
            }
            dataSource.apply(snapshot, animatingDifferences: true)
        }
        
        // Update the proposed drop index to reflect the visual index where we predict the item should fall
        if  proposedDropIndexPath.pointee.item != targetVisualIndex  {
            proposedDropIndexPath.pointee = NSIndexPath(forItem: targetVisualIndex, inSection: 0)
        }
        
        return .move
    }
    
    public func collectionView(_ collectionView: NSCollectionView,
                               acceptDrop draggingInfo: any NSDraggingInfo,
                               indexPath: IndexPath,
                               dropOperation: NSCollectionView.DropOperation) -> Bool {
        guard let sourceBar : NCPanelTabBarView = (draggingInfo.draggingSource as? NSCollectionView)?.delegate as? NCPanelTabBarView,
              let pasteboardItem : DraggingItem = draggingItem(from: draggingInfo.draggingPasteboard),
              let tabView else { return false }
        let draggedItem: NSTabViewItem = pasteboardItem.tabViewItem
        
        // Did we drop into ourselves?
        let isSameInstance = (sourceBar === self)
        let snapshotItems   = dataSource.snapshot().itemIdentifiers(inSection: 0)
        assert(snapshotItems.contains(draggedItem), "Dragged item not found in the snapshot")
        
        if isSameInstance {
            // Reorder within the same NSTabView.
            // For simplicity, dump the entire snapshot back into NSTabView (that's suboptimal)
            suppressCollectionViewReload = true
            tabView.tabViewItems = snapshotItems
            suppressCollectionViewReload = false
        } else {
            // Cross-instance: move draggedItem from source's NSTabView into ours.
            guard let sourceTabView : NSTabView = sourceBar.tabView else { return false }
            
            // Remove the source item from the source NSTabView instance and force-reload the connected NCPanelTabBarView
            sourceBar.suppressCollectionViewReload = true
            sourceTabView.removeTabViewItem(draggedItem)
            sourceBar.suppressCollectionViewReload = false
            sourceBar.reloadTabs()
            
            // Update our underlying NSTabView by inserting the new tab
            let insertionIdx : Int = snapshotItems.firstIndex(of: draggedItem)!
            suppressCollectionViewReload = true
            tabView.insertTabViewItem(draggedItem, at: insertionIdx)
            suppressCollectionViewReload = false
        }
        
        scrollView.stopAutoScroll()
        updateOverflowChrome(commitLayout: true)
        syncSelectionToCollectionView()
        reconcileHoverState()
        
        if let delegate,
           delegate.responds(to: #selector(NCPanelTabBarViewDelegate.tabView(_:didDropTabViewItem:inTabBarView:))) {
            delegate.tabView?(tabView, didDropTabViewItem: draggedItem, inTabBarView: self)
        }
        return true
    }
    
    public func collectionView(_ collectionView: NSCollectionView,
                               draggingSession session: NSDraggingSession,
                               willBeginAt screenPoint: NSPoint,
                               forItemsAt indexPaths: Set<IndexPath>) {
        // If the drag is ended without a drop - immediately revert the UI to the original state
        session.animatesToStartingPositionsOnCancelOrFail = false
    }
    
    public func collectionView(_ collectionView: NSCollectionView,
                               draggingSession session: NSDraggingSession,
                               endedAt screenPoint: NSPoint,
                               dragOperation operation: NSDragOperation) {
        scrollView.stopAutoScroll()
        // Successful drops are fully committed in acceptDrop; only cancellations need cleanup.
        guard operation == [] else { return }
        rebuildCollectionViewFromTabView()
        updateOverflowChrome(commitLayout: true)
        reconcileHoverState()
    }
    
    fileprivate func collectionView(_ collectionView: NSCollectionView,
                                    draggingExited session: (any NSDraggingInfo)?) {
        scrollView.stopAutoScroll()
        // Whenever a drag leaves this collection view, we need to remove the temporary placed item from it
        guard let session = session,
              let draggedItem = self.draggingItem(from: session.draggingPasteboard) else { return }
        let draggedTabView : NSTabViewItem = draggedItem.tabViewItem
        var snapshot = dataSource.snapshot()
        guard snapshot.itemIdentifiers(inSection: 0).contains(draggedTabView) else { return }
        snapshot.deleteItems([draggedTabView])
        dataSource.apply(snapshot, animatingDifferences: true)
        updateOverflowChrome(commitLayout: true)
        reconcileHoverState()
    }
    
    /// Retrieves the live NCPanelTabBarDraggingItem from a pasteboard (local drags preserve identity).
    private func draggingItem(from pasteboard: NSPasteboard) -> DraggingItem? {
        guard let items = pasteboard.pasteboardItems else { return nil }
        return items.first as? DraggingItem
    }
    
    /// Converts the drag cursor position to a slot index in [0, slotCount).
    /// Snaps to the nearest inter-item gap: left half of an item → insert before it,
    /// right half → insert after it.
    private func computeTargetSlot(for draggingInfo: NSDraggingInfo, slotCount: Int) -> Int {
        // TODO: optimize this
        let inView : NSPoint = collectionView.convert(draggingInfo.draggingLocation, from: nil)
        let itemCount : Int = tabItemCount
        // Walk visible layout attributes to find which item the cursor is over.
        if let layout : NSCollectionViewLayout = collectionView.collectionViewLayout {
            for i in 0..<itemCount {
                let ip = IndexPath(item: i, section: 0)
                if let attrs = layout.layoutAttributesForItem(at: ip) {
                    if attrs.frame.contains(inView) {
                        // Left half → before this item; right half → after it.
                        let midX = attrs.frame.midX
                        return inView.x < midX ? i : i + 1
                    }
                }
            }
        }
        
        // Cursor is outside all items — clamp to nearest end.
        let contentWidth = collectionView.collectionViewLayout?.collectionViewContentSize.width ?? collectionView.bounds.width
        let itemWidth = contentWidth / CGFloat(max(itemCount, 1))
        return max(0, min(Int((inView.x / max(itemWidth, 1)).rounded()), slotCount))
    }
    
    fileprivate func tabBarItemCloseButtonClicked(_ tabViewItem: NSTabViewItem) {
        closeTabViewItem(tabViewItem)
    }
    
    fileprivate func tabBarItemShouldShowCloseButton(_ tabViewItem: NSTabViewItem) -> Bool {
        return tabItemCount > 1
    }

    private func updateHover(atWindowPoint windowPoint: NSPoint?) {
        let shouldAllowClose = tabItemCount > 1
        var hitItem: TabBarItem?
        if let windowPoint {
            let ptInScroll = scrollView.convert(windowPoint, from: nil)
            if scrollView.contentView.frame.contains(ptInScroll) {
                let ptInCollection = collectionView.convert(windowPoint, from: nil)
                for item in collectionView.visibleItems() {
                    if let barItem = item as? TabBarItem, barItem.view.frame.contains(ptInCollection) {
                        hitItem = barItem
                        break
                    }
                }
            }
        }
        for item in collectionView.visibleItems() {
            guard let barItem = item as? TabBarItem else { continue }
            let isHit = (hitItem === barItem)
            barItem.setHovered(isHit, showCloseButton: shouldAllowClose)
            barItem.updateCloseButtonHover(atWindowPoint: isHit ? windowPoint : nil)
        }
    }

    private func reconcileHoverState() {
        guard let window = self.window else {
            lastTrackedWindowPoint = nil
            scrollView.syncPointerInside(false)
            updateHover(atWindowPoint: nil)
            return
        }
        let livePoint = window.mouseLocationOutsideOfEventStream
        let inScroll = scrollView.contentView.frame.contains(scrollView.convert(livePoint, from: nil))
        let topWindowMatches = window.isVisible &&
            NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == window.windowNumber
        if topWindowMatches && inScroll {
            scrollView.syncPointerInside(true)
            lastTrackedWindowPoint = livePoint
            updateHover(atWindowPoint: livePoint)
        }
        else if topWindowMatches && !inScroll {
            scrollView.syncPointerInside(false)
            lastTrackedWindowPoint = nil
            updateHover(atWindowPoint: nil)
        }
        else if scrollView.isPointerInside, let tracked = lastTrackedWindowPoint {
            updateHover(atWindowPoint: tracked)
        }
        else {
            updateHover(atWindowPoint: nil)
        }
    }
    
    @objc public func closeButtonOfTabViewItem(_ item: NSTabViewItem) -> NSButton? {
        guard let indexPath = dataSource.indexPath(for: item),
              let tabBarItem = collectionView.item(at: indexPath) as? TabBarItem else {
            return nil
        }
        return tabBarItem.closeButton
    }
    
    @objc public func overflowTabsButton() -> NSButton? {
        return overflowTabsButtonView
    }
    
    @objc public func addTabButton() -> NSButton? {
        return addTabPlusButton
    }
    
    @objc public override func menu(for event: NSEvent) -> NSMenu? {
        guard let tabView else { return super.menu(for: event) }
        
        let localPosition : NSPoint = convert(event.locationInWindow, from: nil)
        
        // If the menu request lands into the collection view - try to delegate it to the client
        if scrollView.frame.contains(localPosition) {
            let collectionViewPosition : NSPoint = collectionView.convert(localPosition, from: self)
            if let indexPath = collectionView.indexPathForItem(at: collectionViewPosition), indexPath.last != nil {
                let item : NSTabViewItem = tabView.tabViewItem(at: indexPath.last!)
                if let delegate = delegate, delegate.responds(to: #selector(NCPanelTabBarViewDelegate.tabView(_:menuForTabViewItem:))) {
                    return delegate.tabView?(tabView, menuForTabViewItem: item)
                }
            }
        }
        
        return super.menu(for: event)
    }
    
    @objc private func buildDefaultOverflowMenu(for tabView: NSTabView) -> NSMenu {
        let menu = NSMenu(title: "")
        menu.autoenablesItems = false
        let selected = tabView.selectedTabViewItem
        for item in tabView.tabViewItems {
            let menuItem = NSMenuItem(
                title: item.label,
                action: #selector(selectTabFromOverflowMenu(_:)),
                keyEquivalent: ""
            )
            menuItem.target = self
            menuItem.representedObject = item
            menuItem.toolTip = (item.toolTip?.isEmpty == false) ? item.toolTip : item.label
            menuItem.state = (item === selected) ? .on : .off
            menu.addItem(menuItem)
        }
        return menu
    }

    @objc private func overflowTabsButtonPressed() {
        guard let tabView else { return }
        let menu: NSMenu
        if let delegate,
           delegate.responds(to: #selector(NCPanelTabBarViewDelegate.tabView(_:overflowMenuForTabBarView:))),
           let provided = delegate.tabView?(tabView, overflowMenuForTabBarView: self) {
            menu = provided
        }
        else {
            menu = buildDefaultOverflowMenu(for: tabView)
        }
        scrollView.syncPointerInside(false)
        lastTrackedWindowPoint = nil
        updateHover(atWindowPoint: nil)
        menu.popUp(positioning: nil,
                   at: NSPoint(x: 0, y: overflowTabsButtonView.bounds.maxY + 2),
                   in: overflowTabsButtonView)
    }

    @objc private func selectTabFromOverflowMenu(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? NSTabViewItem else { return }
        selectTabViewItem(item)
    }

    @objc public func addTabButtonPressed() {
        guard let tabView else { return }
        if let delegate = delegate, delegate.responds(to: #selector(NCPanelTabBarViewDelegate.addNewTabToTabView(_:) )) {
            delegate.addNewTabToTabView?(tabView)
        }
    }
    
    @objc public func addTabButtonLongPressed() {
        guard let tabView else { return }
        if let delegate = delegate, delegate.responds(to: #selector(NCPanelTabBarViewDelegate.showAddTabMenuForTabView(_:) )) {
            delegate.showAddTabMenuForTabView?(tabView)
        }
    }
    
    private func themeProviderWasUpdated() {
        guard let themeProvider else { return }
        updateFromTheme()
        themeProvider.observeChangesWith {
            [weak self] in
            self?.updateFromTheme()
        }
    }
    
    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateFromTheme()
        needsDisplay = true
    }

    private func updateFromTheme() {
        guard let themeProvider else { return }
        overflowTabsSeparator.borderColor = themeProvider.separatorColor
        overflowTabsSeparator.needsDisplay = true
        overflowTabsButtonView.contentTintColor = themeProvider.pictogramColor
        overflowTabsButtonView.backgroundColor = themeProvider.selectedKeyWndInactiveBackgroundColor
        overflowTabsButtonView.hoverColor = themeProvider.regularKeyWndHoverBackgroundColor
        overflowTabsButtonView.needsDisplay = true
        addTabPlusSeparator.borderColor = themeProvider.separatorColor
        addTabPlusSeparator.needsDisplay = true
        bottomSeparatorLine.borderColor = themeProvider.separatorColor
        bottomSeparatorLine.needsDisplay = true
        addTabPlusButton.contentTintColor = themeProvider.pictogramColor
        addTabPlusButton.backgroundColor = themeProvider.selectedKeyWndInactiveBackgroundColor
        addTabPlusButton.hoverColor = themeProvider.regularKeyWndHoverBackgroundColor
        addTabPlusButton.needsDisplay = true
        needsDisplay = true
        
        for item in collectionView.visibleItems() {
            if let tabBarItem = item as? TabBarItem {
                updateTabBarItemFromTheme(tabBarItem)
                tabBarItem.view.needsDisplay = true
            }
        }
    }
    
    private func updateTabBarItemFromTheme(_ item: TabBarItem) {
        guard let themeProvider else { return }
        item.selectedKeyWndActiveBackgroundColor = themeProvider.selectedKeyWndActiveBackgroundColor
        item.selectedKeyWndInactiveBackgroundColor = themeProvider.selectedKeyWndInactiveBackgroundColor
        item.selectedNotKeyWndBackgroundColor = themeProvider.selectedNotKeyWndBackgroundColor
        item.regularKeyWndBackgroundColor = themeProvider.regularKeyWndBackgroundColor
        item.regularKeyWndHoverBackgroundColor = themeProvider.regularKeyWndHoverBackgroundColor
        item.regularNotKeyWndBackgroundColor = themeProvider.regularNotKeyWndBackgroundColor
        item.separatorColor = themeProvider.separatorColor
        item.pictogramColor = themeProvider.pictogramColor
        item.titleFont = themeProvider.font
        item.titleColor = themeProvider.textColor
    }
    
}
