import Cocoa
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// Custom NSWindow for AMORA's Dynamic Island. Standard borderless windows
/// have `canBecomeKey = false` and `canBecomeMain = false` by default in AppKit,
/// which prevents child text fields (such as the Workspace AI search bar)
/// from gaining focus, displaying a cursor, or accepting keyboard input.
/// When expanded or transitioning, this window enables key and main status.
@MainActor
final class DynamicIslandWindow: NSWindow {
    override var canBecomeKey: Bool {
        IslandModel.shared.isExpanded || IslandModel.shared.targetState != .collapsed
    }

    override var canBecomeMain: Bool {
        IslandModel.shared.isExpanded || IslandModel.shared.targetState != .collapsed
    }
}

/// Custom NSHostingView that performs strict hit-testing against the dynamic island's
/// current visible silhouette, allowing mouse events outside the silhouette to pass
/// through to windows beneath.
///
/// Coordinate-system note: `hitTest(_:)` always receives its point in the **superview's**
/// coordinate system. The superview of NSHostingView is NSNextStepFrame, which is
/// **not** flipped (y=0 at bottom, y=height at top). The island is always anchored to the
/// top of the window, so the correct origin is `y = windowBounds.height - currentSize.height`
/// regardless of whether the hosting view itself reports `isFlipped = true`.
///
/// The top-edge boundary (y == windowBounds.height) is excluded by NSRect.contains
/// (half-open interval). An extra 1pt top extension ensures clicks on the very top pixel
/// row of the physical hardware notch are not silently dropped.
@MainActor
final class IslandHostingView: NSHostingView<DynamicIslandView> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        let e = IslandModel.shared.expansion
        let windowBounds = bounds

        // When fully collapsed the entire window IS the notch — accept any point
        // within bounds rather than computing a sub-rect. This is the most robust
        // path and avoids floating-point edge cases near e = 0.
        if e < 0.01 {
            guard windowBounds.insetBy(dx: 0, dy: -1).contains(point) else { return nil }
            return super.hitTest(point) ?? self
        }

        let currentSize = IslandModel.shared.islandSize(for: e)

        // The point is in the superview's coordinate system, which is non-flipped
        // (y=0 = window bottom, y=height = window top). The island is top-anchored,
        // so its rect origin in superview coords is (centerX, windowHeight - islandHeight).
        // Do NOT use `isFlipped` here — that describes the view's own internal axis,
        // not the superview coordinate system that hitTest uses.
        let x = (windowBounds.width - currentSize.width) / 2
        let y = windowBounds.height - currentSize.height

        // Extend 1pt upward past the top boundary so that clicks on the topmost
        // pixel row (y == windowBounds.height, excluded by NSRect's half-open interval)
        // still register correctly.
        let islandRect = NSRect(
            x: x,
            y: y - 1,               // 1pt upward extension at the top
            width: currentSize.width,
            height: currentSize.height + 1
        )
        guard islandRect.contains(point) else { return nil }
        return super.hitTest(point) ?? self
    }

    // MARK: - Direct File & Folder Drag Destination

    private var lastHandledDropTimestamp: TimeInterval = 0

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if IslandModel.shared.isExpanded {
            let superOp = super.draggingEntered(sender)
            if superOp != [] { return superOp }
        }
        let urls = FileShelfService.extractURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return [] }
        IslandModel.shared.setDropTargeted(true)
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if IslandModel.shared.isExpanded {
            let superOp = super.draggingUpdated(sender)
            if superOp != [] { return superOp }
        }
        let urls = FileShelfService.extractURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return [] }
        if !IslandModel.shared.isDropTargeted {
            IslandModel.shared.setDropTargeted(true)
        }
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        IslandModel.shared.setDropTargeted(false)
        if IslandModel.shared.isExpanded {
            super.draggingExited(sender)
        }
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if IslandModel.shared.isExpanded {
            let superPrep = super.prepareForDragOperation(sender)
            if superPrep { return true }
        }
        let urls = FileShelfService.extractURLs(from: sender.draggingPasteboard)
        return !urls.isEmpty
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if IslandModel.shared.isExpanded {
            if super.performDragOperation(sender) {
                IslandModel.shared.setDropTargeted(false)
                return true
            }
        }

        let urls = FileShelfService.extractURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else {
            IslandModel.shared.setDropTargeted(false)
            return false
        }

        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastHandledDropTimestamp > 0.8 else {
            IslandModel.shared.setDropTargeted(false)
            return true
        }
        lastHandledDropTimestamp = now

        IslandModel.shared.setDropTargeted(false)
        let result = FileShelfService.shared.addFilesDetailed(urls: urls)
        IslandModel.shared.showDropFeedback(result: result)
        return true
    }

    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) {
        IslandModel.shared.setDropTargeted(false)
        if IslandModel.shared.isExpanded {
            super.concludeDragOperation(sender)
        }
    }
}

/// Owns every on-screen surface AMORA presents. The notch experience is a SINGLE
/// window that physically occupies the hardware notch when collapsed and morphs
/// downward into a Dynamic Island when expanded — there is no separate pill or panel.
@MainActor
final class WindowManager {
    static let shared = WindowManager()

    private var islandWindow: NSWindow?
    private var settingsWindow: NSWindow?
    let dashboardViewModel = DashboardViewModel()

    private var notchManager: NotchManager?
    private var clickOutsideMonitor: Any?
    private var keyMonitor: Any?
    private var scrollMonitor: Any?
    private var screenConfigurationObserver: Any?

    // Spring-driven morph state (shared across collapsed, quick, and workspace states).
    private var springTimer: Timer?
    private var lastAnimationTimestamp: CFTimeInterval = 0
    private var springPos: Double = 0
    private var springVel: Double = 0
    private var springTarget: Double = 0
    private var collapsedFrameCache: NSRect = .zero
    private var quickFrameCache: NSRect = .zero
    private var workspaceFrameCache: NSRect = .zero
    private var horizontalSwipeAccumulator: CGFloat = 0
    private var horizontalSwipeGestureActive = false
    private var horizontalSwipeHasTriggered = false
    private var monitorStartTime: CFTimeInterval = 0
    private let dismissalManager = OutsideDismissalManager(dragThreshold: 8.0)
    private var dragTrackingTimer: Timer?
    private var initialDragPasteboardChangeCount: Int = 0

    private init() {}

    private enum IslandMetrics {
        /// Minimal downward lip so the collapsed eyes have displayable pixels at the
        /// notch's lower edge. Same width + black as the notch, so it reads as the
        /// notch itself — not a floating pill below it.
        static let collapsedChinHeight: CGFloat = 10
        static let collapsedBottomRadius: CGFloat = 10
        static let quickBottomRadius: CGFloat = 28
        static let workspaceBottomRadius: CGFloat = 36
        static let screenMargin: CGFloat = 8
    }

    // MARK: - Geometry

    private func collapsedFrame(on screen: NSScreen) -> NSRect {
        let notch = NotchManager.notchRect(on: screen)
        let width = notch.width
        let height = notch.height + IslandMetrics.collapsedChinHeight
        let x = (notch.midX - width / 2).rounded()
        let y = screen.frame.maxY - height
        return NSRect(x: x, y: y, width: width, height: height)
    }

    private func quickFrame(on screen: NSScreen) -> NSRect {
        let notch = NotchManager.notchRect(on: screen)
        let screenWidth = screen.frame.width
        let screenHeight = screen.frame.height
        let screenMargin = IslandMetrics.screenMargin

        // Target visual dimensions on a typical MacBook Air:
        // Expanded width: approximately 760–900 points, scaling down gracefully for smaller displays
        let maxWidth = screenWidth - (screenMargin * 2)
        let targetWidth: CGFloat = min(840, max(760, screenWidth * 0.58))
        let width = min(targetWidth, maxWidth).rounded()

        // Expanded total height: approximately 190–250 points
        let targetTotalHeight: CGFloat = min(230, max(200, screenHeight * 0.25))
        let height = min(targetTotalHeight, screenHeight - 44).rounded()

        var x = (notch.midX - width / 2).rounded()
        let minX = screen.frame.minX + screenMargin
        let maxX = screen.frame.maxX - width - screenMargin
        if maxX > minX { x = min(max(x, minX), maxX) }
        let y = screen.frame.maxY - height
        return NSRect(x: x, y: y, width: width, height: height)
    }

    private func workspaceFrame(on screen: NSScreen) -> NSRect {
        let notch = NotchManager.notchRect(on: screen)

        // Responsive sizing:
        // Target width ~800–1000 pt, clamped to screen bounds
        let screenWidth = screen.frame.width
        let screenHeight = screen.frame.height
        let screenMargin = IslandMetrics.screenMargin

        let maxWidth = screenWidth - (screenMargin * 2)
        let desiredWidth = min(960, max(800, screenWidth * 0.64))
        let width = min(desiredWidth, maxWidth).rounded()

        // Target height ~600–700 pt, clamped to screen bounds (clearing dock/bottom edge)
        let maxHeight = screenHeight - 44
        let desiredHeight = min(680, max(580, screenHeight * 0.70))
        let height = min(desiredHeight, maxHeight).rounded()

        var x = (notch.midX - width / 2).rounded()
        let minX = screen.frame.minX + screenMargin
        let maxX = screen.frame.maxX - width - screenMargin
        if maxX > minX { x = min(max(x, minX), maxX) }
        let y = screen.frame.maxY - height
        return NSRect(x: x, y: y, width: width, height: height)
    }

    private func configureIslandModel(for screen: NSScreen) {
        let notch = NotchManager.notchRect(on: screen)
        let model = IslandModel.shared
        model.topInset = notch.height
        model.notchWidth = notch.width
        model.collapsedBottomRadius = IslandMetrics.collapsedBottomRadius
        model.quickBottomRadius = IslandMetrics.quickBottomRadius
        model.workspaceBottomRadius = IslandMetrics.workspaceBottomRadius
        model.collapsedSize = collapsedFrame(on: screen).size
        model.quickSize = quickFrame(on: screen).size
        model.workspaceSize = workspaceFrame(on: screen).size
    }

    // MARK: - Collapsed island (the physical notch itself)

    /// Shows the single island window in its collapsed state: a black, notch-width,
    /// top-pinned surface that merges with the physical notch. No pill, no panel.
    func showNotchWindow() {
        guard let screen = NotchManager.notchedScreen ?? NSScreen.main else { return }
        configureIslandModel(for: screen)

        if let window = islandWindow {
            if !IslandModel.shared.isExpanded {
                window.setFrame(collapsedFrame(on: screen), display: true)
            }
            window.orderFrontRegardless()
            notchManager?.resumeTracking()
            return
        }

        let frame = collapsedFrame(on: screen)
        let window = DynamicIslandWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.level = .statusBar
        window.ignoresMouseEvents = false
        window.isMovable = false
        window.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle, .fullScreenAuxiliary]

        let hostView = IslandHostingView(rootView: DynamicIslandView())
        hostView.frame = CGRect(origin: .zero, size: frame.size)
        hostView.autoresizingMask = [.width, .height]
        hostView.wantsLayer = true
        hostView.layer?.backgroundColor = NSColor.clear.cgColor
        hostView.layer?.isOpaque = false

        let acceptedDragTypes: [NSPasteboard.PasteboardType] = [
            .fileURL,
            NSPasteboard.PasteboardType("NSFilenamesPboardType"),
            NSPasteboard.PasteboardType(UTType.fileURL.identifier),
            NSPasteboard.PasteboardType(UTType.item.identifier)
        ]
        hostView.registerForDraggedTypes(acceptedDragTypes)
        window.registerForDraggedTypes(acceptedDragTypes)

        window.contentView = hostView

        islandWindow = window
        notchManager = NotchManager(window: window, screen: screen)
        installScreenConfigurationObserver()
        logGeometry(for: screen)
        window.orderFrontRegardless()
    }

    private func logGeometry(for screen: NSScreen) {
        NotchManager.logGeometryIfEnabled(
            for: screen,
            notchRect: NotchManager.notchRect(on: screen),
            amoraFrame: collapsedFrame(on: screen)
        )
        guard UserDefaults.standard.bool(forKey: "AMORADebugGeometry") else { return }
        print("[AMORA] collapsedHitRect=\(collapsedFrame(on: screen))")
        print("[AMORA] quickRect=\(quickFrame(on: screen))")
        print("[AMORA] workspaceRect=\(workspaceFrame(on: screen))")
        if let w = islandWindow { print("[AMORA] windowFrame=\(w.frame)") }
    }

    // MARK: - Expand / collapse (three-state downward morph)

    func toggleQuickPanel() {
        if IslandModel.shared.isExpanded {
            collapseIsland()
        } else {
            expandIsland()
        }
    }

    func showQuickPanel() { expandIsland() }
    func closeQuickPanel() { collapseIsland() }

    var isQuickPanelVisible: Bool { IslandModel.shared.displayState == .quick }
    var isDashboardVisible: Bool { IslandModel.shared.displayState == .workspace }

    /// State 2: Quick Island
    func expandIsland() {
        if islandWindow == nil { showNotchWindow() }
        guard let window = islandWindow,
              let screen = NotchManager.notchedScreen ?? NSScreen.main else { return }
        configureIslandModel(for: screen)

        IslandModel.shared.targetState = .quick
        AppState.shared.isQuickPanelOpen = true
        AppState.shared.isDashboardOpen = false
        AppState.shared.stateManager.transition(to: .expanded)
        AMORAContext.shared.beginInteraction()
        AMORAEventCenter.shared.emit(.opened)
        updateServiceCadencesForVisibility()

        let targetRect = quickFrame(on: screen)
        if window.frame != targetRect {
            window.setFrame(targetRect, display: true)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        setupClickOutsideMonitor()
        animateIsland(to: 1.0)
    }

    /// State 3: Workspace (enlarged Dynamic Island containing Dashboard functionality)
    func showWorkspace(section: DashboardView.DashboardSection = .overview) {
        dashboardViewModel.selectedSection = section
        if islandWindow == nil { showNotchWindow() }
        guard let window = islandWindow,
              let screen = NotchManager.notchedScreen ?? NSScreen.main else { return }
        configureIslandModel(for: screen)

        IslandModel.shared.targetState = .workspace
        AppState.shared.isDashboardOpen = true
        AppState.shared.isQuickPanelOpen = false
        AppState.shared.stateManager.transition(to: .expanded)
        AMORAContext.shared.beginInteraction()
        AMORAEventCenter.shared.emit(.opened)
        updateServiceCadencesForVisibility()

        let targetRect = workspaceFrame(on: screen)
        if window.frame != targetRect {
            window.setFrame(targetRect, display: true)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        setupClickOutsideMonitor()
        animateIsland(to: 2.0)
    }

    /// Contract from Workspace (State 3) back to Quick Island (State 2)
    func contractToQuickIsland() {
        guard islandWindow != nil,
              let screen = NotchManager.notchedScreen ?? NSScreen.main else { return }
        configureIslandModel(for: screen)

        IslandModel.shared.targetState = .quick
        AppState.shared.isDashboardOpen = false
        AppState.shared.isQuickPanelOpen = true
        updateServiceCadencesForVisibility()
        animateIsland(to: 1.0)
    }

    /// State 1: Collapsed physical notch
    func collapseIsland() {
        VoiceCommandService.shared.stopListening()
        AmoraSpeechSynthesisService.shared.stop()
        WakeWordService.shared.handleNotchDismissed(cooldownSeconds: 3.0)

        guard islandWindow != nil else {
            AppState.shared.isQuickPanelOpen = false
            AppState.shared.isDashboardOpen = false
            IslandModel.shared.displayState = .collapsed
            IslandModel.shared.targetState = .collapsed
            IslandModel.shared.expansion = 0.0
            updateServiceCadencesForVisibility()
            return
        }
        islandWindow?.makeFirstResponder(nil)
        IslandModel.shared.targetState = .collapsed
        AppState.shared.isQuickPanelOpen = false
        AppState.shared.isDashboardOpen = false
        removeClickOutsideMonitor()
        AMORAContext.shared.endInteraction()
        AMORAEventCenter.shared.emit(.closed)
        animateIsland(to: 0.0)
    }

    private func updateServiceCadencesForVisibility() {
        let isAnyExpanded = IslandModel.shared.targetState != .collapsed || IslandModel.shared.isExpanded
        let isDashboard = IslandModel.shared.targetState == .workspace || AppState.shared.isDashboardOpen
        SystemMonitorService.shared.setDashboardActive(isDashboard)
        BatteryService.shared.setIslandVisible(isAnyExpanded)
        ClipboardService.shared.setIslandVisible(isAnyExpanded)
        MusicService.shared.updatePollingForVisibilityChange(visible: isAnyExpanded)
        AMORARobot.shared.refreshAnimationLoopState()
    }

    // MARK: - Spring morph driver

    /// Drives a continuous spring across normalized progress `springPos`:
    ///   0.0 = State 1 (Collapsed Notch)
    ///   1.0 = State 2 (Quick Island)
    ///   2.0 = State 3 (Expanded Workspace)
    ///
    /// Drives `IslandModel.expansion` in lockstep with the single host window.
    private func animateIsland(to target: Double) {
        guard (NotchManager.notchedScreen ?? NSScreen.main) != nil else { return }
        springTarget = target
        springTimer?.invalidate()
        lastAnimationTimestamp = CACurrentMediaTime()

        // If target reverses direction of current movement, dampen velocity to prevent overshoot
        if (target - springPos) * springVel < 0 {
            springVel = 0
        }

        // Physics tuning based on direction and target
        let stiffness: Double
        let damping: Double
        if target <= 0.05 {
            // Collapsing into the physical notch: critically damped so it docks seamlessly into bezel with zero bounce
            stiffness = 310.0
            damping = 35.0
        } else if target >= 1.95 {
            // Expanding into large workspace: fluid, responsive spring
            stiffness = 240.0
            damping = 27.0
        } else if springPos > 1.2 {
            // Contracting from workspace down to quick island: controlled retraction
            stiffness = 270.0
            damping = 31.0
        } else {
            // Expanding from notch to quick island: elastic stretch
            stiffness = 260.0
            damping = 27.5
        }

        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.islandWindow != nil else {
                    self.springTimer?.invalidate()
                    self.springTimer = nil
                    return
                }

                let now = CACurrentMediaTime()
                let elapsed = now - self.lastAnimationTimestamp
                self.lastAnimationTimestamp = now
                let dt = min(0.033, max(0.001, elapsed))

                let force = -stiffness * (self.springPos - self.springTarget) - damping * self.springVel
                self.springVel += force * dt
                self.springPos += self.springVel * dt

                // When collapsing into the notch, prevent negative overshoot
                if self.springTarget <= 0.05 && self.springPos < 0.0 {
                    self.springPos = 0.0
                    self.springVel = 0.0
                }

                let dist = abs(self.springPos - self.springTarget)
                let vel = abs(self.springVel)
                if dist < 0.002 && vel < 0.02 {
                    self.springPos = self.springTarget
                    self.springVel = 0
                    self.springTimer?.invalidate()
                    self.springTimer = nil
                    self.finishIslandAnimation()
                    return
                }

                IslandModel.shared.expansion = self.springPos
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        springTimer = timer
    }

    private func finishIslandAnimation() {
        guard let screen = NotchManager.notchedScreen ?? NSScreen.main else { return }
        if springTarget >= 1.5 {
            IslandModel.shared.displayState = .workspace
            IslandModel.shared.targetState = .workspace
            IslandModel.shared.expansion = 2.0
            AppState.shared.isDashboardOpen = true
            AppState.shared.isQuickPanelOpen = false
            islandWindow?.setFrame(workspaceFrame(on: screen), display: true)
            islandWindow?.makeKey()
        } else if springTarget >= 0.5 {
            IslandModel.shared.displayState = .quick
            IslandModel.shared.targetState = .quick
            IslandModel.shared.expansion = 1.0
            AppState.shared.isDashboardOpen = false
            AppState.shared.isQuickPanelOpen = true
            islandWindow?.setFrame(quickFrame(on: screen), display: true)
        } else {
            IslandModel.shared.displayState = .collapsed
            IslandModel.shared.targetState = .collapsed
            IslandModel.shared.expansion = 0.0
            AppState.shared.isDashboardOpen = false
            AppState.shared.isQuickPanelOpen = false
            AppState.shared.stateManager.resetToIdle()
            islandWindow?.setFrame(collapsedFrame(on: screen), display: true)
        }
        updateServiceCadencesForVisibility()
    }

    // MARK: - Click-outside + Keyboard / Scroll Monitors

    private func setupClickOutsideMonitor() {
        removeClickOutsideMonitor()
        monitorStartTime = CACurrentMediaTime()
        dismissalManager.reset()

        let mask: NSEvent.EventTypeMask = [
            .leftMouseDown,
            .leftMouseDragged,
            .leftMouseUp,
            .rightMouseDown
        ]

        clickOutsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let window = self.islandWindow, IslandModel.shared.isExpanded else { return }
                guard CACurrentMediaTime() - self.monitorStartTime > 0.3 else { return }

                let point = NSEvent.mouseLocation
                let currentSize = IslandModel.shared.islandSize(for: IslandModel.shared.expansion)
                let islandScreenRect = NSRect(
                    x: window.frame.midX - currentSize.width / 2,
                    y: window.frame.maxY - currentSize.height,
                    width: currentSize.width,
                    height: currentSize.height
                )
                let isInside = islandScreenRect.contains(point)
                let now = CACurrentMediaTime()

                switch event.type {
                case .leftMouseDown:
                    let action = self.dismissalManager.handleMouseDown(at: point, isInsideWindow: isInside, timestamp: now)
                    if action == .dismiss {
                        self.stopDragTrackingTimer()
                        self.collapseIsland()
                    } else if self.dismissalManager.isPendingOutsideClick {
                        self.startDragTrackingTimer(from: point)
                    }

                case .leftMouseDragged:
                    let action = self.dismissalManager.handleMouseDragged(to: point, isInsideWindow: isInside, timestamp: now)
                    if self.dismissalManager.isExternalDragInProgress {
                        self.stopDragTrackingTimer()
                    }
                    if action == .dismiss {
                        self.stopDragTrackingTimer()
                        self.collapseIsland()
                    }

                case .leftMouseUp:
                    self.stopDragTrackingTimer()
                    let action = self.dismissalManager.handleMouseUp(at: point, isInsideWindow: isInside, timestamp: now)
                    if action == .dismiss {
                        self.collapseIsland()
                    }

                case .rightMouseDown:
                    self.stopDragTrackingTimer()
                    if !isInside && !self.dismissalManager.isExternalDragInProgress {
                        self.dismissalManager.reset()
                        self.collapseIsland()
                    }

                default:
                    break
                }
            }
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            // Arrow keys only paginate in Quick Island mode (never hijack in Workspace mode)
            if event.keyCode == 123 || event.keyCode == 124 {
                if IslandModel.shared.displayState == .quick {
                    MainActor.assumeIsolated {
                        let direction: AMORAPageSwipe = event.keyCode == 124 ? .next : .previous
                        NotificationCenter.default.post(
                            name: .amoraPageKeyboard,
                            object: nil,
                            userInfo: [AMORAPageSwipe.directionKey: direction]
                        )
                    }
                    return nil
                }
                return event
            }
            guard event.keyCode == 53 else { return event } // ESC
            MainActor.assumeIsolated {
                guard let self else { return }
                if IslandModel.shared.displayState == .workspace {
                    self.contractToQuickIsland()
                } else if IslandModel.shared.isExpanded {
                    self.collapseIsland()
                }
            }
            return nil
        }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel]) { [weak self] event in
            guard let self,
                  IslandModel.shared.displayState == .quick,
                  let window = self.islandWindow,
                  window.frame.contains(NSEvent.mouseLocation),
                  event.hasPreciseScrollingDeltas else { return event }

            let dx = event.scrollingDeltaX
            let dy = event.scrollingDeltaY
            guard abs(dx) > abs(dy), abs(dx) > 0.01 else { return event }

            MainActor.assumeIsolated {
                self.handleIslandHorizontalScroll(event)
            }
            // Consume only horizontal, precise events over the quick island.
            return nil
        }
    }

    private func startDragTrackingTimer(from startPoint: CGPoint) {
        stopDragTrackingTimer()
        initialDragPasteboardChangeCount = NSPasteboard(name: .drag).changeCount

        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.dismissalManager.isPendingOutsideClick else {
                    self.stopDragTrackingTimer()
                    return
                }

                let currentPoint = NSEvent.mouseLocation
                let movedState = self.dismissalManager.checkMovement(at: currentPoint)
                let currentDragPbCount = NSPasteboard(name: .drag).changeCount

                if case .externalDrag = movedState {
                    self.stopDragTrackingTimer()
                } else if currentDragPbCount != self.initialDragPasteboardChangeCount {
                    self.dismissalManager.handleMouseDragged(to: currentPoint, isInsideWindow: false)
                    self.stopDragTrackingTimer()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        dragTrackingTimer = timer
    }

    private func stopDragTrackingTimer() {
        dragTrackingTimer?.invalidate()
        dragTrackingTimer = nil
    }

    private func removeClickOutsideMonitor() {
        if let m = clickOutsideMonitor { NSEvent.removeMonitor(m); clickOutsideMonitor = nil }
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        if let m = scrollMonitor { NSEvent.removeMonitor(m); scrollMonitor = nil }
        stopDragTrackingTimer()
        dismissalManager.reset()
        horizontalSwipeAccumulator = 0
        horizontalSwipeGestureActive = false
        horizontalSwipeHasTriggered = false
    }

    private func handleIslandHorizontalScroll(_ event: NSEvent) {
        let phaseBegan = event.phase.contains(.began)
        let phaseEnded = event.phase.contains(.ended) || event.phase.contains(.cancelled)
        let momentumBegan = event.momentumPhase.contains(.began)
        let momentumEnded = event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled)

        if phaseBegan {
            horizontalSwipeAccumulator = 0
            horizontalSwipeGestureActive = true
            horizontalSwipeHasTriggered = false
        }

        if momentumBegan {
            horizontalSwipeGestureActive = true
        }

        guard !horizontalSwipeHasTriggered else {
            if momentumEnded || (phaseEnded && event.momentumPhase.isEmpty) {
                finishHorizontalSwipeGesture()
            }
            return
        }

        if phaseEnded && (event.momentumPhase.isEmpty || momentumEnded) {
            finishHorizontalSwipeGesture()
            return
        }

        let translationX = event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX
        horizontalSwipeAccumulator += translationX

        let threshold: CGFloat = 36
        guard abs(horizontalSwipeAccumulator) >= threshold else {
            return
        }

        let direction: AMORAPageSwipe = horizontalSwipeAccumulator < 0 ? .next : .previous
        NotificationCenter.default.post(
            name: .amoraPageSwipe,
            object: nil,
            userInfo: [AMORAPageSwipe.directionKey: direction]
        )
        horizontalSwipeAccumulator = 0
        horizontalSwipeHasTriggered = true
    }

    private func finishHorizontalSwipeGesture() {
        guard horizontalSwipeGestureActive else { return }
        horizontalSwipeAccumulator = 0
        horizontalSwipeGestureActive = false
        horizontalSwipeHasTriggered = false
    }

    // MARK: - Screen configuration + pause/restore

    private func installScreenConfigurationObserver() {
        guard screenConfigurationObserver == nil else { return }
        screenConfigurationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self,
                      let screen = NotchManager.notchedScreen ?? NSScreen.main,
                      let window = self.islandWindow else { return }
                self.configureIslandModel(for: screen)
                let target: NSRect
                switch IslandModel.shared.targetState {
                case .workspace: target = self.workspaceFrame(on: screen)
                case .quick: target = self.quickFrame(on: screen)
                case .collapsed: target = self.collapsedFrame(on: screen)
                }
                window.setFrame(target, display: true)
                self.notchManager?.updateScreen(screen)
                self.logGeometry(for: screen)
            }
        }
    }

    func minimizeAll() {
        islandWindow?.orderOut(nil)
    }

    func restoreAll() {
        if !IslandModel.shared.isExpanded {
            islandWindow?.orderFrontRegardless()
        } else {
            islandWindow?.makeKeyAndOrderFront(nil)
        }
        notchManager?.resumeTracking()
    }

    // MARK: - Dashboard / Workspace Bridge + Settings

    /// Preserves existing callers (menu bar, command system, AI tools) by opening the Workspace state.
    func showDashboard(section: DashboardView.DashboardSection = .overview) {
        showWorkspace(section: section)
    }

    func closeDashboard() {
        contractToQuickIsland()
    }

    func showSettings(section: SettingsSection? = nil) {
        if let section {
            SettingsViewState.shared.selectedSection = section
        }

        if let window = settingsWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 740, height: 560),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "AMORA Settings"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.minSize = NSSize(width: 680, height: 500)
        window.maxSize = NSSize(width: 960, height: 750)
        window.level = .floating
        window.center()
        window.contentView = NSHostingController(rootView: SettingsView()).view

        settingsWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    var isSettingsVisible: Bool {
        settingsWindow?.isVisible == true
    }

    func closeSettingsForTesting() {
        settingsWindow?.orderOut(nil)
    }
}
