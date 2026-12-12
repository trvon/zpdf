"""Grade zpdf word boxes against PDFKit (macOS) word boxes.

usage: python3 -I grade.py LIBZPDF PDFKIT_WORDS_BIN FILE.pdf [PAGES]

Each PDFKit word is matched to the nearest zpdf word with the same text
(within 3 em). For each matched word:
  x_ok: left and right edges within 0.15 em of PDFKit's.
  y_ok: PDFKit's (ink) box centre lies inside zpdf's (line) box and the
        heights are within 0.5x..2.5x of each other.
A page passes when >= 95% of matched words are x_ok and y_ok and at
least 80% of PDFKit's words were matched.
"""
import ctypes, json, subprocess, sys


class CWord(ctypes.Structure):
    _fields_ = [("x0", ctypes.c_double), ("y0", ctypes.c_double), ("x1", ctypes.c_double),
                ("y1", ctypes.c_double), ("text", ctypes.c_void_p), ("text_len", ctypes.c_size_t),
                ("font_size", ctypes.c_double)]


def zpdf_words(lib, path, page):
    h = lib.zpdf_open(path.encode())
    if not h:
        raise SystemExit("zpdf_open failed")
    n = ctypes.c_size_t()
    p = lib.zpdf_extract_words(h, page, ctypes.byref(n))
    out = []
    for i in range(n.value):
        w = p[i]
        out.append({"text": ctypes.string_at(w.text, w.text_len).decode("utf8", "replace"),
                    "box": [w.x0, w.y0, w.x1, w.y1], "em": w.font_size})
    if p:
        lib.zpdf_free_words(p, n)
    count = lib.zpdf_page_count(h)
    lib.zpdf_close(h)
    return out, count


def norm(t):
    return "".join(ch for ch in t if ch.isalnum()).lower()


def grade_page(lib, oracle, path, page):
    ref = json.loads(subprocess.check_output([oracle, path, str(page)]))
    got, _ = zpdf_words(lib, path, page)
    a = [norm(w["text"]) for w in ref["words"]]
    by_text = {}
    for g in got:
        by_text.setdefault(norm(g["text"]), []).append(g)
    matched = xo = yo = 0
    worst = []

    def centre(b):
        return ((b[0] + b[2]) / 2, (b[1] + b[3]) / 2)

    for r, key in zip(ref["words"], a):
        if not key or key not in by_text:
            continue
        rc = centre(r["box"])
        g = min(by_text[key], key=lambda c: (centre(c["box"])[0] - rc[0]) ** 2 + (centre(c["box"])[1] - rc[1]) ** 2)
        em = max(g["em"], 1e-6)
        gc = centre(g["box"])
        if ((gc[0] - rc[0]) ** 2 + (gc[1] - rc[1]) ** 2) ** 0.5 > 3 * em:
            # Same text far away: count as unmatched (wrong place).
            worst.append((99, r["text"], [round(v, 1) for v in r["box"]], [round(v, 1) for v in g["box"]]))
            continue
        matched += 1
        rx0, ry0, rx1, ry1 = r["box"]
        gx0, gy0, gx1, gy1 = g["box"]
        dx = max(abs(rx0 - gx0), abs(rx1 - gx1)) / em
        cy = (ry0 + ry1) / 2
        rh, gh = max(ry1 - ry0, 1e-6), max(gy1 - gy0, 1e-6)
        x_ok = dx <= 0.15
        y_ok = gy0 <= cy <= gy1 and 0.5 <= gh / rh <= 2.5
        xo += x_ok
        yo += y_ok
        if not (x_ok and y_ok):
            worst.append((round(dx, 2), r["text"], [round(v, 1) for v in r["box"]], [round(v, 1) for v in g["box"]]))
    total = len([x for x in a if x])
    cover = matched / total if total else 1.0
    ok = min(xo, yo) / matched if matched else 0.0
    return {"page": page, "ref_words": total, "matched": matched, "coverage": round(cover, 3),
            "x_ok": round(xo / matched, 3) if matched else 0, "y_ok": round(yo / matched, 3) if matched else 0,
            "pass": cover >= 0.8 and xo / max(matched, 1) >= 0.95 and yo / max(matched, 1) >= 0.95,
            "worst": sorted(worst, reverse=True)[:5]}


def main():
    lib = ctypes.CDLL(sys.argv[1])
    lib.zpdf_open.restype = ctypes.c_void_p
    lib.zpdf_open.argtypes = [ctypes.c_char_p]
    lib.zpdf_close.argtypes = [ctypes.c_void_p]
    lib.zpdf_page_count.argtypes = [ctypes.c_void_p]
    lib.zpdf_extract_words.restype = ctypes.POINTER(CWord)
    lib.zpdf_extract_words.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(ctypes.c_size_t)]
    lib.zpdf_free_words.argtypes = [ctypes.POINTER(CWord), ctypes.c_size_t]
    oracle, path = sys.argv[2], sys.argv[3]
    _, count = zpdf_words(lib, path, 0)
    pages = [int(x) for x in sys.argv[4].split(",")] if len(sys.argv) > 4 else list(range(min(count, 3)))
    results = [grade_page(lib, oracle, path, p) for p in pages]
    print(json.dumps({"file": path, "pages": results}))


if __name__ == "__main__":
    main()
