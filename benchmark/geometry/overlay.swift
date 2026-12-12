// Renders a PDF page (crop box, rotation applied) and draws word boxes
// given in user space, to check text geometry by eye.
// Usage: swift overlay.swift FILE.pdf PAGE BOXES.json OUT.png
// BOXES.json: [[x0,y0,x1,y1], ...]
import AppKit
import Foundation
import PDFKit

let a = CommandLine.arguments
guard a.count >= 5, let doc = PDFDocument(url: URL(fileURLWithPath: a[1])),
      let page = doc.page(at: Int(a[2])!),
      let data = FileManager.default.contents(atPath: a[3]),
      let boxes = try JSONSerialization.jsonObject(with: data) as? [[Double]] else { exit(2) }

let scale: CGFloat = 2
let crop = page.bounds(for: .cropBox)
let rotated = page.rotation % 180 != 0
let size = rotated ? CGSize(width: crop.height, height: crop.width) : crop.size
let img = NSImage(size: NSSize(width: size.width * scale, height: size.height * scale))
img.lockFocus()
let ctx = NSGraphicsContext.current!.cgContext
ctx.setFillColor(NSColor.white.cgColor)
ctx.fill(CGRect(origin: .zero, size: CGSize(width: size.width * scale, height: size.height * scale)))
ctx.scaleBy(x: scale, y: scale)
ctx.saveGState()
page.draw(with: .cropBox, to: ctx)
ctx.restoreGState()
// Same transform PDFKit uses for drawing: user space -> page view.
let t = page.transform(for: .cropBox)
ctx.concatenate(t)
ctx.setStrokeColor(NSColor.red.withAlphaComponent(0.8).cgColor)
ctx.setFillColor(NSColor.yellow.withAlphaComponent(0.25).cgColor)
ctx.setLineWidth(0.4)
for b in boxes where b.count == 4 {
    let r = CGRect(x: b[0], y: b[1], width: b[2] - b[0], height: b[3] - b[1])
    ctx.fill(r)
    ctx.stroke(r)
}
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: a[4]))
