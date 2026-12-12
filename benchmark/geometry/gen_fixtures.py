"""Writes small synthetic PDFs that exercise text geometry edge cases.

usage: python3 -I gen_fixtures.py OUT_DIR
Each file uses base-14 Helvetica (no /Widths), so zpdf's standard 14
metrics and PDFKit's system Helvetica describe the same glyphs.
"""
import os, sys

SENTENCE = "The quick brown fox jumps over the lazy dog"


def pdf(path, content, media="[0 0 612 792]", extra_page="", form=None, extra_pages=""):
    objs = []
    objs.append("<< /Type /Catalog /Pages 2 0 R >>")
    objs.append(f"<< /Type /Pages /Kids [3 0 R] /Count 1{extra_pages} >>")
    xobj = " /XObject << /Fm1 6 0 R >>" if form else ""
    media_entry = f" /MediaBox {media}" if media else ""
    objs.append(f"<< /Type /Page /Parent 2 0 R{media_entry}{extra_page} "
                f"/Resources << /Font << /F1 5 0 R >>{xobj} >> /Contents 4 0 R >>")
    body = content.encode("latin-1")
    objs.append(b"<< /Length %d >>\nstream\n" % len(body) + body + b"\nendstream")
    objs.append("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")
    if form:
        fbody, fmatrix = form
        fb = fbody.encode("latin-1")
        objs.append((f"<< /Type /XObject /Subtype /Form /BBox [-1000 -1000 2000 2000] /Matrix {fmatrix} "
                     f"/Resources << /Font << /F1 5 0 R >> >> /Length {len(fb)} >>\nstream\n").encode() + fb + b"\nendstream")
    out = bytearray(b"%PDF-1.4\n")
    offsets = []
    for i, o in enumerate(objs, 1):
        offsets.append(len(out))
        data = o if isinstance(o, bytes) else o.encode("latin-1")
        out += f"{i} 0 obj\n".encode() + data + b"\nendobj\n"
    xref = len(out)
    out += f"xref\n0 {len(objs) + 1}\n0000000000 65535 f \n".encode()
    for off in offsets:
        out += f"{off:010d} 00000 n \n".encode()
    out += f"trailer\n<< /Size {len(objs) + 1} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n".encode()
    with open(path, "wb") as f:
        f.write(out)


def lines(y0, step, prefix="", n=6):
    return "".join(f"BT /F1 12 Tf {prefix}72 {y0 - i * step} Td ({SENTENCE}) Tj ET\n" for i in range(n))


def main(out):
    os.makedirs(out, exist_ok=True)
    pdf(f"{out}/plain.pdf", lines(700, 20))
    # Character spacing, word spacing, horizontal scale and rise.
    pdf(f"{out}/spacing.pdf",
        f"BT /F1 12 Tf 2 Tc 72 700 Td ({SENTENCE}) Tj ET\n"
        f"BT /F1 12 Tf 6 Tw 72 670 Td ({SENTENCE}) Tj ET\n"
        f"BT /F1 12 Tf 150 Tz 72 640 Td ({SENTENCE}) Tj ET\n"
        f"BT /F1 12 Tf 72 610 Td (Rise ) Tj 5 Ts (up) Tj -3 Ts ( down) Tj ET\n"
        f"BT /F1 12 Tf 72 580 Td [(The) -500 (quick) -250 (bro) 40 (wn) -1200 (fox)] TJ ET\n"
        f"BT /F1 10 Tf 14 TL 72 550 Td (First line) Tj T* (Second line) Tj (Third) ' ET\n")
    # Scaled and rotated text via cm and Tm.
    pdf(f"{out}/transforms.pdf",
        f"q 2 0 0 2 0 0 cm BT /F1 6 Tf 36 350 Td ({SENTENCE}) Tj ET Q\n"
        f"BT /F1 12 Tf 0.9659 0.2588 -0.2588 0.9659 72 500 Tm ({SENTENCE}) Tj ET\n"
        f"q 0 1 -1 0 300 100 cm BT /F1 12 Tf 0 0 Td ({SENTENCE}) Tj ET Q\n")
    # Page rotation, media box origin and crop box.
    pdf(f"{out}/rotate90.pdf", lines(700, 20), extra_page=" /Rotate 90")
    pdf(f"{out}/origin.pdf", lines(800, 20, n=5).replace("72 ", "172 "), media="[100 100 712 892]")
    pdf(f"{out}/crop.pdf", lines(700, 20), extra_page=" /CropBox [50 400 500 760]")
    # Boxes and rotation inherited from the page tree, negative rotation,
    # a crop box larger than the media box, and reversed box corners.
    pdf(f"{out}/inherit.pdf", lines(700, 20), media=None,
        extra_pages=" /MediaBox [0 0 612 792] /CropBox [36 36 576 756] /Rotate 270")
    pdf(f"{out}/negrotate.pdf", lines(700, 20), extra_page=" /Rotate -90")
    pdf(f"{out}/bigcrop.pdf", lines(700, 20), extra_page=" /CropBox [-100 -100 900 900]")
    pdf(f"{out}/reversed.pdf", lines(700, 20), media="[612 792 0 0]")
    # Text in a Form XObject placed with a matrix.
    pdf(f"{out}/form.pdf", "q 1 0 0 1 50 0 cm /Fm1 Do Q\n",
        form=(f"BT /F1 12 Tf 72 600 Td ({SENTENCE}) Tj ET", "[1 0 0 1 0 100]"))


if __name__ == "__main__":
    main(sys.argv[1])
