// MacsyZones, GPL-3.0. See LICENSE.
import Cocoa
import ApplicationServices

struct DragGeometry {
    let start: CGRect
    let down: CGPoint

    func translated(to frame: CGRect, pointer: CGPoint) -> Bool {
        let dx = frame.minX - start.minX
        let dy = frame.minY - start.minY
        let px = pointer.x - down.x
        let py = pointer.y - down.y

        // Text selection leaves the window fixed. Resizing can move its origin
        // but also changes its size. Ignore small amounts of pointer jitter.
        guard abs(start.width - frame.width) <= 1, abs(start.height - frame.height) <= 1,
              hypot(dx, dy) >= 4, hypot(px, py) >= 4, dx * px + dy * py > 0,
              frame.insetBy(dx: -12, dy: -12).contains(pointer) else { return false }

        // Allow for coalesced mouse events and a title bar clamped at the top.
        let slack = max(26, hypot(px, py) * 0.30)
        let clamped = py < dy && pointer.y < frame.minY + 34
        return abs(px - dx) <= slack && (abs(py - dy) <= slack || clamped)
    }
}

// Keep the normal AX path in charge. A single delayed check also covers
// pressing the snap key after dragging a window and pausing over a zone.
@MainActor
final class DragRecovery {
    static let shared = DragRecovery()

    private struct Target {
        let pid: pid_t
        let id: CGWindowID
        let geometry: DragGeometry

        init?(_ row: [String: Any], at down: CGPoint) {
            guard row[kCGWindowLayer as String] as? Int == 0,
                  let pid = row[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                  let id = row[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  frame.contains(down) else { return nil }
            self.pid = pid
            self.id = id
            self.geometry = DragGeometry(start: frame, down: down)
        }
    }

    // Allow for the existing 100 ms idle movement throttle.
    private let notificationGrace: TimeInterval = 0.125
    private var target: Target?
    private var lastNativeMove: TimeInterval = 0
    private var lastCheck: TimeInterval = 0
    private var recovered: AXUIElement?
    private var pending: DispatchWorkItem?

    func end() {
        pending?.cancel()
        pending = nil
        recovered = nil
        target = nil
        lastNativeMove = 0
        lastCheck = 0
    }

    func begin(_ event: NSEvent) {
        end()
        guard !isEditing, !isSnapResizing, !isQuickSnapping, appSettings.snapKey != "None",
              let cg = event.cgEvent else { return }

        // Use Quartz coordinates for both the pointer and the window bounds.
        let down = cg.location
        let id = CGWindowID(truncatingIfNeeded: cg.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent))
        if id != kCGNullWindowID,
           let row = (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.first {
            target = Target(row, at: down)
        }
        if target == nil,
           let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            target = rows.lazy.compactMap { Target($0, at: down) }.first
        }
    }

    func receivedMove(for element: AXUIElement) {
        guard let target, getWindowID(from: element) == target.id else { return }
        lastNativeMove = ProcessInfo.processInfo.systemUptime
    }

    func moved() {
        guard target != nil, isSnapKeyPressed(), !isEditing, !isSnapResizing, !isQuickSnapping else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastNativeMove > notificationGrace else { return }
        if recovered != nil {
            if now - lastCheck >= 1.0 / 60.0 { recover() }
            return
        }
        guard pending == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.pending = nil
            self?.recover()
        }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.045, execute: item)
    }

    private func recover() {
        lastCheck = ProcessInfo.processInfo.systemUptime
        guard lastCheck - lastNativeMove > notificationGrace, let target, macsyReady.isReady,
              !isEditing, !isSnapResizing, !isQuickSnapping, !isSwitcherUsed,
              NSEvent.pressedMouseButtons & 1 != 0, isSnapKeyPressed(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid,
              let pointer = CGEvent(source: nil)?.location else { return }
        let (size, position) = getWindowSizeAndPosition(from: target.id)
        guard let size, let position else { return }

        if recovered == nil {
            let frame = CGRect(origin: position, size: size)
            guard target.geometry.translated(to: frame, pointer: pointer),
                  let window = focusedWindow(for: target),
                  NSEvent.pressedMouseButtons & 1 != 0, isSnapKeyPressed() else { return }
            recovered = window
            draggedWindowElement = window
            WindowObserverManager.shared.refreshMovement(pid: target.pid, element: window, windowID: target.id)
        }

        guard let window = recovered, getWindowID(from: window) == target.id else { return }
        onWindowMoved(element: window, position: position)
    }

    private func focusedWindow(for target: Target) -> AXUIElement? {
        let app = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let window = value as! AXUIElement
        var role: CFTypeRef?
        guard getWindowID(from: window) == target.id,
              AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &role) == .success,
              role as? String == kAXStandardWindowSubrole, isElementResizable(element: window) else { return nil }
        return window
    }
}
