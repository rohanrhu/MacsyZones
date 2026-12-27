#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Exercise the production geometry without requiring Accessibility or posting input.
{
    echo "import Cocoa"
    sed -n '/^struct DragGeometry {/,/^}/p' "$root/MacsyZones/DragRecovery.swift"
    cat <<'SWIFT'
let start = CGRect(x: 100, y: 200, width: 500, height: 320)
let down = CGPoint(x: 350, y: 216)
let drag = DragGeometry(start: start, down: down)

func check(_ name: String, _ frame: CGRect, _ x: CGFloat, _ y: CGFloat, _ expected: Bool) {
    precondition(drag.translated(to: frame, pointer: CGPoint(x: x, y: y)) == expected, name)
}

check("translation", start.offsetBy(dx: 120, dy: 60), 470, 276, true)
check("display left of main", start.offsetBy(dx: -900, dy: 15), -550, 231, true)
check("display above main", start.offsetBy(dx: 500, dy: -800), 850, -584, true)
check("coalesced event", start.offsetBy(dx: 50, dy: 0), 410, 216, true)
check("text selection", start, 410, 216, false)
check("top left resize", CGRect(x: 90, y: 190, width: 510, height: 330), 340, 206, false)
check("jitter", start.offsetBy(dx: 2, dy: 2), 352, 218, false)
check("opposite direction", start.offsetBy(dx: 45, dy: 0), 305, 216, false)
check("unrelated translation", start.offsetBy(dx: 10, dy: 10), 500, 416, false)
print("Drag geometry checks passed")
SWIFT
} | /usr/bin/swift -
