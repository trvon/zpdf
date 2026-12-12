// Prints each page's media box, crop box and rotation as PDFKit sees them.
// usage: pdfkit_geom FILE.pdf [max_pages]  -> JSON array
import Foundation
import PDFKit

let a = CommandLine.arguments
guard a.count >= 2, let doc = PDFDocument(url: URL(fileURLWithPath: a[1])) else { exit(2) }
let maxPages = a.count > 2 ? Int(a[2]) ?? 60 : 60
var out: [[String: Any]] = []
for i in 0..<min(doc.pageCount, maxPages) {
    guard let p = doc.page(at: i) else { continue }
    func box(_ r: CGRect) -> [Double] { [r.minX, r.minY, r.maxX, r.maxY].map { Double($0) } }
    out.append(["page": i, "media": box(p.bounds(for: .mediaBox)), "crop": box(p.bounds(for: .cropBox)), "rotation": p.rotation])
}
let data = try JSONSerialization.data(withJSONObject: out)
FileHandle.standardOutput.write(data)
