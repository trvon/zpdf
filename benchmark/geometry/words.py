"""Print zpdf word boxes for a page as JSON [[x0,y0,x1,y1],...].
usage: python3 -I words.py LIBZPDF FILE.pdf PAGE"""
import ctypes, json, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import grade
lib = ctypes.CDLL(sys.argv[1])
lib.zpdf_open.restype = ctypes.c_void_p
lib.zpdf_open.argtypes = [ctypes.c_char_p]
lib.zpdf_close.argtypes = [ctypes.c_void_p]
lib.zpdf_page_count.argtypes = [ctypes.c_void_p]
lib.zpdf_extract_words.restype = ctypes.POINTER(grade.CWord)
lib.zpdf_extract_words.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(ctypes.c_size_t)]
lib.zpdf_free_words.argtypes = [ctypes.POINTER(grade.CWord), ctypes.c_size_t]
words, _ = grade.zpdf_words(lib, sys.argv[2], int(sys.argv[3]))
print(json.dumps([w["box"] for w in words]))
