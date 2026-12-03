import Foundation
import CoreGraphics
import Carbon.HIToolbox

/// Turns phone gestures into CGEvents on the main display.
/// Coordinates from the phone are normalized (0...1) over the captured display.
final class MacInput {
    // Private state: synthetic shortcuts (ctrl-up, cmd-tab ...) must not leave modifiers stuck system-wide.
    private let source = CGEventSource(stateID: .privateState)
    private var lastClickTime = Date.distantPast
    private var lastClickPoint = CGPoint.zero
    private var clickCount = 1
    private var dragging = false

    private var bounds: CGRect { CGDisplayBounds(CGMainDisplayID()) }

    private func point(_ e: [String: Any]) -> CGPoint? {
        guard let x = num(e["x"]), let y = num(e["y"]) else { return nil }
        let b = bounds
        return CGPoint(x: b.minX + min(max(x, 0), 1) * b.width, y: b.minY + min(max(y, 0), 1) * b.height)
    }

    private func num(_ v: Any?) -> CGFloat? {
        if let d = v as? Double { return CGFloat(d) }
        if let i = v as? Int { return CGFloat(i) }
        if let n = v as? NSNumber { return CGFloat(n.doubleValue) }
        return nil
    }

    private var cursor: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    func handle(_ e: [String: Any]) {
        guard let kind = e["k"] as? String else { return }
        let right = (e["button"] as? String) == "right"
        switch kind {
        case "tap":
            guard let p = point(e) else { return }
            click(at: p, right: right)
        case "click":
            click(at: cursor, right: right)
        case "down":
            guard let p = point(e) else { return }
            post(.mouseMoved, at: p)
            dragging = true
            post(.leftMouseDown, at: p, clickState: 1)
        case "move":
            guard let p = point(e) else { return }
            post(dragging ? .leftMouseDragged : .mouseMoved, at: p)
        case "up":
            let p = point(e) ?? cursor
            post(.leftMouseUp, at: p, clickState: 1)
            dragging = false
        case "moveBy":
            let dx = num(e["dx"]) ?? 0, dy = num(e["dy"]) ?? 0
            let b = bounds
            var p = cursor
            p.x = min(max(p.x + dx, b.minX), b.maxX - 1)
            p.y = min(max(p.y + dy, b.minY), b.maxY - 1)
            post(dragging ? .leftMouseDragged : .mouseMoved, at: p)
        case "pressAtCursor":
            dragging = true
            post(.leftMouseDown, at: cursor, clickState: 1)
        case "releaseAtCursor":
            post(.leftMouseUp, at: cursor, clickState: 1)
            dragging = false
        case "scroll":
            // Scroll goes to the window under the pointer, so put the pointer under the finger first.
            if let p = point(e), !dragging, hypot(p.x - cursor.x, p.y - cursor.y) > 1 { post(.mouseMoved, at: p) }
            let dx = Int32((num(e["dx"]) ?? 0).rounded()), dy = Int32((num(e["dy"]) ?? 0).rounded())
            guard dx != 0 || dy != 0 else { return }
            if let ev = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
                ev.flags = []
                ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                ev.post(tap: .cghidEventTap)
            }
        case "text":
            if let s = e["s"] as? String { type(s) }
        case "key":
            guard let key = e["key"] as? String else { return }
            let mods = (e["mods"] as? [String]) ?? []
            press(key, mods: mods)
        default:
            break
        }
    }

    // MARK: mouse

    private func click(at p: CGPoint, right: Bool) {
        let now = Date()
        if !right, now.timeIntervalSince(lastClickTime) < 0.4,
           hypot(p.x - lastClickPoint.x, p.y - lastClickPoint.y) < 10 {
            clickCount = min(clickCount + 1, 3)
        } else {
            clickCount = 1
        }
        lastClickTime = now
        lastClickPoint = p
        post(.mouseMoved, at: p)
        if right {
            post(.rightMouseDown, at: p, clickState: 1, button: .right)
            post(.rightMouseUp, at: p, clickState: 1, button: .right)
        } else {
            post(.leftMouseDown, at: p, clickState: clickCount)
            post(.leftMouseUp, at: p, clickState: clickCount)
        }
    }

    private func post(_ type: CGEventType, at p: CGPoint, clickState: Int = 0, button: CGMouseButton = .left) {
        guard let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
        if clickState > 0 { ev.setIntegerValueField(.mouseEventClickState, value: Int64(clickState)) }
        // Never inherit modifier state: a ctrl left "held" by an earlier shortcut turns every click into a right-click.
        ev.flags = []
        ev.post(tap: .cghidEventTap)
    }

    // MARK: keyboard

    private func type(_ s: String) {
        // Newlines become Return presses; everything else is injected as unicode.
        let parts = s.components(separatedBy: "\n")
        for (i, part) in parts.enumerated() {
            if i > 0 { press("return", mods: []) }
            let utf16 = Array(part.utf16)
            var idx = 0
            while idx < utf16.count {
                let chunk = Array(utf16[idx..<min(idx + 16, utf16.count)])
                idx += chunk.count
                for down in [true, false] {
                    guard let ev = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                    ev.flags = []
                    chunk.withUnsafeBufferPointer { buf in
                        ev.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
                    }
                    ev.post(tap: .cghidEventTap)
                }
                usleep(2000)
            }
        }
    }

    private func press(_ key: String, mods: [String]) {
        guard let code = Self.keyCode(key) else {
            // Unknown named key: if it's a single character, type it with modifiers via unicode fallback.
            if mods.isEmpty { type(key) }
            return
        }
        var flags: CGEventFlags = []
        for m in mods {
            switch m {
            case "cmd": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "option": flags.insert(.maskAlternate)
            case "ctrl": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default: break
            }
        }
        if [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow].contains(Int(code)) {
            flags.insert(.maskNumericPad); flags.insert(.maskSecondaryFn)
        }
        for down in [true, false] {
            guard let ev = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { continue }
            ev.flags = flags
            ev.post(tap: .cghidEventTap)
        }
    }

    static func keyCode(_ key: String) -> CGKeyCode? {
        let named: [String: Int] = [
            "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space,
            "backspace": kVK_Delete, "delete": kVK_ForwardDelete, "esc": kVK_Escape, "escape": kVK_Escape,
            "left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow,
            "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
            "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6,
            "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
            "volup": kVK_VolumeUp, "voldown": kVK_VolumeDown, "mute": kVK_Mute,
        ]
        if let c = named[key.lowercased()] { return CGKeyCode(c) }
        let chars: [Character: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
            "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
            "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
            "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
            "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y,
            "z": kVK_ANSI_Z, "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
            "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8,
            "9": kVK_ANSI_9, "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket,
            "]": kVK_ANSI_RightBracket, ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma,
            ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash, "\\": kVK_ANSI_Backslash, "`": kVK_ANSI_Grave,
        ]
        if key.count == 1, let ch = key.lowercased().first, let c = chars[ch] { return CGKeyCode(c) }
        return nil
    }
}
