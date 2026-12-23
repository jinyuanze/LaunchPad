import Foundation
import AppKit
import SwiftUI
import Combine
import QuartzCore

private typealias PreferencesState<Value> = SwiftUI.State<Value>

// MARK: - Preferences Tabs (Matched to LaunchOS 2.5.1 build 546: 5 top-toolbar tabs)

public enum PreferencesTab: Int, CaseIterable, Identifiable {
    case general = 0
    case interface = 1
    case apps = 2
    case advanced = 3
    case about = 4

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .general: return "通用"
        case .interface: return "界面"
        case .apps: return "应用"
        case .advanced: return "高级"
        case .about: return "关于"
        }
    }

    public var symbolName: String {
        switch self {
        case .general: return "gearshape"
        case .interface: return "macwindow"
        case .apps: return "square.grid.2x2"
        case .advanced: return "slider.horizontal.3"
        case .about: return "info.circle"
        }
    }
}

// MARK: - PreferencesWindowController
// Replicates LaunchOS 2.5.1 (546) PreferencesWindowController (`0x100054330`–`0x100054c7c`):
// NSPanel(.titled | .closable), hidden title, transparent titlebar, hidden min/zoom buttons,
// floating panel (hidesOnDeactivate = false), fixed width with animated per-tab height.

public final class PreferencesWindowController: NSWindowController, NSWindowDelegate {
    public static let shared = PreferencesWindowController()

    private let preferencesViewController: PreferencesViewController
    private var hasPositionedInitially = false

    private init() {
        let initialWidth: CGFloat = 430
        let initialHeight: CGFloat = 340
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: initialWidth, height: initialHeight),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.contentMinSize = NSSize(width: initialWidth, height: 0)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.identifier = NSUserInterfaceItemIdentifier("PreferencesWindow")
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = AuxiliaryWindowPolicy.collectionBehavior
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true

        let vc = PreferencesViewController(preferredWidth: initialWidth)
        self.preferencesViewController = vc
        panel.contentViewController = vc

        super.init(window: panel)
        panel.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func syncWindowLevel(launchpadVisible: Bool, launchpadLevel: NSWindow.Level) {
        guard let panel = window else { return }
        let targetLevel = AuxiliaryWindowPolicy.preferencesWindowLevel(
            launchpadVisible: launchpadVisible,
            launchpadLevel: launchpadLevel
        )
        if panel.level != targetLevel {
            panel.level = targetLevel
        }
    }

    public func showWindow(selecting tab: PreferencesTab? = nil) {
        if let tab {
            preferencesViewController.selectTab(tab, animated: false)
        } else {
            preferencesViewController.refreshCurrentTabHeight(animated: false)
        }

        let launchpad = LaunchpadWindowController.shared
        let launchpadVisible = launchpad.isVisible
        let launchpadLevel = launchpad.currentWindowLevel
        syncWindowLevel(launchpadVisible: launchpadVisible, launchpadLevel: launchpadLevel)

        if let panel = window {
            panel.collectionBehavior = AuxiliaryWindowPolicy.collectionBehavior
            let targetScreen = (launchpadVisible ? launchpad.panel?.screen : nil)
                ?? NSScreen.main
                ?? NSScreen.screens.first
            if let screen = targetScreen {
                let shouldReposition = !hasPositionedInitially
                    || (!panel.isVisible && !panel.frame.intersects(screen.visibleFrame))
                if shouldReposition {
                    let origin = AuxiliaryWindowPolicy.initialPreferencesOrigin(
                        windowSize: panel.frame.size,
                        referenceMaxHeight: 680,
                        visibleFrame: screen.visibleFrame
                    )
                    panel.setFrameOrigin(origin)
                    hasPositionedInitially = true
                }
            } else if !hasPositionedInitially {
                panel.center()
                hasPositionedInitially = true
            }

            if panel.isVisible && !panel.isOnActiveSpace {
                panel.orderOut(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            if launchpadVisible, let launchpadPanel = launchpad.panel, launchpadPanel.isVisible {
                panel.order(.above, relativeTo: launchpadPanel.windowNumber)
            }
        }
    }

    public func showWindow() {
        showWindow(selecting: nil)
    }

    public func windowWillClose(_ notification: Notification) {
        DispatchQueue.main.async {
            let launchpad = LaunchpadWindowController.shared
            guard launchpad.isVisible,
                  !launchpad.hasVisibleAuxiliaryWindow,
                  let launchpadPanel = launchpad.panel,
                  launchpadPanel.isVisible else { return }
            launchpadPanel.makeKeyAndOrderFront(nil)
        }
    }
}

private func presentPreferencesFilePanel(
    _ panel: NSSavePanel,
    completion: @escaping (NSApplication.ModalResponse, URL?) -> Void
) {
    if let hostWindow = PreferencesWindowController.shared.window, hostWindow.isVisible {
        panel.beginSheetModal(for: hostWindow) { response in
            completion(response, panel.url)
        }
    } else {
        let response = panel.runModal()
        completion(response, panel.url)
    }
}

// MARK: - PreferencesRootView & PreferencesContentClipView
// Flipped top-left coordinates keep the top toolbar & separator at y=0 / y=58 with 0.0pt drift
// while the window height expands/collapses downward and tab content slides underneath.

public final class PreferencesRootView: NSView {
    public override var acceptsFirstResponder: Bool { true }
    public override var isFlipped: Bool { true }
}

private final class PreferencesContentClipView: NSView {
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private final class PreferencesSeparatorView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        updateColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColor()
    }

    private func updateColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.separatorColor.cgColor
        }
    }
}

// MARK: - PreferencesToolbarButton (Replicates 24x24 template icon + 12pt label + 6pt rounded selection)

private final class PreferencesToolbarButton: NSButton {
    private let iconImageView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")

    var isSelectedTab: Bool = false {
        didSet { updateAppearanceColors() }
    }

    init(tab: PreferencesTab, target: AnyObject?, action: Selector?) {
        super.init(frame: .zero)
        self.title = ""
        self.bezelStyle = .toolbar
        self.isBordered = false
        if let buttonCell = self.cell as? NSButtonCell {
            buttonCell.highlightsBy = []
            buttonCell.showsStateBy = []
        }
        self.tag = tab.rawValue
        self.target = target
        self.action = action
        self.wantsLayer = true
        self.layer?.cornerRadius = 6
        self.translatesAutoresizingMaskIntoConstraints = false

        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 17, weight: .medium)
        let img = NSImage(systemSymbolName: tab.symbolName, accessibilityDescription: tab.title)?
            .withSymbolConfiguration(symbolConfig)
        img?.isTemplate = true
        iconImageView.image = img
        iconImageView.imageScaling = .scaleProportionallyDown
        iconImageView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.stringValue = tab.title
        titleLabel.font = .systemFont(ofSize: 12)
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [iconImageView, titleLabel])
        stack.orientation = .vertical
        stack.spacing = 2
        stack.alignment = .centerX
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            iconImageView.widthAnchor.constraint(equalToConstant: 24),
            iconImageView.heightAnchor.constraint(equalToConstant: 24),
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 48)
        ])

        updateAppearanceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    private func updateAppearanceColors() {
        let tintColor: NSColor = isSelectedTab ? .controlAccentColor : .secondaryLabelColor
        iconImageView.contentTintColor = tintColor
        titleLabel.textColor = tintColor

        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isSelectedTab
                ? NSColor.quaternarySystemFill.cgColor
                : NSColor.clear.cgColor
        }
    }
}

// MARK: - PreferencesViewController
// Replicates LaunchOS 2.5.1 (546) PreferencesViewController (`0x100050be8`–`0x100053b30`):
// 58pt stationary top toolbar + 1pt separator + clipped sliding content container + 0.24s top-anchored height animation.

private final class PreferencesViewController: NSViewController {
    private let preferredWidth: CGFloat
    private let toolbarHeight: CGFloat = 58
    private let separatorHeight: CGFloat = 1
    private let tabSwitchAnimationDuration: TimeInterval = 0.24
    private let incomingSlideDistance: CGFloat = 56
    private let outgoingSlideDistance: CGFloat = 32

    private let toolbarContainer = NSView()
    private let separatorView = PreferencesSeparatorView()
    private let contentClipContainer = PreferencesContentClipView()
    private var tabButtons: [PreferencesToolbarButton] = []
    private var tabControllers: [NSHostingController<AnyView>] = []
    private weak var activeContentView: NSView?
    private var selectedTabIndex: Int = 0
    private var hasMountedInitialTab = false
    private var transitionGeneration: UInt64 = 0
    private var cancellables: Set<AnyCancellable> = []

    init(preferredWidth: CGFloat) {
        self.preferredWidth = preferredWidth
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        self.view = PreferencesRootView(frame: NSRect(x: 0, y: 0, width: preferredWidth, height: 340))
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        setupToolbar()
        setupContentContainer()
        observeDynamicHeightTriggers()
        selectTab(.general, animated: false)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        refreshCurrentTabHeight(animated: false)
    }

    private func setupToolbar() {
        toolbarContainer.translatesAutoresizingMaskIntoConstraints = true
        toolbarContainer.autoresizingMask = [.width]
        toolbarContainer.frame = NSRect(x: 0, y: 0, width: preferredWidth, height: toolbarHeight)
        toolbarContainer.wantsLayer = true
        view.addSubview(toolbarContainer)

        separatorView.translatesAutoresizingMaskIntoConstraints = true
        separatorView.autoresizingMask = [.width]
        separatorView.frame = NSRect(x: 0, y: toolbarHeight, width: preferredWidth, height: separatorHeight)
        view.addSubview(separatorView)

        let buttonStack = NSStackView()
        buttonStack.orientation = .horizontal
        buttonStack.distribution = .fillEqually
        buttonStack.alignment = .centerY
        buttonStack.spacing = 6
        buttonStack.translatesAutoresizingMaskIntoConstraints = false
        toolbarContainer.addSubview(buttonStack)

        tabButtons = PreferencesTab.allCases.map { tab in
            let btn = PreferencesToolbarButton(tab: tab, target: self, action: #selector(tabButtonClicked(_:)))
            buttonStack.addArrangedSubview(btn)
            return btn
        }

        NSLayoutConstraint.activate([
            buttonStack.leadingAnchor.constraint(equalTo: toolbarContainer.leadingAnchor, constant: 16),
            buttonStack.trailingAnchor.constraint(equalTo: toolbarContainer.trailingAnchor, constant: -16),
            buttonStack.bottomAnchor.constraint(equalTo: toolbarContainer.bottomAnchor, constant: -8)
        ])
    }

    private func setupContentContainer() {
        let topOffset = toolbarHeight + separatorHeight
        contentClipContainer.translatesAutoresizingMaskIntoConstraints = true
        contentClipContainer.autoresizingMask = [.width, .height]
        contentClipContainer.frame = NSRect(
            x: 0,
            y: topOffset,
            width: preferredWidth,
            height: max(0, view.bounds.height - topOffset)
        )
        view.addSubview(contentClipContainer)

        let requestResize: () -> Void = { [weak self] in
            DispatchQueue.main.async {
                self?.refreshCurrentTabHeight(animated: true)
            }
        }

        let controllers: [NSHostingController<AnyView>] = [
            makeHostingController(GeneralTabView()),
            makeHostingController(InterfaceTabView(onHeightRelevantChange: requestResize)),
            makeHostingController(AppsTabView(onHeightRelevantChange: requestResize)),
            makeHostingController(AdvancedTabView(onHeightRelevantChange: requestResize)),
            makeHostingController(AboutTabView())
        ]
        self.tabControllers = controllers

        for controller in controllers {
            addChild(controller)
        }
    }

    private func makeHostingController<Content: View>(_ rootView: Content) -> NSHostingController<AnyView> {
        let wrapped = AnyView(
            rootView
                .frame(width: preferredWidth)
        )
        let hc = NSHostingController(rootView: wrapped)
        if #available(macOS 13.0, *) {
            // Keep sizingOptions empty so NSHostingView never snaps window.frame via Auto Layout.
            hc.sizingOptions = []
        }
        hc.view.wantsLayer = true
        hc.view.translatesAutoresizingMaskIntoConstraints = true
        return hc
    }

    private func observeDynamicHeightTriggers() {
        let state = AppState.shared
        Publishers.MergeMany(
            state.$displayMode.map { _ in () }.eraseToAnyPublisher(),
            state.$backgroundType.map { _ in () }.eraseToAnyPublisher(),
            state.$sortBy.map { _ in () }.eraseToAnyPublisher()
        )
        .dropFirst(3)
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in
            self?.refreshCurrentTabHeight(animated: true)
        }
        .store(in: &cancellables)
    }

    @objc private func tabButtonClicked(_ sender: NSButton) {
        guard let tab = PreferencesTab(rawValue: sender.tag) else { return }
        selectTab(tab, animated: true)
    }

    func selectTab(_ tab: PreferencesTab, animated: Bool) {
        let newIndex = tab.rawValue
        guard newIndex >= 0, newIndex < tabControllers.count else { return }

        let oldIndex = selectedTabIndex
        let outgoingView = activeContentView
        let incomingController = tabControllers[newIndex]
        let incomingView = incomingController.view

        if hasMountedInitialTab && oldIndex == newIndex && outgoingView === incomingView {
            refreshCurrentTabHeight(animated: animated)
            return
        }

        selectedTabIndex = newIndex
        hasMountedInitialTab = true
        for (idx, button) in tabButtons.enumerated() {
            button.isSelectedTab = (idx == selectedTabIndex)
        }

        transitionGeneration &+= 1
        let capturedGen = transitionGeneration

        // Drop any stale transitioning views from an interrupted previous click.
        for subview in contentClipContainer.subviews where subview !== outgoingView && subview !== incomingView {
            resetTransitionState(for: subview)
            subview.removeFromSuperview()
        }

        let direction = AuxiliaryWindowPolicy.tabSlideDirection(from: oldIndex, to: newIndex)
        let shouldAnimate = animated && outgoingView != nil && outgoingView !== incomingView && direction != 0 && view.window != nil

        // Measure target height without altering window.frame.
        let targetContentHeight = measuredTargetContentHeight(for: incomingController)

        if !shouldAnimate {
            if let outgoingView, outgoingView !== incomingView {
                resetTransitionState(for: outgoingView)
                outgoingView.removeFromSuperview()
            }
            resetTransitionState(for: incomingView)
            incomingView.frame = NSRect(x: 0, y: 0, width: preferredWidth, height: max(contentClipContainer.bounds.height, targetContentHeight))
            incomingView.autoresizingMask = [.width, .height]
            if incomingView.superview !== contentClipContainer {
                contentClipContainer.addSubview(incomingView)
            }
            activeContentView = incomingView
            applyWindowHeight(targetContentHeight: targetContentHeight, animated: false, generation: capturedGen, completion: nil)
            incomingView.frame = contentClipContainer.bounds
            return
        }

        guard let outgoingView else { return }

        // Pin both outgoing & incoming views to top of the clipped container at fixed heights
        // so neither view squishes vertically while the window bottom edge animates.
        let outgoingHeight = max(outgoingView.frame.height, contentClipContainer.bounds.height)
        outgoingView.autoresizingMask = [.width]
        outgoingView.frame = NSRect(x: 0, y: 0, width: preferredWidth, height: outgoingHeight)

        resetTransitionState(for: incomingView)
        incomingView.autoresizingMask = [.width]
        incomingView.frame = NSRect(x: 0, y: 0, width: preferredWidth, height: targetContentHeight)
        if incomingView.superview !== contentClipContainer {
            contentClipContainer.addSubview(incomingView, positioned: .above, relativeTo: outgoingView)
        }
        incomingView.layoutSubtreeIfNeeded()
        activeContentView = incomingView

        let timing = CAMediaTimingFunction(name: .easeInEaseOut)
        let duration = tabSwitchAnimationDuration

        let incomingStartTransform = CATransform3DMakeTranslation(direction * incomingSlideDistance, 0, 0)
        let outgoingEndTransform = CATransform3DMakeTranslation(-direction * outgoingSlideDistance, 0, 0)

        // Animate layer transform & opacity on GPU while window height resizes downward from its fixed top edge.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let inLayer = incomingView.layer {
            inLayer.removeAllAnimations()
            inLayer.transform = CATransform3DIdentity
            inLayer.opacity = 1.0

            let slideIn = CABasicAnimation(keyPath: "transform")
            slideIn.fromValue = NSValue(caTransform3D: incomingStartTransform)
            slideIn.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            slideIn.duration = duration
            slideIn.timingFunction = timing
            inLayer.add(slideIn, forKey: "tabSlideInTransform")

            let fadeIn = CABasicAnimation(keyPath: "opacity")
            fadeIn.fromValue = 0.0
            fadeIn.toValue = 1.0
            fadeIn.duration = duration * 0.85
            fadeIn.timingFunction = timing
            inLayer.add(fadeIn, forKey: "tabSlideInOpacity")
        }
        if let outLayer = outgoingView.layer {
            outLayer.removeAllAnimations()
            outLayer.transform = outgoingEndTransform
            outLayer.opacity = 0.0

            let slideOut = CABasicAnimation(keyPath: "transform")
            slideOut.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
            slideOut.toValue = NSValue(caTransform3D: outgoingEndTransform)
            slideOut.duration = duration
            slideOut.timingFunction = timing
            outLayer.add(slideOut, forKey: "tabSlideOutTransform")

            let fadeOut = CABasicAnimation(keyPath: "opacity")
            fadeOut.fromValue = 1.0
            fadeOut.toValue = 0.0
            fadeOut.duration = duration * 0.75
            fadeOut.timingFunction = timing
            outLayer.add(fadeOut, forKey: "tabSlideOutOpacity")
        }
        CATransaction.commit()

        let finalizeTransition: () -> Void = { [weak self, weak outgoingView, weak incomingView] in
            guard let self, self.transitionGeneration == capturedGen else { return }
            if let outgoingView, outgoingView !== incomingView {
                self.resetTransitionState(for: outgoingView)
                outgoingView.removeFromSuperview()
            }
            if let incomingView {
                self.resetTransitionState(for: incomingView)
                incomingView.frame = self.contentClipContainer.bounds
                incomingView.autoresizingMask = [.width, .height]
            }
        }

        let didAnimateWindow = applyWindowHeight(
            targetContentHeight: targetContentHeight,
            animated: true,
            generation: capturedGen,
            completion: finalizeTransition
        )
        if !didAnimateWindow {
            DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.01, execute: finalizeTransition)
        }
    }

    func refreshCurrentTabHeight(animated: Bool) {
        guard selectedTabIndex >= 0, selectedTabIndex < tabControllers.count else { return }
        guard view.window != nil else { return }

        let activeVC = tabControllers[selectedTabIndex]
        let targetContentHeight = measuredTargetContentHeight(for: activeVC)
        transitionGeneration &+= 1
        let capturedGen = transitionGeneration

        if let activeView = activeContentView {
            activeView.autoresizingMask = [.width]
            activeView.frame = NSRect(x: 0, y: 0, width: preferredWidth, height: max(activeView.frame.height, targetContentHeight))
        }

        let restoreMask: () -> Void = { [weak self] in
            guard let self, self.transitionGeneration == capturedGen else { return }
            if let activeView = self.activeContentView {
                activeView.frame = self.contentClipContainer.bounds
                activeView.autoresizingMask = [.width, .height]
            }
        }

        let didAnimate = applyWindowHeight(
            targetContentHeight: targetContentHeight,
            animated: animated,
            generation: capturedGen,
            completion: restoreMask
        )
        if !didAnimate {
            restoreMask()
        }
    }

    private func resetTransitionState(for targetView: NSView) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        targetView.layer?.removeAllAnimations()
        targetView.layer?.transform = CATransform3DIdentity
        targetView.layer?.opacity = 1.0
        targetView.alphaValue = 1.0
        CATransaction.commit()
    }

    private func findScrollView(in root: NSView) -> NSScrollView? {
        if let sv = root as? NSScrollView { return sv }
        for sub in root.subviews {
            if let found = findScrollView(in: sub) { return found }
        }
        return nil
    }

    private func measuredTargetContentHeight(for controller: NSHostingController<AnyView>) -> CGFloat {
        let hostView = controller.view
        let wasAttached = (hostView.superview != nil)
        let savedFrame = hostView.frame

        if !wasAttached {
            hostView.frame = NSRect(x: 0, y: 0, width: preferredWidth, height: max(320, contentClipContainer.bounds.height))
            hostView.alphaValue = 0.0
            contentClipContainer.addSubview(hostView)
        }

        var measured: CGFloat = 0
        if #available(macOS 13.0, *) {
            controller.sizingOptions = [.intrinsicContentSize]
            hostView.layoutSubtreeIfNeeded()
            measured = hostView.fittingSize.height
            controller.sizingOptions = []
        } else {
            hostView.layoutSubtreeIfNeeded()
            measured = hostView.fittingSize.height
        }

        if measured <= 40, let docHeight = findScrollView(in: hostView)?.documentView?.frame.height, docHeight > 40 {
            measured = docHeight
        }

        if !wasAttached {
            hostView.removeFromSuperview()
            hostView.alphaValue = 1.0
            hostView.frame = savedFrame
        }

        let fallbackHeight: CGFloat = 320
        let screenVisibleHeight = (view.window?.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.height ?? 800
        let screenMax = screenVisibleHeight - 140
        let maxContentHeight = max(340, min(620, screenMax - toolbarHeight - separatorHeight))
        return min(maxContentHeight, max(200, measured > 40 ? measured : fallbackHeight))
    }

    @discardableResult
    private func applyWindowHeight(
        targetContentHeight: CGFloat,
        animated: Bool,
        generation: UInt64,
        completion: (() -> Void)?
    ) -> Bool {
        guard let window = view.window else { return false }

        let currentFrame = window.frame
        let currentContentRect = window.contentRect(forFrameRect: currentFrame)
        let titlebarHeight = currentFrame.height - currentContentRect.height
        let chromeHeight = titlebarHeight + toolbarHeight + separatorHeight

        let newFrame = AuxiliaryWindowPolicy.topAnchoredFrame(
            currentFrame: currentFrame,
            targetWidth: preferredWidth,
            targetContentHeight: targetContentHeight,
            chromeHeight: chromeHeight,
            visibleFrame: window.screen?.visibleFrame,
            minContentHeight: 200
        )

        if abs(newFrame.height - currentFrame.height) < 0.5 && abs(newFrame.width - currentFrame.width) < 0.5 {
            return false
        }

        if animated {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = tabSwitchAnimationDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                context.allowsImplicitAnimation = false
                window.animator().setFrame(newFrame, display: true)
            }, completionHandler: { [weak self] in
                guard let self, self.transitionGeneration == generation else { return }
                completion?()
            })
            return true
        } else {
            window.setFrame(newFrame, display: true)
            completion?()
            return false
        }
    }
}

// MARK: - Shared Reusable Preferences Components (Replicates SettingsCell & DisplayMode cards)

private struct SettingsCell<Content: View>: View {
    let title: String
    let subtitle: String?
    let content: () -> Content

    init(_ title: String, subtitle: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content
    }

    var body: some View {
        LabeledContent {
            content()
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

private struct PreferencesStatusBanner: View {
    let message: String
    let isError: Bool
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(isError ? .orange : .green)
            Text(message)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill((isError ? Color.orange : Color.green).opacity(0.12))
        )
    }
}

private struct DisplayModeOptionCard: View {
    let mode: DisplayMode
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 7) {
                previewArtwork
                    .frame(height: 82)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(
                                isSelected ? Color.accentColor : Color(nsColor: .separatorColor),
                                lineWidth: isSelected ? 2 : 1
                            )
                    )
                    .shadow(color: Color.black.opacity(isSelected ? 0.14 : 0.06), radius: 3, y: 1)

                Text(mode == .fullScreen ? "全屏" : "窗口")
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var previewArtwork: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.22, green: 0.34, blue: 0.62),
                    Color(red: 0.43, green: 0.30, blue: 0.58),
                    Color(red: 0.16, green: 0.20, blue: 0.36)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            if mode == .fullScreen {
                VStack(spacing: 5) {
                    Capsule()
                        .fill(Color.white.opacity(0.28))
                        .frame(width: 48, height: 6)
                        .padding(.top, 8)
                    miniIconGrid(columns: 5, rows: 3, iconSize: 10, spacing: 6)
                    HStack(spacing: 3) {
                        Circle().fill(Color.white.opacity(0.9)).frame(width: 3.5, height: 3.5)
                        Circle().fill(Color.white.opacity(0.35)).frame(width: 3.5, height: 3.5)
                    }
                    .padding(.bottom, 6)
                }
            } else {
                VStack(spacing: 4) {
                    Capsule()
                        .fill(Color.white.opacity(0.26))
                        .frame(width: 40, height: 5)
                    miniIconGrid(columns: 4, rows: 2, iconSize: 9, spacing: 5)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(.ultraThinMaterial)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.35), lineWidth: 0.75)
                        )
                )
                .shadow(color: .black.opacity(0.28), radius: 5, y: 2)
            }
        }
    }

    private func miniIconGrid(columns: Int, rows: Int, iconSize: CGFloat, spacing: CGFloat) -> some View {
        let palette: [Color] = [
            .blue, .orange, .green, .pink, .purple,
            .cyan, .red, .yellow, .mint, .indigo
        ]
        return VStack(spacing: spacing) {
            ForEach(0..<rows, id: \.self) { row in
                HStack(spacing: spacing) {
                    ForEach(0..<columns, id: \.self) { col in
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(palette[(row * columns + col) % palette.count].opacity(0.92))
                            .frame(width: iconSize, height: iconSize)
                    }
                }
            }
        }
    }
}

// MARK: - Tab 0: GeneralTabView (Replicates LaunchOS 2.5.1 GeneralTabView)

private struct GeneralTabView: View {
    @ObservedObject private var state = AppState.shared

    var body: some View {
        Form {
            Section {
                Toggle("开机自启动", isOn: $state.startAtLogin)
            }

            Section("快捷键") {
                Toggle("系统 F4 键与全局快捷键 (⌥ + Space)", isOn: $state.enableF4Shortcut)
                    .onChange(of: state.enableF4Shortcut) { _, _ in
                        InputEventMonitor.shared.reregisterHotKey()
                    }

                Picker("触控板", selection: $state.trackpadGesture) {
                    ForEach(TrackpadGestureType.allCases) { gesture in
                        Text(gesture.title).tag(gesture)
                    }
                }

                Picker("触发角", selection: $state.hotCorner) {
                    ForEach(HotCornerPosition.allCases) { pos in
                        Text(pos.title).tag(pos)
                    }
                }

                Toggle("按住 Option 卸载应用", isOn: $state.enableOptionUninstallMode)
            }

            Section("外观") {
                Toggle("菜单栏图标", isOn: $state.showMenubarIcon)
                    .onChange(of: state.showMenubarIcon) { _, _ in
                        MenuBarManager.shared.updateStatusItemVisibility()
                    }

                SettingsCell("在程序坞显示图标", subtitle: "将 LaunchPad 保留在程序坞中，以便快速启动") {
                    Toggle("", isOn: $state.showDockIcon)
                        .labelsHidden()
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(false)
    }
}

// MARK: - Tab 1: InterfaceTabView (Replicates LaunchOS 2.5.1 InterfaceTabView)

private struct InterfaceTabView: View {
    @ObservedObject private var state = AppState.shared
    var onHeightRelevantChange: () -> Void

    var body: some View {
        Form {
            Section("显示模式") {
                HStack(spacing: 12) {
                    DisplayModeOptionCard(
                        mode: .fullScreen,
                        isSelected: state.displayMode == .fullScreen
                    ) {
                        state.displayMode = .fullScreen
                        LaunchpadWindowController.shared.reconfigureWindowMode()
                        onHeightRelevantChange()
                    }
                    DisplayModeOptionCard(
                        mode: .window,
                        isSelected: state.displayMode == .window
                    ) {
                        state.displayMode = .window
                        LaunchpadWindowController.shared.reconfigureWindowMode()
                        onHeightRelevantChange()
                    }
                }
                .padding(.vertical, 2)

                if state.displayMode == .fullScreen {
                    Toggle("隐藏程序坞", isOn: $state.hideDock)
                        .onChange(of: state.hideDock) { _, _ in
                            LaunchpadWindowController.shared.reconfigureWindowMode()
                        }
                }
            }

            if state.displayMode == .fullScreen {
                Section("背景") {
                    Picker("类型", selection: $state.backgroundType) {
                        ForEach(BackgroundStyleType.allCases) { bg in
                            Text(bg.title).tag(bg)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: state.backgroundType) { _, _ in
                        onHeightRelevantChange()
                    }

                    if state.backgroundType == .wallpaper {
                        LabeledContent("模糊壁纸") {
                            HStack(spacing: 8) {
                                Slider(
                                    value: Binding<Double>(
                                        get: { Double(state.wallpaperBlurRadius) },
                                        set: { state.setWallpaperBlurRadiusFromPreferences(Int($0.rounded())) }
                                    ),
                                    in: 0...40,
                                    step: 10
                                )
                                .frame(width: 150)
                                Text(state.wallpaperBlurRadius == 0 ? "关" : "\(state.wallpaperBlurRadius)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                    .frame(width: 24, alignment: .trailing)
                            }
                        }
                    } else {
                        LabeledContent("玻璃材质") {
                            HStack(spacing: 8) {
                                Slider(
                                    value: Binding<Double>(
                                        get: { Double(state.glassMaterial.storageIndex) },
                                        set: { state.glassMaterial = GlassMaterialLevel(clampingIndex: Int($0.rounded())) }
                                    ),
                                    in: 0...4,
                                    step: 1
                                )
                                .frame(width: 150)
                                Text("\(state.glassMaterial.storageIndex + 1)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                    .frame(width: 24, alignment: .trailing)
                            }
                        }
                    }
                }
            }

            Section("布局") {
                Picker("浏览样式", selection: $state.browsingStyle) {
                    ForEach(BrowsingStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                .pickerStyle(.segmented)

                Picker("网格布局", selection: $state.iconGrid) {
                    ForEach(IconGridPreset.allCases) { preset in
                        Text(preset.title).tag(preset)
                    }
                }

                LabeledContent("自定义行列") {
                    HStack(spacing: 10) {
                        HStack(spacing: 4) {
                            Text("\(state.columnsPerPage) 列")
                                .font(.callout)
                                .monospacedDigit()
                                .frame(width: 34, alignment: .trailing)
                            Stepper("", value: $state.columnsPerPage, in: 4...12)
                                .labelsHidden()
                        }
                        HStack(spacing: 4) {
                            Text("\(state.rowsPerPage) 行")
                                .font(.callout)
                                .monospacedDigit()
                                .frame(width: 34, alignment: .trailing)
                            Stepper("", value: $state.rowsPerPage, in: 3...9)
                                .labelsHidden()
                        }
                    }
                }

                Picker("排序方式", selection: $state.sortBy) {
                    ForEach(SortByOption.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .onChange(of: state.sortBy) { _, _ in
                    onHeightRelevantChange()
                }

                if state.sortBy != .custom {
                    Picker("顺序", selection: $state.sortOrder) {
                        ForEach(SortOrderOption.allCases) { order in
                            Text(order.title).tag(order)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Toggle("隐藏名称", isOn: $state.hideNames)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(false)
    }
}

// MARK: - Tab 2: AppsTabView (Replicates LaunchOS 2.5.1 AppsTabView)

private struct AppsTabView: View {
    @ObservedObject private var state = AppState.shared
    @ObservedObject private var appManager = ApplicationManager.shared
    @PreferencesState private var statusMessage: String? = nil
    var onHeightRelevantChange: () -> Void

    var body: some View {
        Form {
            if let message = statusMessage {
                Section {
                    PreferencesStatusBanner(message: message, isError: false) {
                        statusMessage = nil
                        onHeightRelevantChange()
                    }
                }
            }

            Section {
                ForEach(appManager.sources) { source in
                    HStack(spacing: 8) {
                        Toggle("", isOn: Binding(
                            get: { source.enabled },
                            set: { appManager.toggleSource(source, enabled: $0) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.checkbox)

                        Image(systemName: "folder.fill")
                            .foregroundStyle(Color.accentColor)
                            .font(.system(size: 14))

                        VStack(alignment: .leading, spacing: 1) {
                            Text((source.path as NSString).lastPathComponent)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            Text(source.path)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }

                        Spacer(minLength: 4)

                        if !source.isCustom {
                            Text("默认路径")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    Capsule().fill(Color.secondary.opacity(0.14))
                                )
                        } else {
                            Button(role: .destructive) {
                                appManager.removeCustomSourceDirectory(source)
                                onHeightRelevantChange()
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 1)
                }

                HStack {
                    Button {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.allowsMultipleSelection = false
                        presentPreferencesFilePanel(panel) { response, url in
                            guard response == .OK, let url else { return }
                            appManager.addCustomSourceDirectory(url)
                            onHeightRelevantChange()
                        }
                    } label: {
                        Label("添加目录…", systemImage: "plus")
                    }

                    Spacer()

                    Button("重新扫描") {
                        appManager.scanApplications()
                        statusMessage = "已完成所有目录的应用重新扫描。"
                        onHeightRelevantChange()
                    }
                }
            } header: {
                Text("应用来源")
            }

            Section {
                Toggle("在搜索结果中显示已隐藏的应用", isOn: $state.showHiddenAppsInSearch)

                if appManager.hiddenApps.isEmpty {
                    HStack {
                        Spacer()
                        Text("右键点击应用即可隐藏")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 8)
                        Spacer()
                    }
                } else {
                    ForEach(appManager.hiddenApps) { app in
                        HStack(spacing: 8) {
                            Image(nsImage: AppIconRepository.shared.icon(for: app))
                                .resizable()
                                .frame(width: 22, height: 22)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(app.displayName)
                                    .font(.callout)
                                    .lineLimit(1)
                                Text(app.url.path)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 4)
                            Button {
                                appManager.unhideApp(app)
                                onHeightRelevantChange()
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("取消隐藏")
                        }
                    }
                }
            } header: {
                Text("已隐藏的应用 (\(appManager.hiddenApps.count))")
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(false)
    }
}

// MARK: - Tab 3: AdvancedTabView (Replicates LaunchOS 2.5.1 AdvancedTabView)

private struct AdvancedTabView: View {
    @ObservedObject private var state = AppState.shared
    @ObservedObject private var appManager = ApplicationManager.shared
    @PreferencesState private var statusMessage: String? = nil
    @PreferencesState private var statusIsError = false
    var onHeightRelevantChange: () -> Void

    var body: some View {
        Form {
            if let message = statusMessage {
                Section {
                    PreferencesStatusBanner(message: message, isError: statusIsError) {
                        statusMessage = nil
                        onHeightRelevantChange()
                    }
                }
            }

            Section("行为") {
                Picker("启动台显示在", selection: $state.showOn) {
                    ForEach(ShowOnScreenMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }

                SettingsCell(
                    "返回主页",
                    subtitle: "重新打开启动台时返回第一页或停留在上次位置"
                ) {
                    Picker("", selection: $state.returnToHome) {
                        ForEach(ReturnToHomeDelay.allCases) { delay in
                            Text(delay.title).tag(delay)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 145)
                }
            }

            Section("布局数据") {
                SettingsCell(
                    "整理布局",
                    subtitle: "根据选定规则一键重排所有应用与文件夹"
                ) {
                    Button("自定义规则…") {
                        ReorganizeLayoutWindowController.shared.showWindow()
                    }
                }

                SettingsCell(
                    "恢复启动台布局",
                    subtitle: "从原版 LaunchOS 或系统启动台导入布局"
                ) {
                    if appManager.isImporting {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Button("取消") {
                                appManager.cancelImport()
                            }
                        }
                    } else {
                        Menu("导入") {
                            Button("从原版 LaunchOS 数据库导入") {
                                statusIsError = false
                                statusMessage = "正在读取原版数据库…"
                                onHeightRelevantChange()
                                appManager.importFromExistingLaunchOSDatabaseIfAvailable { result in
                                    switch result {
                                    case .success(let (apps, folders)):
                                        statusIsError = false
                                        statusMessage = "已导入 \(apps) 个应用与 \(folders) 个文件夹；保留当前应用来源与设置。"
                                    case .failure(let error):
                                        statusIsError = true
                                        statusMessage = "导入失败：\(error.localizedDescription)"
                                    }
                                    onHeightRelevantChange()
                                }
                            }
                            Button("从系统启动台导入") {
                                statusIsError = false
                                statusMessage = "正在扫描并读取系统布局…"
                                onHeightRelevantChange()
                                appManager.importSystemLaunchpadData { result in
                                    switch result {
                                    case .success(let (apps, folders)):
                                        statusIsError = false
                                        statusMessage = "已导入 \(apps) 个应用与 \(folders) 个文件夹。"
                                    case .failure(let error):
                                        statusIsError = true
                                        statusMessage = "导入失败：\(error.localizedDescription)"
                                    }
                                    onHeightRelevantChange()
                                }
                            }
                        }
                        .fixedSize()
                    }
                }

                SettingsCell(
                    "布局数据备份",
                    subtitle: "导出或导入 .launchos 布局文件以备份或迁移"
                ) {
                    HStack(spacing: 6) {
                        Button("导出…") {
                            let panel = NSSavePanel()
                            panel.nameFieldStringValue = "LaunchOS-Backup.launchos"
                            presentPreferencesFilePanel(panel) { response, url in
                                guard response == .OK, let url else { return }
                                do {
                                    try appManager.exportBackup(to: url)
                                    statusIsError = false
                                    statusMessage = "已导出备份至 \(url.lastPathComponent)"
                                } catch {
                                    statusIsError = true
                                    statusMessage = "导出失败：\(error.localizedDescription)"
                                }
                                onHeightRelevantChange()
                            }
                        }

                        Button("导入…") {
                            let panel = NSOpenPanel()
                            panel.canChooseFiles = true
                            panel.canChooseDirectories = false
                            presentPreferencesFilePanel(panel) { response, url in
                                guard response == .OK, let url else { return }
                                do {
                                    try appManager.importBackup(from: url)
                                    statusIsError = false
                                    statusMessage = "已从 \(url.lastPathComponent) 恢复布局。"
                                } catch {
                                    statusIsError = true
                                    statusMessage = "恢复失败：\(error.localizedDescription)"
                                }
                                onHeightRelevantChange()
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(false)
    }
}

// MARK: - Tab 4: AboutTabView (Replicates LaunchOS 2.5.1 AboutTabView centered header + grouped details)

private struct AboutTabView: View {
    var body: some View {
        Form {
            Section {
                VStack(spacing: 8) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 68, height: 68)

                    Text("LaunchPad")
                        .font(.title2.bold())

                    Text("版本 1.4.2 (Build 51)")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Text("找回熟悉的 Launchpad，找回你的操作习惯")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }

            Section("核心特性") {
                aboutRow("分页与滚动双模式浏览", systemImage: "rectangle.grid.3x2")
                aboutRow("全屏壁纸模糊与悬浮窗口模式", systemImage: "macwindow.on.rectangle")
                aboutRow("拼音/首字母检索、多选归组与卸载", systemImage: "magnifyingglass")
                aboutRow("兼容 .launchos 布局备份与数据模型", systemImage: "externaldrive")
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(false)
    }

    private func aboutRow(_ text: String, systemImage: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .foregroundStyle(Color.accentColor)
                .frame(width: 18)
            Text(text)
                .font(.callout)
        }
    }
}

// MARK: - ReorganizeLayoutWindowController (Polished to match native grouped Form style)

public final class ReorganizeLayoutWindowController: NSWindowController, NSWindowDelegate {
    public static let shared = ReorganizeLayoutWindowController()

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "整理布局"
        window.identifier = NSUserInterfaceItemIdentifier("ReorganizeLayoutWindow")
        window.isReleasedWhenClosed = false
        window.collectionBehavior = AuxiliaryWindowPolicy.collectionBehavior
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.center()
        super.init(window: window)
        window.delegate = self
        window.contentView = NSHostingView(rootView: ReorganizeLayoutView(onClose: { [weak self] in
            self?.window?.close()
        }))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func syncWindowLevel(
        launchpadVisible: Bool,
        launchpadLevel: NSWindow.Level,
        preferencesVisible: Bool,
        preferencesLevel: NSWindow.Level
    ) {
        guard let window else { return }
        let targetLevel = AuxiliaryWindowPolicy.reorganizeWindowLevel(
            launchpadVisible: launchpadVisible,
            launchpadLevel: launchpadLevel,
            preferencesVisible: preferencesVisible,
            preferencesLevel: preferencesLevel
        )
        if window.level != targetLevel {
            window.level = targetLevel
        }
    }

    public func showWindow() {
        let launchpad = LaunchpadWindowController.shared
        let launchpadVisible = launchpad.isVisible
        let prefsWindow = PreferencesWindowController.shared.window
        let prefsVisible = prefsWindow?.isVisible ?? false
        syncWindowLevel(
            launchpadVisible: launchpadVisible,
            launchpadLevel: launchpad.currentWindowLevel,
            preferencesVisible: prefsVisible,
            preferencesLevel: prefsWindow?.level ?? .floating
        )

        if let window {
            window.collectionBehavior = AuxiliaryWindowPolicy.collectionBehavior
            let targetScreen = (prefsVisible ? prefsWindow?.screen : nil)
                ?? (launchpadVisible ? launchpad.panel?.screen : nil)
                ?? NSScreen.main
                ?? NSScreen.screens.first
            if let screen = targetScreen {
                let origin = AuxiliaryWindowPolicy.centeredOrigin(
                    windowSize: window.frame.size,
                    visibleFrame: screen.visibleFrame
                )
                window.setFrameOrigin(origin)
            } else {
                window.center()
            }
            if window.isVisible && !window.isOnActiveSpace {
                window.orderOut(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }

    public func windowWillClose(_ notification: Notification) {
        DispatchQueue.main.async {
            if let prefsWindow = PreferencesWindowController.shared.window, prefsWindow.isVisible {
                prefsWindow.makeKeyAndOrderFront(nil)
                return
            }
            let launchpad = LaunchpadWindowController.shared
            guard launchpad.isVisible,
                  !launchpad.hasVisibleAuxiliaryWindow,
                  let launchpadPanel = launchpad.panel,
                  launchpadPanel.isVisible else { return }
            launchpadPanel.makeKeyAndOrderFront(nil)
        }
    }
}

public struct ReorganizeLayoutView: View {
    @PreferencesState private var rules = ReorganizeRules()
    var onClose: () -> Void

    public var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("排序规则") {
                    Picker("整理范围", selection: $rules.pageScope) {
                        ForEach(ReorganizePageScope.allCases) { scope in
                            Text(scope.title).tag(scope)
                        }
                    }
                    .pickerStyle(.segmented)

                    Picker("排序依据", selection: $rules.sortMethod) {
                        ForEach(ReorganizeSortMethod.allCases) { opt in
                            Text(opt.title).tag(opt)
                        }
                    }

                    Picker("排序方向", selection: $rules.sortDirection) {
                        ForEach(SortOrderOption.allCases) { order in
                            Text(order.title).tag(order)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section("分组与文件夹策略") {
                    Picker("文件夹位置", selection: $rules.folderPlacement) {
                        ForEach(ReorganizeFolderPlacement.allCases) { fp in
                            Text(fp.title).tag(fp)
                        }
                    }

                    Picker("Apple 应用位置", selection: $rules.appleAppPlacement) {
                        ForEach(ReorganizeApplePlacement.allCases) { ap in
                            Text(ap.title).tag(ap)
                        }
                    }

                    Toggle("同时排序文件夹内应用", isOn: $rules.sortsFolderContents)
                    Toggle("整理空位", isOn: $rules.fillsEmptySlots)
                    Toggle("取消所有分组", isOn: $rules.removesAllFolders)
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Button("取消") {
                    onClose()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("立即应用整理") {
                    ApplicationManager.shared.reorganizeLayout(with: rules)
                    onClose()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(width: 460, height: 480)
    }
}
