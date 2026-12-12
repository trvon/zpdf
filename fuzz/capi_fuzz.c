// libFuzzer harness over zpdf's C API: the calls yams' zyp plugin makes on untrusted PDFs.
#include <stddef.h>
#include <stdint.h>

typedef struct ZpdfDocument ZpdfDocument;

ZpdfDocument* zpdf_open_memory(const uint8_t* data, size_t len);
void zpdf_close(ZpdfDocument* doc);
int zpdf_page_count(ZpdfDocument* doc);
void zpdf_set_page_decompress_limit(ZpdfDocument* doc, size_t limit);
uint8_t* zpdf_extract_page(ZpdfDocument* doc, int page, size_t* out_len);
uint8_t* zpdf_extract_page_markdown(ZpdfDocument* doc, int page, size_t* out_len);
uint8_t* zpdf_extract_page_reading_order(ZpdfDocument* doc, int page, size_t* out_len);
void zpdf_free_buffer(uint8_t* ptr, size_t len);
int zpdf_get_page_info(ZpdfDocument* doc, int page, double* w, double* h, int* rot);

enum { kMaxPages = 16 };

static void take(uint8_t* buf, size_t len) {
    if (buf)
        zpdf_free_buffer(buf, len);
}

int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
    ZpdfDocument* doc = zpdf_open_memory(data, size);
    if (!doc)
        return 0;
    zpdf_set_page_decompress_limit(doc, 16u << 20);
    int pages = zpdf_page_count(doc);
    if (pages > kMaxPages)
        pages = kMaxPages;
    for (int p = 0; p < pages; ++p) {
        double w, h;
        int rot;
        (void)zpdf_get_page_info(doc, p, &w, &h, &rot);
        size_t len = 0;
        take(zpdf_extract_page(doc, p, &len), len);
        len = 0;
        take(zpdf_extract_page_markdown(doc, p, &len), len);
        len = 0;
        take(zpdf_extract_page_reading_order(doc, p, &len), len);
    }
    zpdf_close(doc);
    return 0;
}
