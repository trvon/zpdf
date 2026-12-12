// Reference word boxes from macOS PDFKit, for grading zpdf text geometry.
// Usage: swift pdfkit_words.swift FILE.pdf PAGE   (PAGE is 0-based)
// Prints JSON: {"page", "media":[x0,y0,x1,y1], "crop":[...], "rotation",
// "words":[{"text","box":[x0,y0,x1,y1]}]} in PDF user space (y up).
import Foundation
import PDFKit

let args = CommandLine.arguments
guard args.count >= 3, let doc = PDFDocument(url: URL(fileURLWithPath: args[1])),
      let pageIndex = Int(args[2]), let page = doc.page(at: pageIndex) else {
    FileHandle.standardError.write("usage: pdfkit_words FILE PAGE\n".data(using: .utf8)!)
    exit(2)
}

func arr(_ r: CGRect) -> [Double] {
    [Double(r.minX), Double(r.minY), Double(r.maxX), Double(r.maxY)]
}

let text = (page.string ?? "") as NSString
var words: [[String: Any]] = []
var current = ""
var box = CGRect.null
var lastMaxX: CGFloat = 0

func flush() {
    if !current.isEmpty && !box.isNull {
        words.append(["text": current, "box": arr(box)])
    }
    current = ""
    box = .null
}

// Boxes come from one-character selections: on some pages
// characterBounds(at:) is shifted against page.string, selections are not.
var i = 0
while i < text.length {
    guard let sel = page.selection(for: NSRange(location: i, length: 1)) else { i += 1; continue }
    let ch = text.substring(with: NSRange(location: i, length: 1))
    let b = sel.bounds(for: page)
    if ch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        flush()
    } else if b.width > 0 || b.height > 0 {
        // Split on a horizontal gap (columns without whitespace), a move
        // backwards or a new line.
        let em = max(b.height, 1)
        if !box.isNull && (b.minX < box.minX - 1 || b.minX > lastMaxX + 0.6 * em
            || abs(b.midY - box.midY) > max(b.height, box.height)) {
            flush()
        }
        box = box.isNull ? b : box.union(b)
        lastMaxX = b.maxX
        current += ch
    }
    i += 1
}
flush()

let out: [String: Any] = [
    "page": pageIndex,
    "media": arr(page.bounds(for: .mediaBox)),
    "crop": arr(page.bounds(for: .cropBox)),
    "rotation": page.rotation,
    "words": words,
]
let data = try JSONSerialization.data(withJSONObject: out, options: [])
print(String(data: data, encoding: .utf8)!)
