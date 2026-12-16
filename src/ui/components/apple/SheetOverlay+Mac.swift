#if os(macOS)
import AppKit

/// A sheet on macOS, drawn like AppKit's sheets: inside the window, over a
/// dimmed backdrop, sliding down from just below the title bar, with rounded
/// corners. Clicking the backdrop or pressing Esc closes it, unless
/// interactive dismissal is disabled.
///
/// With no detents (or a `.fitted` one), the sheet is as tall as its content,
/// up to the window's height, and resizes when the content changes. If the
/// content is a ScrollView, the height of what it scrolls is measured.
@MainActor final class SheetOverlay: NSView {
    static let duration = 0.25
    static let refitDuration = 0.15
    static let cornerRadius: CGFloat = 16
    /// Space above the panel and, when the panel is at its tallest, below it.
    /// Keeps the rounded corners clear of the title bar and the window edge.
    static let gap: CGFloat = 8
    /// Minimum sheet height, matching sheetSize.
    static let minimumHeight: CGFloat = 120

    /// The area below the title bar. It clips the panel so the panel slides
    /// out from under the title bar instead of over it.
    private final class Stage: NSView {
        override var isFlipped: Bool { true }
    }

    private let backdrop = NSView()
    private let stage = Stage()
    private let panel = NSView()
    private var content: NSView?
    /// The height the sheet wants: its detent's height or its content's.
    /// Capped only in panelFrame, so the sheet can grow again if the window
    /// gets taller.
    private var panelHeight: CGFloat = 0
    /// From .presentationMaxWidth. The panel is centered. Nil uses the window's width.
    private var panelMaxWidth: CGFloat?
    /// Whether to size the panel to its content instead of the given height.
    private let fitsContent: Bool
    private var isShown = false
    /// The scroll view whose document frame is watched for size changes.
    private weak var watched: NSView?
    nonisolated(unsafe) private var watcher: Any?
    private var isRefitQueued = false
    /// When the opening animation ends. A resize before then reuses that
    /// animation instead of starting a second one.
    private var presentEnds = Date.distantPast
    /// Asks the sheet's owner to close it.
    var onDismiss: () -> Void = {}
    /// Read when the backdrop is clicked or Esc is pressed.
    var isDismissable: () -> Bool = { true }

    override var isFlipped: Bool { true }

    /// `height` is the detent's height, or a first guess when `fitsContent` (it's measured again after layout).
    init(content: NSView, height: CGFloat, maxWidth: CGFloat? = nil, fitsContent: Bool = false) {
        self.fitsContent = fitsContent
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]
        wantsLayer = true
        backdrop.wantsLayer = true
        backdrop.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.4).cgColor
        backdrop.alphaValue = 0
        addSubview(backdrop)
        stage.wantsLayer = true
        stage.layer?.masksToBounds = true
        addSubview(stage)
        panel.wantsLayer = true
        panel.layer?.cornerRadius = Self.cornerRadius
        // Round all four corners, like AppKit sheets, since the panel sits just below the title bar.
        panel.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        panel.layer?.masksToBounds = true
        stage.addSubview(panel)
        panelHeight = height
        panelMaxWidth = maxWidth
        setContent(content)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        if let watcher { NotificationCenter.default.removeObserver(watcher) }
    }

    /// Shows `view` in the panel, in place of what was there.
    func setContent(_ view: NSView) {
        guard view !== content else { return }
        content?.removeFromSuperview()
        content = view
        view.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: panel.topAnchor),
            view.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: panel.trailingAnchor)
        ])
        if isShown { queueRefit() }
    }

    // MARK: Layout

    private var stageFrame: NSRect {
        let inset = min(window?.sheetTopInset ?? 0, bounds.height)
        return NSRect(x: 0, y: inset, width: bounds.width, height: bounds.height - inset)
    }

    /// Maximum panel height: the stage height minus the gaps above and below.
    private var tallest: CGFloat { max(0, stageFrame.height - Self.gap * 2) }

    /// The panel's frame in the stage. When shown, it sits one gap below the top.
    /// When hidden, it sits just above the stage, under the title bar.
    private func panelFrame(shown: Bool) -> NSRect {
        let area = stageFrame
        let height = min(panelHeight, tallest)
        let width = min(area.width, panelMaxWidth ?? area.width)
        return NSRect(x: ((area.width - width) / 2).rounded(), y: shown ? Self.gap : -height, width: width, height: height)
    }

    override func layout() {
        super.layout()
        backdrop.frame = bounds
        stage.frame = stageFrame
        panel.frame = panelFrame(shown: isShown)
    }

    // MARK: Fitting

    /// The outermost vertical scroll view in the content.
    private func scroll(in view: NSView) -> OmniScrollView? {
        var queue = [view]
        while !queue.isEmpty {
            let next = queue.removeFirst()
            if let scroll = next as? OmniScrollView, scroll.axis == .vertical { return scroll }
            queue += next.subviews
        }
        return nil
    }

    /// The content's height at the panel's width: the height of what the
    /// scroll view holds, plus anything around it (such as buttons below it).
    private func fittedHeight() -> CGFloat? {
        guard fitsContent, let content else { return nil }
        panel.layoutSubtreeIfNeeded()
        if let scroll = scroll(in: content), let document = scroll.documentView {
            let around = max(0, panel.bounds.height - scroll.frame.height)
            return around + document.frame.height
        }
        let width = content.widthAnchor.constraint(equalToConstant: panel.bounds.width)
        width.priority = .required
        width.isActive = true
        defer { width.isActive = false }
        return content.fittingSize.height
    }

    /// Watches the scroll view's document view, whose frame changes when the content does.
    private func watch() {
        guard fitsContent, let content else { return }
        let document = scroll(in: content)?.documentView
        guard document !== watched else { return }
        if let watcher { NotificationCenter.default.removeObserver(watcher) }
        watcher = nil
        watched = document
        guard let document else { return }
        document.postsFrameChangedNotifications = true
        watcher = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: document,
                                                         queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.queueRefit() }
        }
    }

    /// Schedules one refit on the next run loop turn, since frame changes arrive during layout.
    private func queueRefit() {
        guard fitsContent, !isRefitQueued else { return }
        isRefitQueued = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isRefitQueued = false
                self.refit()
            }
        }
    }

    /// Animates the panel to its content's current height. If the opening
    /// animation is still running, it finishes in the same time.
    private func refit() {
        guard isShown, superview != nil else { return }
        watch()
        guard let fitted = fittedHeight() else { return }
        let shownBefore = min(panelHeight, tallest)
        panelHeight = max(fitted, Self.minimumHeight)
        guard abs(min(panelHeight, tallest) - shownBefore) > 0.5 else { return }
        let remaining = presentEnds.timeIntervalSinceNow
        NSAnimationContext.runAnimationGroup { context in
            context.duration = remaining > 0.05 ? remaining : Self.refitDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().frame = panelFrame(shown: true)
        }
    }

    // MARK: Presenting

    /// Adds the overlay over `host`, sizes the panel to its content, and slides it down.
    func present(over host: NSView) {
        frame = host.bounds
        host.addSubview(self)
        layoutSubtreeIfNeeded()
        panel.frame = panelFrame(shown: false)
        if let fitted = fittedHeight() {
            panelHeight = max(fitted, Self.minimumHeight)
            panel.frame = panelFrame(shown: false)
            panel.layoutSubtreeIfNeeded()
        }
        isShown = true
        watch()
        presentEnds = Date().addingTimeInterval(Self.duration)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            backdrop.animator().alphaValue = 1
            panel.animator().frame = panelFrame(shown: true)
        }
        window?.makeFirstResponder(self)
    }

    /// Slides the panel back up and removes the overlay.
    func dismiss() {
        isShown = false
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.duration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            backdrop.animator().alphaValue = 0
            panel.animator().frame = panelFrame(shown: false)
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.removeFromSuperview() }
        })
    }

    // MARK: Events

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if !panel.convert(panel.bounds, to: self).contains(point), isDismissable() { onDismiss() }
    }

    /// Esc, from the overlay or any view in the panel.
    override func cancelOperation(_ sender: Any?) {
        if isDismissable() { onDismiss() }
    }

    /// Clicks on the backdrop stop here; the window under the sheet gets none.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        return super.hitTest(point) ?? self
    }
}

extension NSWindow {
    /// How far below the top of the content view a sheet must start to clear
    /// the title bar. With a transparent title bar, the app's taller
    /// TitleBarConfig.height (where the traffic lights sit) is used, because
    /// contentLayoutRect only knows about the system title bar.
    var sheetTopInset: CGFloat {
        guard let content = contentView else { return 0 }
        let system = max(0, content.bounds.height - contentLayoutRect.maxY)
        guard styleMask.contains(.fullSizeContentView),
              let custom = (self as? OmniWindow)?.customDragHeight else { return system }
        return max(system, CGFloat(custom))
    }
}
#endif
