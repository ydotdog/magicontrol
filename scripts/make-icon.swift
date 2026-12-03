import AppKit
let s: CGFloat = 1024
let img = NSImage(size: NSSize(width: s, height: s))
img.lockFocus()
let ctx = NSGraphicsContext.current!.cgContext
let cs = CGColorSpaceCreateDeviceRGB()
let g = CGGradient(colorsSpace: cs, colors: [NSColor(red: 0.62, green: 0.45, blue: 1, alpha: 1).cgColor, NSColor(red: 0.30, green: 0.17, blue: 0.85, alpha: 1).cgColor] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])
NSColor.white.setStroke(); NSColor.white.withAlphaComponent(0.18).setFill()
let laptop = NSBezierPath(roundedRect: NSRect(x: 190, y: 400, width: 520, height: 340), xRadius: 34, yRadius: 34)
laptop.lineWidth = 36; laptop.fill(); laptop.stroke()
let base = NSBezierPath(roundedRect: NSRect(x: 140, y: 330, width: 620, height: 44), xRadius: 22, yRadius: 22)
NSColor.white.setFill(); base.fill()
let phone = NSBezierPath(roundedRect: NSRect(x: 600, y: 230, width: 250, height: 440), xRadius: 50, yRadius: 50)
NSColor(red: 0.36, green: 0.22, blue: 0.9, alpha: 1).setFill(); phone.fill()
phone.lineWidth = 36; NSColor.white.setStroke(); phone.stroke()
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
let png = rep.representation(using: .png, properties: [:])!
try! png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
