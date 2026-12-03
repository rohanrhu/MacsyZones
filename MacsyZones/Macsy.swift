//
// MacsyZones, macOS system utility for managing windows on your Mac.
// 
// https://macsyzones.com
// 
// Copyright © 2024, Oğuzhan Eroğlu <meowingcate@gmail.com> (https://meowingcat.io)
// 
// This file is part of MacsyZones.
// Licensed under GNU General Public License v3.0
// See LICENSE file.
//

import Cocoa
import ApplicationServices
import SwiftUI
import Accessibility
import CoreGraphics

var userLayouts: UserLayouts = .init()
var layoutSwitcherPanel: LayoutSwitcherPanel = .init()
var updateState: UpdateState = .init()
var toLeaveElement: AXUIElement?
var toLeaveSectionWindow: SectionWindow?
var toLeaveGridRect: NSRect?

var isFitting = false {
    didSet {
        if isFitting {
            startZoneDwellTimer()
        } else {
            stopZoneDwellTimer()
        }
    }
}
var isEditing = false
var isQuickSnapping = false
var isSnapResizing = false
var isSwitcherUsed = false

var movingWindowInfo: (element: AXUIElement, windowId: UInt32)?
var isMovingAWindow = false
var draggedWindowElement: AXUIElement?
var draggedWindowInitialPosition: CGPoint?

var windowMovingOnScreen: NSScreen? = nil
var placedWindowMoveStartPosition: CGPoint?

func setIsFitting(_ fitting: Bool) {
    isFitting = fitting
}

func isSnapKeyPressed() -> Bool {
    guard appSettings.snapKey != "None" else { return false }
    
    let currentFlags = NSEvent.modifierFlags
    
    switch appSettings.snapKey {
    case "Shift":
        return currentFlags.contains(.shift)
    case "Control":
        return currentFlags.contains(.control)
    case "Command":
        return currentFlags.contains(.command)
    case "Option":
        return currentFlags.contains(.option)
    default:
        return false
    }
}

func checkSnapKeyOnWindowMoveStart() {
    if !macsyReady.isReady { return }

    if isSnapKeyPressed() && !isFitting {
        if appSettings.selectPerDesktopLayout {
            if let layoutName = spaceLayoutPreferences.getCurrent() {
                userLayouts.setCurrentLayout(name: layoutName)
            }
        }

        setIsFitting(true)

        let currentLayout = userLayouts.currentLayout

        switch currentLayout.layoutType {
            case .zone:
                currentLayout.layoutWindow.show()
            case .grid:
                currentLayout.gridLayoutWindow?.show()
                currentLayout.gridLayoutWindow?.setAnchorAtMousePosition()
        }
    }
}

let spaceLayoutPreferences = SpaceLayoutPreferences()

func getWindowUnderMouse() -> (element: AXUIElement, windowId: UInt32)? {
    let mouseLocation = NSEvent.mouseLocation
    
    guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
        return nil
    }
    
    for windowInfo in windowList {
        guard let bounds = windowInfo[kCGWindowBounds as String] as? [String: CGFloat],
              let windowLayer = windowInfo[kCGWindowLayer as String] as? Int,
              let windowId = windowInfo[kCGWindowNumber as String] as? UInt32 else {
            continue
        }
        
        if windowLayer != 0 { continue }
        
        let x = bounds["X"] ?? 0
        let y = bounds["Y"] ?? 0
        let width = bounds["Width"] ?? 0
        let height = bounds["Height"] ?? 0
        
        if mouseLocation.x >= x && mouseLocation.x <= x + width &&
           mouseLocation.y >= y && mouseLocation.y <= y + height {
            
            if let element = retrieveFreshWindowElement(for: windowId) {
                var subroleRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success {
                    if let subrole = subroleRef as? String, subrole == kAXStandardWindowSubrole {
                        return (element: element, windowId: windowId)
                    }
                }
            }
        }
    }
    
    return nil
}

func onMouseDown(event: NSEvent) {
    draggedWindowElement = nil
    draggedWindowInitialPosition = nil

    if let preferredLayoutName = spaceLayoutPreferences.getCurrent() {
        userLayouts.currentLayoutName = preferredLayoutName
    }
}

func startEditing() {
    setIsFitting(false)
    isEditing = true
    userLayouts.currentLayout.layoutWindow.startEditing()
}

func stopEditing() {
    setIsFitting(false)
    isEditing = false
    userLayouts.currentLayout.materializedLayoutWindow?.stopEditing()
}

@discardableResult
func toggleEditing() -> Bool {
    setIsFitting(false)
    isEditing = !isEditing
    if isEditing {
        userLayouts.currentLayout.layoutWindow.startEditing()
    } else {
        userLayouts.currentLayout.materializedLayoutWindow?.stopEditing()
    }
    return isEditing
}

func getMenuBarHeight() -> CGFloat? {
    if let screen = NSScreen.main {
        let fullHeight = screen.frame.height
        let visibleHeight = screen.visibleFrame.height
        let menuBarHeight = fullHeight - visibleHeight
        return menuBarHeight
    }
    return nil
}

func getWindowSizeAndPosition(from windowID: UInt32) -> (CGSize?, CGPoint?) {
    let windowList = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as NSArray?
    
    guard let windowInfoList = windowList as? [[String: AnyObject]], let windowInfo = windowInfoList.first else {
        debugLog("Failed to retrieve window info")
        return (nil, nil)
    }
    
    if let boundsDict = windowInfo[kCGWindowBounds as String] as? [String: CGFloat] {
        let x = boundsDict["X"] ?? 0
        let y = boundsDict["Y"] ?? 0
        let width = boundsDict["Width"] ?? 0
        let height = boundsDict["Height"] ?? 0
        
        let size = CGSize(width: width, height: height)
        let position = CGPoint(x: x, y: y)
        return (size, position)
    } else {
        debugLog("Failed to retrieve window bounds")
        return (nil, nil)
    }
}

func getWindowID(from axElement: AXUIElement) -> UInt32? {
    var windowID: UInt32 = 0
    let result = _AXUIElementGetWindow(axElement, &windowID)

    if result == .success {
        return windowID
    } else {
        debugLog("Failed to get window ID, error code: \(result.rawValue)")
        return nil
    }
}

private var lastWindowMoveProcessTime: TimeInterval = 0
private let activeWindowMoveThrottle: TimeInterval = 1.0 / 120.0
private let idleWindowMoveThrottle: TimeInterval = 0.1

var shouldThrottleWindowMove: Bool {
    let now = ProcessInfo.processInfo.systemUptime
    let isDragging = CGEventSource.buttonState(.hidSystemState, button: .left)
    let minInterval = isDragging ? activeWindowMoveThrottle : idleWindowMoveThrottle

    if now - lastWindowMoveProcessTime < minInterval {
        return true
    }

    lastWindowMoveProcessTime = now
    return false
}

func onObserverNotification(observer: AXObserver, element: AXUIElement, notification: CFString, refcon: UnsafeMutableRawPointer?) {
    switch notification as String {
    case kAXWindowMovedNotification:
        if isEditing || isSnapResizing { return }
        if shouldThrottleWindowMove { return }

        var position: CGPoint = .zero
        var positionRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionRef) == .success,
           let positionValue = positionRef {
            AXValueGetValue(positionValue as! AXValue, AXValueType.cgPoint, &position)
        }

        Task { @MainActor in
            onWindowMoved(observer: observer,
                          element: element,
                          notification: notification,
                          title: "",
                          position: position)
        }

    case kAXWindowCreatedNotification:
        debugLog("New window created, starting to observe it.")
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success else { return }
        Task { @MainActor in
            WindowObserverManager.shared.observeWindow(pid: pid, element: element)
        }

    case kAXUIElementDestroyedNotification:
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success,
              let windowID = getWindowID(from: element)
        else { return }
        Task { @MainActor in
            WindowObserverManager.shared.forgetWindow(pid: pid, windowID: windowID)
        }

    default:
        break
    }
}

let shakeCoolDown: TimeInterval = 0.75

var previousPosition: CGPoint?
var previousVelocity: CGPoint?
var previousTime: TimeInterval?
var lastShakeTime: TimeInterval = 0

let shakeClearInterval: TimeInterval = 0.25
var lastShakeClearTime: TimeInterval = 0

var shakeMagnitudeCount: CGFloat = 0

var justDidMouseUp = false

// The order must not depend on the pointer position, otherwise cycling would jump around
// while the pointer moves inside a stack of zones.
func zoneIndicesContaining(_ point: CGPoint, frames: [CGRect]) -> [Int] {
    frames.indices
        .filter { index in
            let frame = frames[index]
            return point.x > frame.minX && point.x < frame.maxX && point.y > frame.minY && point.y < frame.maxY
        }
        .sorted { first, second in
            let firstArea = frames[first].width * frames[first].height
            let secondArea = frames[second].width * frames[second].height
            return firstArea != secondArea ? firstArea < secondArea : first < second
        }
}

func nextZoneInCycle(stack: [Int], current: Int?, step: Int) -> Int? {
    guard !stack.isEmpty else { return nil }
    guard let current = current, let position = stack.firstIndex(of: current) else {
        return step > 0 ? stack.first : stack.last
    }
    return stack[(position + step + stack.count) % stack.count]
}

// The zones under the pointer that share one center, smallest first, while the pointer is on the
// number circle those zones draw at that center. Zones with the same center tie under Center
// Proximity, which is why only one of them could be reached (#118). Zones that merely overlap, or
// that sit inside a larger zone with a different center, are never part of the stack.
// The highlight strategy's pick cannot anchor the stack: for tied centers it depends on the list
// order, which changes whenever a layout is saved. It only chooses between several stacks.
func concentricZoneStack(at point: CGPoint, frames: [CGRect], preferring preferredPick: Int?) -> [Int] {
    // Hand-drawn layouts are rarely centered to the point.
    let centerTolerance: CGFloat = 10
    // The number circle in SectionView is 100 pt wide.
    let numberCircleRadius: CGFloat = 50

    func center(_ index: Int) -> CGPoint { CGPoint(x: frames[index].midX, y: frames[index].midY) }

    var stacks: [[Int]] = []
    for index in zoneIndicesContaining(point, frames: frames) {
        let zoneCenter = center(index)
        if let stackIndex = stacks.firstIndex(where: {
            hypot(center($0[0]).x - zoneCenter.x, center($0[0]).y - zoneCenter.y) <= centerTolerance
        }) {
            stacks[stackIndex].append(index)
        } else {
            stacks.append([index])
        }
    }

    let candidates = stacks.filter { stack in
        stack.count >= 2 && hypot(point.x - center(stack[0]).x, point.y - center(stack[0]).y) <= numberCircleRadius
    }

    if let preferredPick = preferredPick,
       let preferredStack = candidates.first(where: { $0.contains(preferredPick) }) {
        return preferredStack
    }

    // The stacks are already ordered by their innermost zone, so the first of the largest wins ties.
    return candidates.reduce(nil as [Int]?) { best, stack in
        stack.count > (best?.count ?? 0) ? stack : best
    } ?? []
}

// Layout index of the zone picked by cycling. nil leaves the choice to the highlight strategy.
var cycledZoneIndex: Int?

func resetZoneCycle() {
    cycledZoneIndex = nil
}

func validCycledZoneIndex(in stack: [Int]) -> Int? {
    if let index = cycledZoneIndex, !stack.contains(index) {
        resetZoneCycle()
    }
    return cycledZoneIndex
}

enum ZoneDwellAction {
    case none
    case step
    case reset
}

// Decides when a pointer resting over stacked zones advances to the next zone. Pure: time and
// pointer come in as arguments so the timing rules can be checked without a running drag.
struct ZoneDwellCycler {
    static let startDelay: TimeInterval = 0.3
    static let stepInterval: TimeInterval = 0.8
    // Hand tremor and trackpad jitter must not restart the dwell.
    static let movementTolerance: CGFloat = 8

    private var restPoint: CGPoint?
    private var nextStepTime: TimeInterval = 0
    private var hasStepped = false

    mutating func reset() {
        restPoint = nil
        hasStepped = false
    }

    mutating func update(now: TimeInterval, pointer: CGPoint, stackCount: Int) -> ZoneDwellAction {
        guard let anchor = restPoint,
              hypot(pointer.x - anchor.x, pointer.y - anchor.y) <= ZoneDwellCycler.movementTolerance
        else {
            let didStep = hasStepped
            restPoint = pointer
            nextStepTime = now + ZoneDwellCycler.startDelay
            hasStepped = false
            return didStep ? .reset : .none
        }

        guard stackCount >= 2 else {
            nextStepTime = now + ZoneDwellCycler.startDelay
            return .none
        }

        guard now >= nextStepTime else { return .none }

        nextStepTime = now + ZoneDwellCycler.stepInterval
        hasStepped = true
        return .step
    }
}

func getHoveredSectionWindow() -> SectionWindow? {
    debugLog("getHoveredSectionWindow(): isFitting = \(isFitting)")
    var hoveredSectionWindow: SectionWindow?
    
    guard let focusedScreen = getFocusedScreen() else {
        for layout in userLayouts.layouts.values {
            for sectionWindow in layout.materializedLayoutWindow?.sectionWindows ?? [] {
                sectionWindow.isHovered = false
            }
        }
        
        return nil
    }
    
    let mouseLocation = NSEvent.mouseLocation
    
    if isFitting {
        if appSettings.snapHighlightStrategy != .centerProximity && appSettings.prioritizeCenterToSnap {
            for sectionWindow in userLayouts.currentLayout.layoutWindow.sectionWindows {
                let screenSize = focusedScreen.frame
                let bounds = sectionWindow.getBounds(for: focusedScreen)
                let width = bounds.widthPercentage * screenSize.width
                let height = bounds.heightPercentage * screenSize.height
                let x = focusedScreen.frame.origin.x + (bounds.xPercentage * screenSize.width + width / 2) - 50
                let y = focusedScreen.frame.origin.y + (bounds.yPercentage * screenSize.height + height / 2) - 50
                
                if mouseLocation.x > x && mouseLocation.x < x + 100 && mouseLocation.y > y && mouseLocation.y < y + 100 {
                    hoveredSectionWindow = sectionWindow
                    break
                }
            }
        }
        
        if hoveredSectionWindow == nil {
            let sortedSectionWindows: [SectionWindow]
            
            if appSettings.snapHighlightStrategy == .centerProximity {
                sortedSectionWindows = userLayouts.currentLayout.layoutWindow.sectionWindows.sorted {
                    let screenSize = focusedScreen.frame
                    let screenOrigin = focusedScreen.frame.origin
                    
                    let bounds1 = $0.getBounds(for: focusedScreen)
                    let center1X = screenOrigin.x + bounds1.xPercentage * screenSize.width + (bounds1.widthPercentage * screenSize.width) / 2
                    let center1Y = screenOrigin.y + bounds1.yPercentage * screenSize.height + (bounds1.heightPercentage * screenSize.height) / 2
                    let distance1 = sqrt(pow(mouseLocation.x - center1X, 2) + pow(mouseLocation.y - center1Y, 2))
                    
                    let bounds2 = $1.getBounds(for: focusedScreen)
                    let center2X = screenOrigin.x + bounds2.xPercentage * screenSize.width + (bounds2.widthPercentage * screenSize.width) / 2
                    let center2Y = screenOrigin.y + bounds2.yPercentage * screenSize.height + (bounds2.heightPercentage * screenSize.height) / 2
                    let distance2 = sqrt(pow(mouseLocation.x - center2X, 2) + pow(mouseLocation.y - center2Y, 2))
                    
                    return distance1 < distance2
                }
            } else {
                sortedSectionWindows = userLayouts.currentLayout.layoutWindow.sectionWindows.sorted {
                    let frame1 = $0.window.frame
                    let frame2 = $1.window.frame
                    return (frame1.width * frame1.height) < (frame2.width * frame2.height)
                }
            }
            
            for sectionWindow in sortedSectionWindows {
                let screenSize = focusedScreen.frame
                let screenOrigin = focusedScreen.frame.origin
                let bounds = sectionWindow.getBounds(for: focusedScreen)
                let width = bounds.widthPercentage * screenSize.width
                let height = bounds.heightPercentage * screenSize.height
                let x = screenOrigin.x + bounds.xPercentage * screenSize.width
                let y = screenOrigin.y + bounds.yPercentage * screenSize.height
                
                if mouseLocation.x > x && mouseLocation.x < x + width && mouseLocation.y > y && mouseLocation.y < y + height {
                    hoveredSectionWindow = sectionWindow
                    break
                }
            }
        }

        let sectionWindows = userLayouts.currentLayout.layoutWindow.sectionWindows
        let stack = zoneIndicesContaining(mouseLocation, frames: sectionWindows.map { zoneFrame(of: $0, on: focusedScreen) })
        if let cycledIndex = validCycledZoneIndex(in: stack) {
            hoveredSectionWindow = sectionWindows[cycledIndex]
        }
    }

    for sectionWindow in userLayouts.currentLayout.layoutWindow.sectionWindows {
        sectionWindow.isHovered = (sectionWindow === hoveredSectionWindow)
    }

    if let hoveredSectionWindow = hoveredSectionWindow {
        hoveredSectionWindow.window.orderFront(nil)
    }

    return hoveredSectionWindow
}

private func zoneFrame(of sectionWindow: SectionWindow, on screen: NSScreen) -> CGRect {
    let screenFrame = screen.frame
    let bounds = sectionWindow.getBounds(for: screen)
    return CGRect(x: screenFrame.origin.x + bounds.xPercentage * screenFrame.width,
                  y: screenFrame.origin.y + bounds.yPercentage * screenFrame.height,
                  width: bounds.widthPercentage * screenFrame.width,
                  height: bounds.heightPercentage * screenFrame.height)
}

private var zoneDwellTimer: Timer?
private var zoneDwellCycler = ZoneDwellCycler()
private var zoneCycleStack: [Int] = []

// Runs only while a window is being fitted, so it costs nothing the rest of the time.
private func startZoneDwellTimer() {
    guard zoneDwellTimer == nil else { return }

    let timer = Timer(timeInterval: 0.05, repeats: true) { _ in tickZoneDwell() }
    RunLoop.main.add(timer, forMode: .common)
    zoneDwellTimer = timer
}

private func stopZoneDwellTimer() {
    zoneDwellTimer?.invalidate()
    zoneDwellTimer = nil
    zoneDwellCycler.reset()
    resetZoneCycle()
}

// While dragging a window: a pointer resting on the number circle of stacked zones cycles through
// them by itself. Until it actually steps, this must not touch any window: layout windows are
// created lazily and shown after a delay, so it only reads what is already on screen, and the
// zone raised by getHoveredSectionWindow() stays untouched.
private func tickZoneDwell() {
    guard isFitting,
          isMovingAWindow,
          !isEditing,
          !isQuickSnapping,
          userLayouts.currentLayout.layoutType == .zone,
          let layoutWindow = userLayouts.currentLayout.materializedLayoutWindow,
          layoutWindow.isShown,
          let focusedScreen = getFocusedScreen()
    else {
        zoneDwellCycler.reset()
        return
    }

    let sectionWindows = layoutWindow.sectionWindows
    let currentIndex = sectionWindows.firstIndex { $0.isHovered }

    // The stack is fixed before cycling begins and kept while it runs, so it does not change
    // when the cycled zone becomes the highlighted one.
    if cycledZoneIndex == nil {
        let frames = sectionWindows.map { zoneFrame(of: $0, on: focusedScreen) }
        zoneCycleStack = concentricZoneStack(at: NSEvent.mouseLocation, frames: frames, preferring: currentIndex)
    }

    switch zoneDwellCycler.update(now: ProcessInfo.processInfo.systemUptime, pointer: NSEvent.mouseLocation, stackCount: zoneCycleStack.count) {
    case .none:
        break
    case .reset:
        resetZoneCycle()
        _ = getHoveredSectionWindow()
    case .step:
        guard let nextIndex = nextZoneInCycle(stack: zoneCycleStack, current: currentIndex, step: 1) else { return }
        cycledZoneIndex = nextIndex
        _ = getHoveredSectionWindow()
    }
}

func onWindowMoved(observer: AXObserver, element: AXUIElement, notification: CFString, title: String, position: CGPoint) {
    guard macsyReady.isReady else { return }

    if let movingOnScreen = windowMovingOnScreen {
        if let screen = getFocusedScreen(), screen != movingOnScreen {
            movingWindowInfo = (element: element, windowId: getWindowID(from: element) ?? 0)
            windowMovingOnScreen = screen

            resetZoneCycle()

            for layout in userLayouts.layouts.values {
                if layout.layoutType == .zone {
                    layout.materializedLayoutWindow?.isShown = false

                    for sectionWindow in layout.materializedLayoutWindow?.sectionWindows ?? [] {
                        sectionWindow.isHovered = false
                        sectionWindow.window.orderOut(nil)
                    }
                } else {
                    layout.materializedGridLayoutWindow?.hide()
                }
            }
            
            if appSettings.selectPerDesktopLayout {
                if let layoutName = spaceLayoutPreferences.getCurrent() {
                    userLayouts.currentLayoutName = layoutName
                }
            }
            
            if isFitting {
                let currentLayout = userLayouts.currentLayout
                switch currentLayout.layoutType {
                    case .zone:
                        currentLayout.layoutWindow.show()
                    case .grid:
                        isFitting = false
                    }
            } else if appSettings.enableLayoutSwitcher {
                layoutSwitcherPanel.move(to: screen)
            }

            toLeaveElement = nil
            toLeaveSectionWindow = nil
            toLeaveGridRect = nil

            return
        }
    }
    
    windowMovingOnScreen = getFocusedScreen()
    
    if appSettings.shakeToSnap && !isSwitcherUsed {
        let currentTime = Date().timeIntervalSince1970
        
        if lastShakeClearTime + shakeClearInterval >= currentTime {
            lastShakeTime = currentTime
            shakeMagnitudeCount = 0
        }
    }
    
    guard !isEditing,
          !isSnapResizing,
          !isQuickSnapping
    else { return }
    
    var subroleRef: CFTypeRef?
    AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef)
    
    let subrole = subroleRef as? String ?? "Unknown"
    
    if subrole != kAXStandardWindowSubrole {
        return
    }
    
    var roleRef: CFTypeRef?
    AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
    
    let role = roleRef as? String ?? "Unknown"
    
    if role != kAXWindowRole {
        debugLog("Element is not a window! Role: \(role), Subrole: \(subrole)")
        return
    }
    
    if NSEvent.pressedMouseButtons & 1 != 0 {
        isMovingAWindow = true
        checkSnapKeyOnWindowMoveStart()
        
        if appSettings.enableLayoutSwitcher && !isFitting,
           let screen = getFocusedScreen() {
            layoutSwitcherPanel.showActualMode(on: screen)
        }
    }

    let currentLayout = userLayouts.currentLayout

    switch currentLayout.layoutType {
        case .zone:
            if let hoveredSectionWindow = getHoveredSectionWindow() {
                toLeaveElement = element
                toLeaveSectionWindow = hoveredSectionWindow
            }
        case .grid:
            if isFitting {
                currentLayout.gridLayoutWindow?.updateSelectionToMousePosition()
                toLeaveElement = element
                toLeaveGridRect = currentLayout.gridLayoutWindow?.getSelectionAXRect()
            }
    }
    
    guard let windowId = getWindowID(from: element) else {
        debugLog("Failed to get window ID")
        return
    }
    
    let isPlaced = PlacedWindows.isPlaced(windowId: windowId)
    let originalSize = OriginalWindowProperties.getWindowSize(for: windowId)
    
    if isPlaced && !justDidMouseUp &&
        (!appSettings.onlyFallbackToPreviousSizeWithUserEvent || (NSEvent.pressedMouseButtons & 0x1) != 0)
    {
        if placedWindowMoveStartPosition == nil {
            placedWindowMoveStartPosition = position
        }
        
        if let startPosition = placedWindowMoveStartPosition {
            let distanceMoved = sqrt(pow(position.x - startPosition.x, 2) +
                                     pow(position.y - startPosition.y, 2))
            
            if distanceMoved > 10 {
                placedWindowMoveStartPosition = nil
                PlacedWindows.unplace(windowId: windowId)
                
                if appSettings.fallbackToPreviousSize {
                    if let originalSize,
                       case let (currentSize?, currentPosition?) = getWindowSizeAndPosition(from: windowId)
                    {
                        let mouseLocation = NSEvent.mouseLocation
                        let relativeX = (mouseLocation.x - currentPosition.x) / currentSize.width

                        let widthDifference = currentSize.width - originalSize.width
                        if widthDifference != 0 {
                            let newXPosition = mouseLocation.x - (originalSize.width * relativeX)
                            
                            resizeAndMoveWindow(element: element,
                                                newPosition: CGPoint(x: newXPosition, y: currentPosition.y),
                                                newSize: originalSize)
                        }
                    } else if let originalSize {
                        resizeWindow(element: element, newSize: originalSize)
                        debugLog("Window resized to original size!")
                    }
                }
            } else {
                return
            }
        }
    }
    
    justDidMouseUp = false
    placedWindowMoveStartPosition = nil
    
    if isPlaced {
        return
    }
    
    if appSettings.shakeToSnap && !isSwitcherUsed {
        let isSnapKeyPressed = isSnapKeyPressed()

        guard !isSnapKeyPressed else { return }
        
        let dependingPosition = NSEvent.mouseLocation
        let currentTime = Date().timeIntervalSince1970

        if let previousPosition = previousPosition, let previousTime = previousTime {
            let deltaTime = currentTime - previousTime
            let deltaPosition = CGPoint(x: dependingPosition.x - previousPosition.x, y: dependingPosition.y - previousPosition.y)
            let currentVelocity = CGPoint(x: deltaPosition.x / CGFloat(deltaTime), y: deltaPosition.y / CGFloat(deltaTime))

            if let previousVelocity = previousVelocity {
                let oppositeDirectionOnX = (currentVelocity.x > 0 && previousVelocity.x < 0) || (currentVelocity.x < 0 && previousVelocity.x > 0)
                let oppositeDirectionOnY = (currentVelocity.y > 0 && previousVelocity.y < 0) || (currentVelocity.y < 0 && previousVelocity.y > 0)
                
                let deltaVelocity = CGPoint(x: currentVelocity.x - previousVelocity.x, y: currentVelocity.y - previousVelocity.y)
                let acceleration = CGPoint(x: deltaVelocity.x / CGFloat(deltaTime), y: deltaVelocity.y / CGFloat(deltaTime))
                let accelerationMagnitude = sqrt(pow(acceleration.x, 2) + pow(acceleration.y, 2))

                if (oppositeDirectionOnX || oppositeDirectionOnY) && accelerationMagnitude > appSettings.shakeAccelerationThreshold && currentTime - lastShakeTime > shakeCoolDown {
                    shakeMagnitudeCount += 1
                    
                    if shakeMagnitudeCount >= ((100000 - appSettings.shakeAccelerationThreshold) / 10000) {
                        lastShakeTime = currentTime
                        
                        if appSettings.selectPerDesktopLayout {
                            if let layoutName = spaceLayoutPreferences.getCurrent() {
                                userLayouts.setCurrentLayout(name: layoutName)
                            }
                        }
                        
                        isFitting = !isFitting
                        if isFitting {
                            userLayouts.currentLayout.show()
                        } else {
                            userLayouts.currentLayout.hide()
                        }
                        
                        shakeMagnitudeCount = 0
                        lastShakeTime = currentTime
                        lastShakeClearTime = currentTime
                    }
                }
            }

            previousVelocity = currentVelocity
        }

        previousPosition = dependingPosition
        previousTime = currentTime
    }
}

func getWindowTitle(from axElement: AXUIElement?) -> String? {
    guard let axElement = axElement else {
        return nil
    }
    
    var titleRef: CFTypeRef?
    let result = AXUIElementCopyAttributeValue(axElement, kAXTitleAttribute as CFString, &titleRef)
    
    guard result == .success, let title = titleRef as? String else {
        debugLog("Failed to get window title, error code: \(result.rawValue)")
        return nil
    }
    
    return title
}

func getWindowDetails(element: AXUIElement) -> String {
    var details = "Window details: "
    
    var title: CFTypeRef?
    AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &title)
    if let windowTitle = title as? String {
        details += "Title: \(windowTitle)"
    } else {
        details += "Title: Unknown"
    }
    
    return details
}

func isElementResizable(element: AXUIElement) -> Bool {
    var resizable: DarwinBoolean = true
    AXUIElementIsAttributeSettable(element, kAXSizeAttribute as CFString, &resizable)
    return resizable.boolValue
}

func resizeAndMoveWindow(element: AXUIElement, newPosition: CGPoint, newSize: CGSize, retries: Int = 0, retryParent: Bool = false, useFallback: Bool = true) {
    if retryParent && !isElementResizable(element: element) {
        debugLog("Window is not resizable! Trying parent window...")
        
        var iterationCount = 0

        while iterationCount < 5 {
            iterationCount += 1
            
            var result: AXError
            var parentElementRef: CFTypeRef?
            
            result = AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parentElementRef)
            if result != .success { return }
            
            var subroleRef: CFTypeRef?
            result = AXUIElementCopyAttributeValue(parentElementRef as! AXUIElement, kAXSubroleAttribute as CFString, &subroleRef)
            if result != .success { return }
            let subrole = subroleRef as! String
            
            let parentElement = parentElementRef as! AXUIElement
            
            if subrole == kAXStandardWindowSubrole {
                return resizeAndMoveWindow(element: parentElement, newPosition: newPosition, newSize: newSize, retries: retries, useFallback: useFallback)
            }
        }
        
        return
    }
    
    /*
     * Fix macOS bug!
     * --------------
     * macOS has a bug, when you move & resize a window downward, the window is not being resized correctly.
     * This code fixes this buggy behavior of macOS 😇
     */
    if NSScreen.screens.count > 1 {
        var sizeValue = CGSize(width: newSize.width, height: newSize.height - 10)
        if let sizeAXValue = AXValueCreate(.cgSize, &sizeValue) {
            let result = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, sizeAXValue)
            
            if result != .success {
                debugLog("Failed to set window size, error code: \(result.rawValue)")
                debugLog(getWindowDetails(element: element))
            }
        }
    }
    
    var lastPositionResult: AXError = .success
    var lastSizeResult: AXError = .success
    
    for i in 0..<(retries == 0 ? 1 : retries) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (0.05 * Double(i))) { [element] in
            var sizeValue: CGSize
            
            var positionValue = newPosition
            if let positionAXValue = AXValueCreate(.cgPoint, &positionValue) {
                let result = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, positionAXValue)
                
                if result != .success {
                    debugLog("Failed to set window position, error code: \(result.rawValue)")
                    debugLog(getWindowDetails(element: element))
                }
            }
            
            sizeValue = newSize
            if let sizeAXValue = AXValueCreate(.cgSize, &sizeValue) {
                let result = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, sizeAXValue)
                
                if result != .success {
                    debugLog("Failed to set window size, error code: \(result.rawValue)")
                    debugLog(getWindowDetails(element: element))
                }
            }
        }
        
        if let windowId = getWindowID(from: element),
           case let (currentSize, currentPosition) = getWindowSizeAndPosition(from: windowId)
        {
            if currentSize == newSize && currentPosition == newPosition {
                return
            }
        } else {
            break
        }
    }
    
    var positionValue = newPosition
    if let positionAXValue = AXValueCreate(.cgPoint, &positionValue) {
        lastPositionResult = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, positionAXValue)
    }
    
    var sizeValue = newSize
    if let sizeAXValue = AXValueCreate(.cgSize, &sizeValue) {
        lastSizeResult = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, sizeAXValue)
    }

    if (lastPositionResult != .success || lastSizeResult != .success) && useFallback {
        debugLog("Snap operation failed (position: \(lastPositionResult.rawValue), size: \(lastSizeResult.rawValue)), attempting fallback with fresh window element...")
        
        if let freshElement = getFocusedWindowAXUIElement() {
            debugLog("Retrieved fresh window element by ID, retrying snap operation...")
            resizeAndMoveWindow(element: freshElement, newPosition: newPosition, newSize: newSize, retries: retries, retryParent: retryParent, useFallback: false)
            return
        }
        
        if let title = getWindowTitle(from: element) {
            var currentPosition: CGPoint?
            var positionRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionRef) == .success {
                var position: CGPoint = .zero
                AXValueGetValue(positionRef as! AXValue, AXValueType.cgPoint, &position)
                currentPosition = position
            }
            
            if let freshElementInfo = retrieveFreshWindowElementByTitle(title: title, approximatePosition: currentPosition) {
                debugLog("Retrieved fresh window element by title, retrying snap operation...")
                resizeAndMoveWindow(element: freshElementInfo.element, newPosition: newPosition, newSize: newSize, retries: retries, retryParent: retryParent, useFallback: false)
                return
            }
        }
        
        debugLog("Fallback failed: could not retrieve fresh window element")
    }
}

func getElementSizeAndPosition(element: AXUIElement) -> (size: CGSize, position: CGPoint)? {
    var result: AXError
    
    var sizeRef: CFTypeRef?
    result = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &sizeRef)
    if result != .success {
        debugLog("Failed to get window size, error code: \(result.rawValue)")
        return nil
    }
    let size = sizeRef as! CGSize
    
    var positionRef: CFTypeRef?
    result = AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionRef)
    if result != .success {
        debugLog("Failed to get window position, error code: \(result.rawValue)")
        return nil
    }
    let position = positionRef as! CGPoint
    
    return (size, position)
}

func getAXPosition(for window: NSWindow) -> CGPoint? {
    let windowId = CGWindowID(window.windowNumber)
    
    let windowList = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowId) as NSArray?
    
    guard let windowInfoList = windowList as? [[String: AnyObject]], let windowInfo = windowInfoList.first else {
        debugLog("Failed to retrieve window info")
        return nil
    }
    
    if let boundsDict = windowInfo[kCGWindowBounds as String] as? [String: CGFloat] {
        guard let x = boundsDict["X"], let y = boundsDict["Y"] else {
            debugLog("Failed to retrieve window bounds from bounds dict")
            return nil
        }
        
        let position = CGPoint(x: x, y: y)
        
        return position
    } else {
        debugLog("Failed to retrieve window bounds")
    }
    
    return nil
}

extension NSScreen {
    var axY: CGFloat {
        let toppestY = NSScreen.screens.first!.frame.origin.y + NSScreen.screens.first!.frame.height
        return toppestY - (frame.origin.y + frame.height)
    }
}

func moveWindowToMatch(element: AXUIElement, targetWindow: NSWindow, targetScreen: NSScreen? = nil, sectionConfig: SectionConfig? = nil, retries: Int = 10) {
    guard let position = getAXPosition(for: targetWindow) else { return }
    
    var newPosition: CGPoint = position
    var newSize: CGSize = targetWindow.frame.size
    
    if let targetScreen, let sectionConfig {
        let rect = sectionConfig.getAXRect(on: targetScreen)
        newPosition = rect.origin
        newSize = rect.size
    }
    
    resizeAndMoveWindow(element: element,
                        newPosition: newPosition,
                        newSize: newSize,
                        retries: retries)
}

func resizeWindow(element: AXUIElement, newSize: CGSize) {
    var sizeValue = newSize
    let sizeAXValue = AXValueCreate(.cgSize, &sizeValue)
    
    if let sizeAXValue = sizeAXValue {
        let result = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, sizeAXValue)
        
        if result != .success {
            debugLog("Failed to set window size, error code: \(result.rawValue) Retrying with fresh window element...")

            if let freshElement = getFocusedWindowAXUIElement() {
                debugLog("Retrieved fresh window element by ID, retrying resize operation...")
                resizeWindow(element: freshElement, newSize: newSize)
                return
            }
        }
    }
}

func retrieveFreshWindowElement(for windowId: UInt32) -> AXUIElement? {
    debugLog("Attempting to retrieve fresh window element for window ID: \(windowId)")
    
    let runningApps = NSWorkspace.shared.runningApplications.filter {
        $0.activationPolicy == .regular
    }
    
    for app in runningApps {
        let pid = app.processIdentifier as pid_t
        let appElement = AXUIElementCreateApplication(pid)
        
        var windowListRef: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowListRef)
        
        if result != .success { continue }
        
        guard let windowList = windowListRef as? [AXUIElement] else { continue }
        
        for window in windowList {
            if let currentWindowId = getWindowID(from: window), currentWindowId == windowId {
                debugLog("Successfully retrieved fresh window element for window ID: \(windowId)")
                return window
            }
        }
    }
    
    debugLog("Failed to retrieve fresh window element for window ID: \(windowId)")
    
    return nil
}

func retrieveFreshWindowElementByTitle(title: String, approximatePosition: CGPoint? = nil) -> (element: AXUIElement, windowId: UInt32)? {
    debugLog("Attempting to retrieve fresh window element by title: \(title)")
    
    let runningApps = NSWorkspace.shared.runningApplications.filter {
        $0.activationPolicy == .regular
    }
    
    var candidates: [(element: AXUIElement, windowId: UInt32, position: CGPoint?)] = []
    
    for app in runningApps {
        let pid = app.processIdentifier as pid_t
        let appElement = AXUIElementCreateApplication(pid)
        
        var windowListRef: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowListRef)
        
        if result != .success { continue }
        
        guard let windowList = windowListRef as? [AXUIElement] else { continue }
        
        for window in windowList {
            var titleValue: CFTypeRef?
            AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleValue)
            
            if let windowTitle = titleValue as? String, windowTitle == title {
                if let windowId = getWindowID(from: window) {
                    var positionRef: CFTypeRef?
                    var windowPosition: CGPoint?
                    if AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &positionRef) == .success {
                        var position: CGPoint = .zero
                        AXValueGetValue(positionRef as! AXValue, AXValueType.cgPoint, &position)
                        windowPosition = position
                    }
                    
                    candidates.append((element: window, windowId: windowId, position: windowPosition))
                }
            }
        }
    }
    
    if let approximatePosition = approximatePosition, !candidates.isEmpty {
        let closest = candidates.min { candidate1, candidate2 in
            guard let pos1 = candidate1.position, let pos2 = candidate2.position else {
                return candidate1.position != nil
            }
            let dist1 = sqrt(pow(pos1.x - approximatePosition.x, 2) + pow(pos1.y - approximatePosition.y, 2))
            let dist2 = sqrt(pow(pos2.x - approximatePosition.x, 2) + pow(pos2.y - approximatePosition.y, 2))
            return dist1 < dist2
        }
        
        if let match = closest {
            debugLog("Successfully retrieved fresh window element by title and position for: \(title)")
            return (element: match.element, windowId: match.windowId)
        }
    }
    
    if let first = candidates.first {
        debugLog("Successfully retrieved fresh window element by title for: \(title)")
        return (element: first.element, windowId: first.windowId)
    }
    
    debugLog("Failed to retrieve fresh window element by title: \(title)")
    
    return nil
}

func getFocusedWindowAXUIElement() -> AXUIElement? {
    guard let frontmostApp = NSWorkspace.shared.frontmostApplication else { return nil }
    
    let pid = frontmostApp.processIdentifier
    let focusedApp = AXUIElementCreateApplication(pid)
    
    var focusedWindow: AnyObject?
    let windowResult = AXUIElementCopyAttributeValue(focusedApp, kAXFocusedWindowAttribute as CFString, &focusedWindow)
    
    guard windowResult == .success else {
        debugLog("Failed to get focused window!")
        return nil
    }
    
    return focusedWindow as! AXUIElement?
}

func onMouseDragged(event: NSEvent) {
}

func onMouseUp(event: NSEvent) {
    guard macsyReady.isReady else { return }

    // Hide the layout switcher regardless of mode (actualMode or directMode).
    layoutSwitcherPanel.hide()

    movingWindowInfo = nil
    isMovingAWindow = false
    placedWindowMoveStartPosition = nil
    previousPosition = nil
    previousVelocity = nil
    previousTime = nil
    lastShakeTime = Date().timeIntervalSince1970 + 0.75

    guard !isQuickSnapping,
          isFitting
    else { return }

    if isEditing || isSnapResizing || isQuickSnapping {
        setIsFitting(false)
    }

    let currentLayout = userLayouts.currentLayout

    switch currentLayout.layoutType {
    case .zone:
        handleZoneMouseUp()
    case .grid:
        handleGridMouseUp()
    }

    draggedWindowElement = nil
    draggedWindowInitialPosition = nil
}

private func handleZoneMouseUp() {
    if let hoveredSectionWindow = getHoveredSectionWindow() {
        toLeaveSectionWindow = hoveredSectionWindow
    }

    // Mirror handleGridMouseUp: resolve the element from multiple fallback sources
    // so snap still works even if onWindowMoved didn't set toLeaveElement.
    toLeaveElement = toLeaveElement ?? draggedWindowElement ?? getFocusedWindowAXUIElement()

    guard let window = toLeaveElement else {
        setIsFitting(false)
        toLeaveElement = nil
        toLeaveSectionWindow = nil
        userLayouts.currentLayout.materializedLayoutWindow?.hide()
        return
    }
    guard let windowId = getWindowID(from: window) else {
        setIsFitting(false)
        toLeaveElement = nil
        toLeaveSectionWindow = nil
        userLayouts.currentLayout.materializedLayoutWindow?.hide()
        return
    }

    if let sectionWindow = toLeaveSectionWindow {
        if isFitting {
            OriginalWindowProperties.update(windowID: windowId)

            moveWindowToMatch(element: window, targetWindow: sectionWindow.window)

            if let (screenNumber, workspaceNumber) = SpaceLayoutPreferences.getCurrentScreenAndSpace() {
                PlacedWindows.place(windowId: windowId,
                                    screenNumber: screenNumber,
                                    workspaceNumber: workspaceNumber,
                                    layoutName: userLayouts.currentLayoutName,
                                    sectionNumber: sectionWindow.number,
                                    element: toLeaveElement!)
            }

            justDidMouseUp = true
        }

        setIsFitting(false)
        userLayouts.currentLayout.materializedLayoutWindow?.hide()
    } else {
        setIsFitting(false)
        toLeaveElement = nil
        toLeaveSectionWindow = nil
        userLayouts.currentLayout.materializedLayoutWindow?.hide()
    }
}

private func handleGridMouseUp() {
    let gridLayoutWindow = userLayouts.currentLayout.gridLayoutWindow

    gridLayoutWindow?.updateSelectionToMousePosition()
    toLeaveElement = toLeaveElement ?? draggedWindowElement ?? getFocusedWindowAXUIElement()
    toLeaveGridRect = gridLayoutWindow?.getSelectionAXRect()

    guard let window = toLeaveElement else {
        setIsFitting(false)
        toLeaveElement = nil
        toLeaveGridRect = nil
        gridLayoutWindow?.hide()
        return
    }
    guard let windowId = getWindowID(from: window) else {
        setIsFitting(false)
        toLeaveElement = nil
        toLeaveGridRect = nil
        gridLayoutWindow?.hide()
        return
    }
    guard let snapRect = toLeaveGridRect else {
        setIsFitting(false)
        toLeaveElement = nil
        toLeaveGridRect = nil
        gridLayoutWindow?.hide()
        return
    }

    if isFitting {
        OriginalWindowProperties.update(windowID: windowId)

        resizeAndMoveWindow(
            element: window,
            newPosition: snapRect.origin,
            newSize: snapRect.size,
            retries: 10
        )

        if let (screenNumber, workspaceNumber) = SpaceLayoutPreferences.getCurrentScreenAndSpace() {
            PlacedWindows.place(windowId: windowId,
                                screenNumber: screenNumber,
                                workspaceNumber: workspaceNumber,
                                layoutName: userLayouts.currentLayoutName,
                                sectionNumber: -1,
                                element: window)
        }

        justDidMouseUp = true
    }

    setIsFitting(false)
    toLeaveElement = nil
    toLeaveGridRect = nil
    gridLayoutWindow?.hide()
}

// MARK: - Window Cycling Functions

func cycleWindowsInZone(forward: Bool) {
    guard let focusedElement = getFocusedWindowAXUIElement(),
          let focusedWindowId = getWindowID(from: focusedElement) else {
        debugLog("No focused window found for cycling")
        return
    }
    
    // Check if the focused window is placed in a zone
    guard PlacedWindows.isPlaced(windowId: focusedWindowId) else {
        debugLog("Focused window is not placed in any zone")
        return
    }
    
    let windowsInZone = getWindowsInSameZone(as: focusedWindowId)
    
    // Need at least 2 windows to cycle
    guard windowsInZone.count > 1 else {
        debugLog("Not enough windows in zone to cycle (found \(windowsInZone.count))")
        return
    }
    
    // Find current window index
    guard let currentIndex = windowsInZone.firstIndex(where: { $0.windowId == focusedWindowId }) else {
        debugLog("Could not find current window in zone list")
        return
    }
    
    // Calculate next index
    let nextIndex: Int
    if forward {
        nextIndex = (currentIndex + 1) % windowsInZone.count
    } else {
        nextIndex = (currentIndex - 1 + windowsInZone.count) % windowsInZone.count
    }
    
    let targetWindow = windowsInZone[nextIndex]
    
    // Activate the target window
    activateWindow(element: targetWindow.element, windowId: targetWindow.windowId)
    
    debugLog("Cycled \(forward ? "forward" : "backward") to window \(targetWindow.windowId)")
}

func getWindowsInSameZone(as windowId: UInt32) -> [(windowId: UInt32, element: AXUIElement)] {
    guard let sectionNumber = PlacedWindows.windows[windowId],
          let layoutName = PlacedWindows.layouts[windowId],
          let screenNumber = PlacedWindows.screens[windowId],
          let workspaceNumber = PlacedWindows.workspaces[windowId] else {
        return []
    }
    
    var windowsInZone: [(windowId: UInt32, element: AXUIElement)] = []
    
    for (otherWindowId, otherSectionNumber) in PlacedWindows.windows {
        // Check if window is in the same zone (section, layout, screen, workspace)
        if otherSectionNumber == sectionNumber,
           PlacedWindows.layouts[otherWindowId] == layoutName,
           PlacedWindows.screens[otherWindowId] == screenNumber,
           PlacedWindows.workspaces[otherWindowId] == workspaceNumber,
           let element = PlacedWindows.elements[otherWindowId] {
            
            windowsInZone.append((windowId: otherWindowId, element: element))
        }
    }
    
    // Sort by window ID for consistent ordering
    windowsInZone.sort { $0.windowId < $1.windowId }
    
    return windowsInZone
}

func activateWindow(element: AXUIElement, windowId: UInt32) {
    // Get the application from the window element
    var pid: pid_t = 0
    let result = AXUIElementGetPid(element, &pid)
    
    guard result == .success else {
        debugLog("Failed to get PID for window \(windowId)")
        return
    }
    
    guard let app = NSRunningApplication(processIdentifier: pid) else {
        debugLog("Failed to get running application for PID \(pid)")
        return
    }
    
    // Activate the application and bring the window to front
    app.activate()
    
    // Use AX API to raise the specific window
    AXUIElementPerformAction(element, kAXRaiseAction as CFString)
    
    debugLog("Activated window \(windowId) in application \(app.localizedName ?? "Unknown")")
}

func presentingShortcut(_ shortcut: String) -> String {
    let formattedShortcut = shortcut
        .replacingOccurrences(of: "Command", with: "⌘")
        .replacingOccurrences(of: "Control", with: "⌃")
        .replacingOccurrences(of: "Option", with: "⌥")
        .replacingOccurrences(of: "Shift", with: "⇧")
    
    return formattedShortcut
}
