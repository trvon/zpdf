//! Integration Tests for ZPDF
//!
//! Tests the full parsing and extraction pipeline using generated PDFs.

const std = @import("std");
const compat = @import("compat.zig");
const zpdf = @import("root.zig");
const testpdf = @import("testpdf.zig");

test "parse minimal PDF" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateMinimalPdf(allocator, "Hello World");
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    // Should have 1 page
    try std.testing.expectEqual(@as(usize, 1), doc.pageCount());
}

test "extract text from minimal PDF" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateMinimalPdf(allocator, "Test123");
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);

    try doc.extractText(0, compat.arrayListWriter(&output, allocator));

    // Should contain our test text
    try std.testing.expect(std.mem.indexOf(u8, output.items, "Test123") != null);
}

test "parse multi-page PDF" {
    const allocator = std.testing.allocator;

    const pages = &[_][]const u8{ "First Page", "Second Page", "Third Page" };
    const pdf_data = try testpdf.generateMultiPagePdf(allocator, pages);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    try std.testing.expectEqual(@as(usize, 3), doc.pageCount());
}

test "extract all text from multi-page PDF" {
    const allocator = std.testing.allocator;

    const pages = &[_][]const u8{ "PageA", "PageB" };
    const pdf_data = try testpdf.generateMultiPagePdf(allocator, pages);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);

    try doc.extractAllText(compat.arrayListWriter(&output, allocator));

    try std.testing.expect(std.mem.indexOf(u8, output.items, "PageA") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.items, "PageB") != null);
}

test "parse TJ operator PDF" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateTJPdf(allocator);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);

    try doc.extractText(0, compat.arrayListWriter(&output, allocator));

    // TJ with spacing should produce "Hello World" (with space from -200 adjustment)
    try std.testing.expect(std.mem.indexOf(u8, output.items, "Hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.items, "World") != null);
}

test "page info extraction" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateMinimalPdf(allocator, "Test");
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    const info = doc.getPageInfo(0);
    try std.testing.expect(info != null);

    // Should be letter size (612 x 792 points)
    try std.testing.expectApproxEqRel(@as(f64, 612), info.?.width, 0.1);
    try std.testing.expectApproxEqRel(@as(f64, 792), info.?.height, 0.1);
}

test "error tolerance - permissive mode" {
    const allocator = std.testing.allocator;

    // Create slightly malformed PDF
    const pdf_data = try testpdf.generateMinimalPdf(allocator, "Test");
    defer allocator.free(pdf_data);

    // Even with strict mode, a valid PDF should parse
    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.strict());
    defer doc.close();

    try std.testing.expectEqual(@as(usize, 1), doc.pageCount());
}

test "XRef parsing" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateMinimalPdf(allocator, "XRef Test");
    defer allocator.free(pdf_data);

    // Use arena for parsed objects (like real usage)
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var xref_table = try zpdf.xref.parseXRef(allocator, arena.allocator(), pdf_data);
    defer xref_table.deinit();

    // Should have entries for objects 1-5 (and 0 for free list)
    try std.testing.expect(xref_table.entries.count() >= 5);
}

test "content lexer tokens" {
    const content = "BT /F1 12 Tf (Hello) Tj ET";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var lexer = zpdf.interpreter.ContentLexer.init(arena.allocator(), content);

    // BT operator
    const t1 = (try lexer.next()).?;
    try std.testing.expect(t1 == .operator);
    try std.testing.expectEqualStrings("BT", t1.operator);

    // /F1 name
    const t2 = (try lexer.next()).?;
    try std.testing.expect(t2 == .name);

    // 12 number
    const t3 = (try lexer.next()).?;
    try std.testing.expect(t3 == .number);

    // Tf operator
    const t4 = (try lexer.next()).?;
    try std.testing.expect(t4 == .operator);

    // (Hello) string
    const t5 = (try lexer.next()).?;
    try std.testing.expect(t5 == .string);

    // Tj operator
    const t6 = (try lexer.next()).?;
    try std.testing.expect(t6 == .operator);

    // ET operator
    const t7 = (try lexer.next()).?;
    try std.testing.expect(t7 == .operator);
}

test "decompression - uncompressed passthrough" {
    const allocator = std.testing.allocator;
    const data = "Hello uncompressed";

    // With no filter, should return data as-is (allocated copy)
    const result = try zpdf.decompress.decompressStream(allocator, data, null, null);
    defer allocator.free(result);

    try std.testing.expectEqualStrings(data, result);
}

test "parse incremental PDF update" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateIncrementalPdf(allocator);
    defer allocator.free(pdf_data);

    // Parse the XRef table - should follow /Prev chain
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var xref_table = try zpdf.xref.parseXRef(allocator, arena.allocator(), pdf_data);
    defer xref_table.deinit();

    // Object 4 should point to the NEW offset (from incremental update)
    const obj4_entry = xref_table.get(4);
    try std.testing.expect(obj4_entry != null);

    // The object 4 entry should exist and be in_use
    try std.testing.expectEqual(zpdf.xref.XRefEntry.EntryType.in_use, obj4_entry.?.entry_type);

    // Find where "Updated Text" appears in the PDF (should be at higher offset than "Original Text")
    const orig_pos = std.mem.indexOf(u8, pdf_data, "Original Text");
    const upd_pos = std.mem.indexOf(u8, pdf_data, "Updated Text");

    try std.testing.expect(orig_pos != null);
    try std.testing.expect(upd_pos != null);

    // Updated Text should come after Original Text (it's in the incremental section)
    try std.testing.expect(upd_pos.? > orig_pos.?);

    // Object 4's offset should point to the updated version
    // The updated object 4 starts just before "Updated Text"
    try std.testing.expect(obj4_entry.?.offset > orig_pos.?);
}

test "isEncrypted returns false for normal PDF" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateMinimalPdf(allocator, "Not encrypted");
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    try std.testing.expect(!doc.isEncrypted());
}

test "isEncrypted returns true for encrypted PDF" {
    const allocator = std.testing.allocator;

    // Build a minimal PDF with /Encrypt in the trailer
    const pdf_data = try testpdf.generateEncryptedPdf(allocator);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();

    try std.testing.expect(doc.isEncrypted());
    try std.testing.expect(doc.isLocked());
}

test "encrypted PDFs that need no password" {
    // Written and encrypted by pypdf 7.4.2.
    const allocator = std.testing.allocator;
    inline for (.{ "rc4_40", "rc4_128", "aes_128", "aes_256_r5", "aes_256_r6" }) |name| {
        const doc = try zpdf.Document.openFromMemory(allocator, @embedFile("testdata/encrypted/" ++ name ++ ".pdf"), zpdf.ErrorConfig.strict());
        defer doc.close();
        try std.testing.expect(doc.isEncrypted());
        try std.testing.expect(!doc.isLocked());

        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(allocator);
        try doc.extractText(0, compat.arrayListWriter(&output, allocator));
        try std.testing.expect(std.mem.indexOf(u8, output.items, "Caf\u{e9} river ecology.") != null);
    }
}

test "a PDF that needs a password is locked" {
    const allocator = std.testing.allocator;
    const data = @embedFile("testdata/encrypted/password.pdf");
    try std.testing.expectError(error.EncryptedPdf, zpdf.Document.openFromMemory(allocator, data, zpdf.ErrorConfig.strict()));

    const doc = try zpdf.Document.openFromMemory(allocator, data, zpdf.ErrorConfig.default());
    defer doc.close();
    try std.testing.expect(doc.isLocked());
}

test "damaged encrypted PDFs do not crash" {
    const allocator = std.testing.allocator;
    var random = std.Random.DefaultPrng.init(1);
    inline for (.{ "rc4_40", "rc4_128", "aes_128", "aes_256_r5", "aes_256_r6" }) |name| {
        const good = @embedFile("testdata/encrypted/" ++ name ++ ".pdf");
        for (0..300) |_| {
            const data = try allocator.dupe(u8, good);
            defer allocator.free(data);
            for (0..3) |_| data[random.random().uintLessThan(usize, data.len)] = random.random().int(u8);
            const doc = zpdf.Document.openFromMemory(allocator, data, zpdf.ErrorConfig.default()) catch continue;
            defer doc.close();
            var output: std.ArrayList(u8) = .empty;
            defer output.deinit(allocator);
            if (doc.pageCount() > 0) doc.extractText(0, compat.arrayListWriter(&output, allocator)) catch continue;
        }
    }
}

test "an entry with an impossible generation is unused" {
    const allocator = std.testing.allocator;
    const good = try testpdf.generateMinimalPdf(allocator, "Still read");
    defer allocator.free(good);
    const data = try std.mem.replaceOwned(u8, allocator, good, "0000000000 65535 f", "0000000000 65536 n");
    defer allocator.free(data);
    const doc = try zpdf.Document.openFromMemory(allocator, data, zpdf.ErrorConfig.strict());
    defer doc.close();
    try std.testing.expectEqual(@as(usize, 1), doc.pageCount());
}

test "extract text from incremental PDF - gets updated content" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateIncrementalPdf(allocator);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();

    // Should have 1 page
    try std.testing.expectEqual(@as(usize, 1), doc.pageCount());

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);

    try doc.extractText(0, compat.arrayListWriter(&output, allocator));

    // Should extract "Updated Text" NOT "Original Text"
    // because incremental update replaced object 4
    try std.testing.expect(std.mem.indexOf(u8, output.items, "Updated") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.items, "Original") == null);
}

test "page tree tolerates leaf node without /Type" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generatePdfWithoutPageType(allocator, "NoTypeTest");
    defer allocator.free(pdf_data);

    // Should still open and report 1 page (Fix 2: /Type default inference)
    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();

    try std.testing.expectEqual(@as(usize, 1), doc.pageCount());

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    try doc.extractText(0, compat.arrayListWriter(&output, allocator));
    try std.testing.expect(std.mem.indexOf(u8, output.items, "NoTypeTest") != null);
}

test "inline image does not corrupt text extraction" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateInlineImagePdf(allocator);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    try doc.extractText(0, compat.arrayListWriter(&output, allocator));

    // Both text spans surrounding the inline image must be present (Fix 1: BI/EI skip)
    try std.testing.expect(std.mem.indexOf(u8, output.items, "Before") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.items, "After") != null);
}

// =========================================================================
// New feature integration tests
// =========================================================================

test "metadata extraction" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateMetadataPdf(allocator);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    const meta = doc.metadata();
    try std.testing.expect(meta.title != null);
    try std.testing.expectEqualStrings("Test Document", meta.title.?);
    try std.testing.expectEqualStrings("Test Author", meta.author.?);
    try std.testing.expectEqualStrings("Test Subject", meta.subject.?);
    try std.testing.expectEqualStrings("test, pdf, zpdf", meta.keywords.?);
    try std.testing.expectEqualStrings("TestGenerator", meta.creator.?);
    try std.testing.expectEqualStrings("zpdf", meta.producer.?);
}

test "metadata returns empty for PDF without Info dict" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateMinimalPdf(allocator, "No metadata");
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    const meta = doc.metadata();
    try std.testing.expect(meta.title == null);
    try std.testing.expect(meta.author == null);
}

test "outline extraction" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateOutlinePdf(allocator);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    const outline_items = try doc.getOutline(allocator);
    defer {
        for (outline_items) |item| {
            allocator.free(@constCast(item.title));
        }
        allocator.free(outline_items);
    }

    try std.testing.expectEqual(@as(usize, 1), outline_items.len);
    try std.testing.expectEqualStrings("Chapter 1", outline_items[0].title);
    try std.testing.expect(outline_items[0].page != null);
    try std.testing.expectEqual(@as(usize, 0), outline_items[0].page.?);
    try std.testing.expectEqual(@as(u32, 0), outline_items[0].level);
}

test "outline returns empty for PDF without outlines" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateMinimalPdf(allocator, "No outlines");
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    const outline_items = try doc.getOutline(allocator);
    defer allocator.free(outline_items);

    try std.testing.expectEqual(@as(usize, 0), outline_items.len);
}

test "link extraction" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateLinkPdf(allocator);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    const links = try doc.getPageLinks(0, allocator);
    defer zpdf.Document.freeLinks(allocator, links);

    try std.testing.expectEqual(@as(usize, 1), links.len);
    try std.testing.expect(links[0].uri != null);
    try std.testing.expectEqualStrings("https://example.com", links[0].uri.?);
    // Check rect
    try std.testing.expectApproxEqRel(@as(f64, 100), links[0].rect[0], 0.01);
    try std.testing.expectApproxEqRel(@as(f64, 690), links[0].rect[1], 0.01);
}

test "links returns empty for page without annotations" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateMinimalPdf(allocator, "No links");
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    const links = try doc.getPageLinks(0, allocator);
    defer allocator.free(links);

    try std.testing.expectEqual(@as(usize, 0), links.len);
}

test "form field extraction" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateFormFieldPdf(allocator);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();

    const fields = try doc.getFormFields(allocator);
    defer zpdf.Document.freeFormFields(allocator, fields);

    try std.testing.expectEqual(@as(usize, 2), fields.len);

    // Find text field
    var found_text = false;
    var found_button = false;
    for (fields) |f| {
        if (std.mem.eql(u8, f.name, "name")) {
            found_text = true;
            try std.testing.expect(f.field_type == .text);
            try std.testing.expect(f.value != null);
            try std.testing.expectEqualStrings("John Doe", f.value.?);
        }
        if (std.mem.eql(u8, f.name, "submit")) {
            found_button = true;
            try std.testing.expect(f.field_type == .button);
        }
    }
    try std.testing.expect(found_text);
    try std.testing.expect(found_button);
}

test "form fields returns empty for PDF without AcroForm" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateMinimalPdf(allocator, "No form");
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    const fields = try doc.getFormFields(allocator);
    defer allocator.free(fields);

    try std.testing.expectEqual(@as(usize, 0), fields.len);
}

test "text search" {
    const allocator = std.testing.allocator;

    const pages = &[_][]const u8{ "Hello World", "Goodbye World", "Hello Again" };
    const pdf_data = try testpdf.generateMultiPagePdf(allocator, pages);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();

    // Search for "Hello" - should find 2 matches
    const results = try doc.search(allocator, "Hello");
    defer zpdf.Document.freeSearchResults(allocator, results);

    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expectEqual(@as(usize, 0), results[0].page); // Page 0
    try std.testing.expectEqual(@as(usize, 2), results[1].page); // Page 2
}

test "text search case insensitive" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateMinimalPdf(allocator, "Hello World");
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();

    const results = try doc.search(allocator, "hello");
    defer zpdf.Document.freeSearchResults(allocator, results);

    try std.testing.expectEqual(@as(usize, 1), results.len);
}

test "text search no matches" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateMinimalPdf(allocator, "Hello World");
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();

    const results = try doc.search(allocator, "notfound");
    defer allocator.free(results);

    try std.testing.expectEqual(@as(usize, 0), results.len);
}

test "page labels" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generatePageLabelPdf(allocator);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    // Page 0 should be "i" (lowercase roman)
    const label0 = doc.getPageLabel(allocator, 0);
    defer if (label0) |l| allocator.free(l);
    try std.testing.expect(label0 != null);
    try std.testing.expectEqualStrings("i", label0.?);

    // Page 1 should be "ii"
    const label1 = doc.getPageLabel(allocator, 1);
    defer if (label1) |l| allocator.free(l);
    try std.testing.expect(label1 != null);
    try std.testing.expectEqualStrings("ii", label1.?);

    // Page 2 should be "1" (decimal, starting at 1)
    const label2 = doc.getPageLabel(allocator, 2);
    defer if (label2) |l| allocator.free(l);
    try std.testing.expect(label2 != null);
    try std.testing.expectEqualStrings("1", label2.?);
}

test "page labels returns null for PDF without PageLabels" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateMinimalPdf(allocator, "No labels");
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    const label = doc.getPageLabel(allocator, 0);
    try std.testing.expect(label == null);
}

// =========================================================================
// decodePdfString unit tests
// =========================================================================

test "decodePdfString - plain ASCII passthrough" {
    const allocator = std.testing.allocator;
    const result = try zpdf.decodePdfString(allocator, "Hello");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("Hello", result);
}

test "decodePdfString - empty string" {
    const allocator = std.testing.allocator;
    const result = try zpdf.decodePdfString(allocator, "");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("", result);
}

test "decodePdfString - UTF-16BE BOM simple ASCII" {
    const allocator = std.testing.allocator;
    // FE FF 0048 0069 = "Hi"
    const input = "\xFE\xFF\x00\x48\x00\x69";
    const result = try zpdf.decodePdfString(allocator, input);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("Hi", result);
}

test "decodePdfString - UTF-16BE with non-ASCII" {
    const allocator = std.testing.allocator;
    // FE FF 00E9 = "é" (U+00E9 → UTF-8: C3 A9)
    const input = "\xFE\xFF\x00\xE9";
    const result = try zpdf.decodePdfString(allocator, input);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("\xC3\xA9", result); // "é" in UTF-8
}

test "decodePdfString - UTF-16BE CJK character" {
    const allocator = std.testing.allocator;
    // FE FF 4E2D = "中" (U+4E2D → UTF-8: E4 B8 AD)
    const input = "\xFE\xFF\x4E\x2D";
    const result = try zpdf.decodePdfString(allocator, input);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("\xE4\xB8\xAD", result); // "中" in UTF-8
}

test "decodePdfString - PDFDocEncoding high byte" {
    const allocator = std.testing.allocator;
    // 0xE9 without BOM → Latin-1 "é" → UTF-8 C3 A9
    const input = "caf\xE9";
    const result = try zpdf.decodePdfString(allocator, input);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("caf\xC3\xA9", result);
}

test "decodePdfString - UTF-16BE Cafe with accent" {
    const allocator = std.testing.allocator;
    // FE FF 0043 0061 0066 00E9 = "Café"
    const input = "\xFE\xFF\x00\x43\x00\x61\x00\x66\x00\xE9";
    const result = try zpdf.decodePdfString(allocator, input);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("Caf\xC3\xA9", result);
}

// =========================================================================
// Nested outline tests
// =========================================================================

test "nested outline with levels and siblings" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateNestedOutlinePdf(allocator);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    const items = try doc.getOutline(allocator);
    defer {
        for (items) |item| allocator.free(@constCast(item.title));
        allocator.free(items);
    }

    // Should have 3 items: Part I (level 0), Section 1.1 (level 1), Part II (level 0)
    try std.testing.expectEqual(@as(usize, 3), items.len);

    try std.testing.expectEqualStrings("Part I", items[0].title);
    try std.testing.expectEqual(@as(u32, 0), items[0].level);
    try std.testing.expect(items[0].page != null);
    try std.testing.expectEqual(@as(usize, 0), items[0].page.?);

    try std.testing.expectEqualStrings("Section 1.1", items[1].title);
    try std.testing.expectEqual(@as(u32, 1), items[1].level);

    try std.testing.expectEqualStrings("Part II", items[2].title);
    try std.testing.expectEqual(@as(u32, 0), items[2].level);
    try std.testing.expect(items[2].page != null);
    try std.testing.expectEqual(@as(usize, 1), items[2].page.?); // GoTo → page 2
}

test "outline with UTF-16BE encoded title" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateUtf16BePdf(allocator);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    const items = try doc.getOutline(allocator);
    defer {
        for (items) |item| allocator.free(@constCast(item.title));
        allocator.free(items);
    }

    try std.testing.expectEqual(@as(usize, 1), items.len);
    // "Café" decoded from UTF-16BE
    try std.testing.expectEqualStrings("Caf\xC3\xA9", items[0].title);
}

// =========================================================================
// Multi-link and GoTo link tests
// =========================================================================

test "multiple links with URI and GoTo" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateMultiLinkPdf(allocator);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    const links = try doc.getPageLinks(0, allocator);
    defer zpdf.Document.freeLinks(allocator, links);

    // Should have 2 links (highlight annotation filtered out)
    try std.testing.expectEqual(@as(usize, 2), links.len);

    // First: URI link
    try std.testing.expect(links[0].uri != null);
    try std.testing.expectEqualStrings("https://example.org", links[0].uri.?);
    try std.testing.expect(links[0].dest_page == null);

    // Second: GoTo internal link → page 0
    try std.testing.expect(links[1].uri == null);
    try std.testing.expect(links[1].dest_page != null);
    try std.testing.expectEqual(@as(usize, 0), links[1].dest_page.?);
}

test "links out of range page returns error" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateMinimalPdf(allocator, "Test");
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    const result = doc.getPageLinks(999, allocator);
    try std.testing.expectError(error.PageNotFound, result);
}

// =========================================================================
// All form field types
// =========================================================================

test "all form field types: text, button, choice, signature" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateAllFormFieldsPdf(allocator);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();

    const fields = try doc.getFormFields(allocator);
    defer zpdf.Document.freeFormFields(allocator, fields);

    try std.testing.expectEqual(@as(usize, 4), fields.len);

    var found_text = false;
    var found_button = false;
    var found_choice = false;
    var found_sig = false;

    for (fields) |f| {
        if (std.mem.eql(u8, f.name, "email")) {
            found_text = true;
            try std.testing.expect(f.field_type == .text);
            try std.testing.expect(f.value != null);
            try std.testing.expectEqualStrings("user@example.com", f.value.?);
            try std.testing.expect(f.rect != null);
        }
        if (std.mem.eql(u8, f.name, "ok_button")) {
            found_button = true;
            try std.testing.expect(f.field_type == .button);
            try std.testing.expect(f.value == null);
            try std.testing.expect(f.rect == null);
        }
        if (std.mem.eql(u8, f.name, "country")) {
            found_choice = true;
            try std.testing.expect(f.field_type == .choice);
            try std.testing.expectEqualStrings("USA", f.value.?);
        }
        if (std.mem.eql(u8, f.name, "signature")) {
            found_sig = true;
            try std.testing.expect(f.field_type == .signature);
        }
    }

    try std.testing.expect(found_text);
    try std.testing.expect(found_button);
    try std.testing.expect(found_choice);
    try std.testing.expect(found_sig);
}

// =========================================================================
// Extended page label tests
// =========================================================================

test "page labels - uppercase roman" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateExtendedPageLabelPdf(allocator);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    // Page 0: uppercase roman → "I"
    const label0 = doc.getPageLabel(allocator, 0);
    defer if (label0) |l| allocator.free(l);
    try std.testing.expect(label0 != null);
    try std.testing.expectEqualStrings("I", label0.?);

    // Page 1: uppercase roman → "II"
    const label1 = doc.getPageLabel(allocator, 1);
    defer if (label1) |l| allocator.free(l);
    try std.testing.expect(label1 != null);
    try std.testing.expectEqualStrings("II", label1.?);
}

test "page labels - lowercase alpha" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateExtendedPageLabelPdf(allocator);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    // Page 2: alpha lowercase → "a"
    const label2 = doc.getPageLabel(allocator, 2);
    defer if (label2) |l| allocator.free(l);
    try std.testing.expect(label2 != null);
    try std.testing.expectEqualStrings("a", label2.?);
}

test "page labels - prefix and custom start" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateExtendedPageLabelPdf(allocator);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    // Page 3: decimal with prefix "App-" starting at 1 → "App-1"
    const label3 = doc.getPageLabel(allocator, 3);
    defer if (label3) |l| allocator.free(l);
    try std.testing.expect(label3 != null);
    try std.testing.expectEqualStrings("App-1", label3.?);

    // Page 4: → "App-2"
    const label4 = doc.getPageLabel(allocator, 4);
    defer if (label4) |l| allocator.free(l);
    try std.testing.expect(label4 != null);
    try std.testing.expectEqualStrings("App-2", label4.?);
}

test "page label out of range does not crash" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generatePageLabelPdf(allocator);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    // Page 999 doesn't exist, but getPageLabel may still compute a label
    // from the last range. What matters is it doesn't crash.
    const label = doc.getPageLabel(allocator, 999);
    if (label) |l| allocator.free(l);
}

// =========================================================================
// Image detection tests
// =========================================================================

test "image detection" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateImagePdf(allocator);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();

    const images = try doc.getPageImages(0, allocator);
    defer zpdf.Document.freeImages(allocator, images);

    try std.testing.expectEqual(@as(usize, 1), images.len);
    try std.testing.expectEqual(@as(u32, 640), images[0].width);
    try std.testing.expectEqual(@as(u32, 480), images[0].height);

    // CTM was "200 0 0 150 100 500 cm"
    try std.testing.expectApproxEqRel(@as(f64, 100), images[0].rect[0], 0.01);
    try std.testing.expectApproxEqRel(@as(f64, 500), images[0].rect[1], 0.01);
}

test "images returns empty for page without images" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateMinimalPdf(allocator, "No images");
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();

    const images = try doc.getPageImages(0, allocator);
    defer allocator.free(images);

    try std.testing.expectEqual(@as(usize, 0), images.len);
}

test "images out of range page returns error" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateMinimalPdf(allocator, "Test");
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    const result = doc.getPageImages(999, allocator);
    try std.testing.expectError(error.PageNotFound, result);
}

// =========================================================================
// Search edge cases
// =========================================================================

test "search empty query returns empty" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateMinimalPdf(allocator, "Hello World");
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();

    const results = try doc.search(allocator, "");
    defer allocator.free(results);

    try std.testing.expectEqual(@as(usize, 0), results.len);
}

test "search context contains surrounding text" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateMinimalPdf(allocator, "The quick brown fox jumps over the lazy dog");
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();

    const results = try doc.search(allocator, "fox");
    defer zpdf.Document.freeSearchResults(allocator, results);

    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqual(@as(usize, 0), results[0].page);
    // Context should contain the match
    try std.testing.expect(std.mem.indexOf(u8, results[0].context, "fox") != null);
}

test "search multiple matches on same page" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateMinimalPdf(allocator, "cat and cat and cat");
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();

    const results = try doc.search(allocator, "cat");
    defer zpdf.Document.freeSearchResults(allocator, results);

    try std.testing.expectEqual(@as(usize, 3), results.len);
    // All on page 0
    for (results) |r| {
        try std.testing.expectEqual(@as(usize, 0), r.page);
    }
}

// =========================================================================
// Metadata edge cases
// =========================================================================

test "metadata with partial fields" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateMetadataPdf(allocator);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.default());
    defer doc.close();

    const meta = doc.metadata();
    // creation_date and mod_date are not in our test PDF
    try std.testing.expect(meta.creation_date == null);
    try std.testing.expect(meta.mod_date == null);
    // But title, author etc. should be present
    try std.testing.expect(meta.title != null);
}

test "superscript positioning does not insert spurious newline" {
    const allocator = std.testing.allocator;

    const pdf_data = try testpdf.generateSuperscriptPdf(allocator);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    try doc.extractText(0, compat.arrayListWriter(&output, allocator));

    // All three text chunks must be present
    try std.testing.expect(std.mem.indexOf(u8, output.items, "Hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.items, "2") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.items, "World") != null);

    // No newline should appear between them: the 7-unit Y shift for the
    // superscript is below the threshold max(7,12)*0.7=8.4 (Fix 8)
    try std.testing.expect(std.mem.indexOf(u8, output.items, "\n") == null);
}

// =========================================================================
// Memory bounds
// =========================================================================

test "a form drawn many times is decompressed once per page" {
    const allocator = std.testing.allocator;
    const uses = 200;
    const padding = 64 * 1024;
    const pdf_data = try testpdf.generateRepeatedFormPdf(allocator, uses, padding);
    defer allocator.free(pdf_data);

    var peak = testpdf.PeakAllocator{ .child = allocator };
    const doc = try zpdf.Document.openFromMemory(peak.allocator(), pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    const before = peak.live;
    peak.peak = before;
    try doc.extractText(0, compat.arrayListWriter(&output, allocator));

    // The form is still drawn on every use.
    try std.testing.expectEqual(@as(usize, uses), std.mem.count(u8, output.items, "FormText"));
    try std.testing.expect(std.mem.indexOf(u8, output.items, "PageText") != null);
    // One decompressed copy, not one per use (that would be ~12.8 MB).
    try std.testing.expect(peak.peak - before < 4 * padding);
}

test "page decompress limit skips oversized forms but keeps page text" {
    const allocator = std.testing.allocator;
    const pdf_data = try testpdf.generateRepeatedFormPdf(allocator, 3, 64 * 1024);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();
    doc.page_decompress_limit = 16 * 1024;

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    try doc.extractText(0, compat.arrayListWriter(&output, allocator));
    try std.testing.expect(std.mem.indexOf(u8, output.items, "PageText") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.items, "FormText") == null);
}

test "page over the decompress limit yields no text and no error" {
    const allocator = std.testing.allocator;
    const pdf_data = try testpdf.generateRepeatedFormPdf(allocator, 1, 16);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();
    doc.page_decompress_limit = 8;

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    try doc.extractText(0, compat.arrayListWriter(&output, allocator));
    try std.testing.expectEqual(@as(usize, 0), output.items.len);
}

test "page extraction invariants under random forms and limits" {
    const allocator = std.testing.allocator;
    const page_text = "BT\n/F1 12 Tf\n100 700 Td\n(PageText) Tj\nET\n";
    const form_text = "BT\n/F1 12 Tf\n100 600 Td\n(FormText) Tj\nET\n";
    var prng = std.Random.DefaultPrng.init(0xF0F0);
    const r = prng.random();

    for (0..300) |_| {
        const uses = r.uintAtMost(usize, 40);
        const padding = r.uintAtMost(usize, 8192);
        const content_len = page_text.len + uses * "/Fm1 Do\n".len;
        const form_len = form_text.len + padding;
        const need = content_len + if (uses > 0) form_len else 0;
        const limit: ?usize = switch (r.uintLessThan(u8, 4)) {
            0 => null, // unlimited
            1 => need, // exactly enough
            2 => r.uintLessThan(usize, content_len + 1), // too small for the content
            else => r.uintAtMost(usize, 2 * need + 1),
        };

        const pdf_data = try testpdf.generateRepeatedFormPdf(allocator, uses, padding);
        defer allocator.free(pdf_data);
        var peak = testpdf.PeakAllocator{ .child = allocator };
        const doc = try zpdf.Document.openFromMemory(peak.allocator(), pdf_data, zpdf.ErrorConfig.permissive());
        defer doc.close();
        if (limit) |l| doc.page_decompress_limit = l;

        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(allocator);
        const before = peak.live;
        peak.peak = before;
        try doc.extractText(0, compat.arrayListWriter(&output, allocator));

        const forms = std.mem.count(u8, output.items, "FormText");
        const has_page = std.mem.indexOf(u8, output.items, "PageText") != null;
        const l = limit orelse std.math.maxInt(usize);

        // A form is cached per page: drawn on every use or not at all.
        try std.testing.expect(forms == 0 or forms == uses);
        if (l < content_len) {
            try std.testing.expectEqual(@as(usize, 0), output.items.len);
        } else {
            try std.testing.expect(has_page);
        }
        if (l >= need) try std.testing.expectEqual(uses, forms);
        // Scratch holds the page content and one copy of the form, plus fixed overhead.
        try std.testing.expect(peak.peak - before <= need + 256 * 1024);

        // With exactly enough budget the text matches the unlimited run.
        if (limit != null and l == need) {
            const doc2 = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
            defer doc2.close();
            var unlimited: std.ArrayList(u8) = .empty;
            defer unlimited.deinit(allocator);
            try doc2.extractText(0, compat.arrayListWriter(&unlimited, allocator));
            try std.testing.expectEqualStrings(unlimited.items, output.items);
        }
    }
}

test "page decompress limit applies to the bounds path" {
    const allocator = std.testing.allocator;
    const pdf_data = try testpdf.generateRepeatedFormPdf(allocator, 2, 16);
    defer allocator.free(pdf_data);
    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();

    const all = try doc.extractTextWithBounds(0, allocator);
    defer zpdf.Document.freeTextSpans(allocator, all);
    try std.testing.expect(all.len > 0);

    doc.page_decompress_limit = 8; // smaller than the page content
    const none = try doc.extractTextWithBounds(0, allocator);
    defer zpdf.Document.freeTextSpans(allocator, none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

/// Run every page extraction path over a one-page PDF built from `content`.
/// Fuzz regressions: these must return (any result) without a panic.
fn extractAllModes(content: []const u8) !void {
    const allocator = std.testing.allocator;
    const pdf_data = try testpdf.generateContentPdf(allocator, content);
    defer allocator.free(pdf_data);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    doc.extractText(0, compat.arrayListWriter(&output, allocator)) catch {};

    if (doc.extractTextWithBounds(0, allocator)) |spans| {
        zpdf.Document.freeTextSpans(allocator, spans);
    } else |_| {}
    if (doc.extractTextStructured(0, allocator)) |text| allocator.free(text) else |_| {}
    if (doc.extractMarkdown(0, allocator)) |md| allocator.free(md) else |_| {}
    if (doc.getPageImages(0, allocator)) |images| {
        zpdf.Document.freeImages(allocator, images);
    } else |_| {}
}

test "text operators with non-number operands do not crash" {
    // Fuzz inputs: Tm/Td/TD/Tf/cm read operands as numbers while the lexer
    // had produced a name, string, hex string or array (root.zig:2150, :2161).
    try extractAllModes("BT /F1 /F1 Tf /a (b) Td (x) Tj ET");
    try extractAllModes("BT /F1 12 Tf 1 0 0 1 /x (y) Tm (x) Tj ET");
    try extractAllModes("BT /F1 12 Tf 1 0 0 1 <41> [1] Tm (x) Tj ET");
    try extractAllModes("BT /F1 12 Tf [1] <41> TD (x) Tj ET");
    try extractAllModes("/a /b (c) <44> [1] /f cm");
}

test "huge font size and position do not crash any extraction mode" {
    const allocator = std.testing.allocator;
    // A 400-digit number parses to +inf.
    var huge: [400]u8 = undefined;
    @memset(&huge, '9');

    const content = try std.fmt.allocPrint(allocator, "BT /F1 {s} Tf {s} -{s} Td (x) Tj ET", .{ &huge, &huge, &huge });
    defer allocator.free(content);
    try extractAllModes(content);
}

test "object stream entries past u32 resolve to null" {
    // Fuzz input (pagetree.zig:120): an object stream header pair with an
    // object number above maxInt(u32) was @intCast to u32. An xref type 2
    // entry naming an object stream past u32 had the same cast.
    const pagetree = @import("pagetree.zig");
    const xref = @import("xref.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const content = "4294967296 0 (x)";
    const data = std.fmt.comptimePrint(
        "1 0 obj\n<< /Type /ObjStm /N 1 /First 13 /Length {d} >>\nstream\n{s}\nendstream\nendobj\n",
        .{ content.len, content },
    );

    var table = xref.XRefTable.init(allocator);
    try table.entries.put(1, .{ .offset = 0, .gen_or_index = 0, .entry_type = .in_use });
    try table.entries.put(2, .{ .offset = 1, .gen_or_index = 0, .entry_type = .compressed });
    try table.entries.put(3, .{ .offset = 1 << 40, .gen_or_index = 0, .entry_type = .compressed });
    var cache = std.AutoHashMap(u32, zpdf.Object).init(allocator);

    const in_stream = try pagetree.resolveRef(allocator, data, &table, .{ .num = 2, .gen = 0 }, &cache);
    try std.testing.expect(in_stream == .null);
    const far_stream = try pagetree.resolveRef(allocator, data, &table, .{ .num = 3, .gen = 0 }, &cache);
    try std.testing.expect(far_stream == .null);
}

test "page labels with negative /Nums keys or /St do not crash" {
    const allocator = std.testing.allocator;
    const pdf_data = try testpdf.generatePageLabelPdf(allocator);
    defer allocator.free(pdf_data);
    // Same length, so the xref offsets stay valid.
    const from = "[0 << /S /r >> 2 << /S /D >>]";
    const to = "[-1<< /S /r >> 2 << /St -9>>]";
    const at = std.mem.indexOf(u8, pdf_data, from).?;
    @memcpy(pdf_data[at..][0..to.len], to);

    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();
    for (0..3) |page| {
        if (doc.getPageLabel(allocator, page)) |label| allocator.free(label);
    }
}

/// The C API, linked into this test binary through the export in capi.zig.
const capi = struct {
    const Document = opaque {};
    extern fn zpdf_open_memory(data: [*]const u8, len: usize) ?*Document;
    extern fn zpdf_close(handle: ?*Document) void;
    extern fn zpdf_page_count(handle: ?*Document) c_int;
    extern fn zpdf_extract_page(handle: ?*Document, page_num: c_int, out_len: *usize) ?[*]u8;
    extern fn zpdf_free_buffer(ptr: ?[*]u8, len: usize) void;
};

comptime {
    _ = @import("capi.zig");
}

test "C API extracts the same text from several threads at once" {
    const allocator = std.testing.allocator;
    const doc_count = 4;
    const thread_count = 8;
    const rounds = 25;

    var pdfs: [doc_count][]u8 = undefined;
    var built: usize = 0;
    defer for (pdfs[0..built]) |pdf| allocator.free(pdf);
    var expected: [doc_count][]u8 = undefined;
    var expected_built: usize = 0;
    defer for (expected[0..expected_built]) |text| allocator.free(text);

    for (0..doc_count) |d| {
        var pages: [3][]const u8 = undefined;
        var page_bufs: [3][32]u8 = undefined;
        for (0..3) |p| pages[p] = try std.fmt.bufPrint(&page_bufs[p], "Document {d} page {d}", .{ d, p });
        pdfs[d] = try testpdf.generateMultiPagePdf(allocator, &pages);
        built += 1;
        expected[d] = try capiExtractAllPages(allocator, pdfs[d]);
        expected_built += 1;
        try std.testing.expect(std.mem.indexOf(u8, expected[d], pages[2]) != null);
    }

    const Worker = struct {
        fn run(docs: *const [doc_count][]u8, want: *const [doc_count][]u8, first: usize, mismatches: *usize) void {
            for (0..rounds) |r| {
                const d = (first + r) % doc_count;
                const got = capiExtractAllPages(std.testing.allocator, docs[d]) catch {
                    mismatches.* += 1;
                    continue;
                };
                defer std.testing.allocator.free(got);
                if (!std.mem.eql(u8, got, want[d])) mismatches.* += 1;
            }
        }
    };
    var mismatches: [thread_count]usize = @splat(0);
    {
        // Join every worker started, also when a later spawn fails: they
        // use this test's stack.
        var threads: [thread_count]std.Thread = undefined;
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        while (started < thread_count) : (started += 1) {
            threads[started] = try std.Thread.spawn(.{}, Worker.run, .{ &pdfs, &expected, started, &mismatches[started] });
        }
    }
    for (mismatches) |m| try std.testing.expectEqual(@as(usize, 0), m);
}

/// Opens pdf through the C API and returns its pages' text joined by '\n'.
fn capiExtractAllPages(allocator: std.mem.Allocator, pdf: []const u8) ![]u8 {
    const handle = capi.zpdf_open_memory(pdf.ptr, pdf.len) orelse return error.OpenFailed;
    defer capi.zpdf_close(handle);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const pages: usize = @intCast(capi.zpdf_page_count(handle));
    for (0..pages) |p| {
        var len: usize = 0;
        const text = capi.zpdf_extract_page(handle, @intCast(p), &len) orelse return error.ExtractFailed;
        defer capi.zpdf_free_buffer(text, len);
        try out.appendSlice(allocator, text[0..len]);
        try out.append(allocator, '\n');
    }
    return out.toOwnedSlice(allocator);
}

fn expectContentText(content: []const u8, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    const pdf_data = try testpdf.generateContentPdf(allocator, content);
    defer allocator.free(pdf_data);
    const doc = try zpdf.Document.openFromMemory(allocator, pdf_data, zpdf.ErrorConfig.permissive());
    defer doc.close();
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    try doc.extractText(0, compat.arrayListWriter(&output, allocator));
    try std.testing.expectEqualStrings(expected, std.mem.trim(u8, output.items, " \n"));
}

test "words placed with Td and Tm are separated" {
    // Helvetica: "you" is 1.612 em wide, "for" 1.167 em.
    try expectContentText("BT /F1 10 Tf 50 700 Td (you) Tj 19 0 Td (did) Tj ET", "you did");
    // The size is in the matrix, and the baseline runs up the page.
    try expectContentText("BT /F1 1 Tf 0 10 -10 0 50 100 Tm (you) Tj 0 10 -10 0 50 119 Tm (did) Tj ET", "you did");
    // Each word has its own text object under its own transform.
    try expectContentText("q 1 0 0 1 50 700 cm BT /F1 10 Tf (you) Tj ET Q q 1 0 0 1 69 700 cm BT /F1 10 Tf (did) Tj ET Q", "you did");
    // Another table cell to the left.
    try expectContentText("BT /F1 10 Tf 200 700 Td (right) Tj -150 0 Td (left) Tj ET", "right left");
}

test "a sideways move does not hide the next line" {
    try expectContentText("BT /F1 10 Tf 50 700 Td (you) Tj 19 0 Td (for) Tj -19 -12 Td (your) Tj ET", "you for\nyour");
}

test "Q brings the font back" {
    // Without the font of "you" the gap after it is unknown.
    try expectContentText("BT /F1 10 Tf 50 700 Td q /F9 9 Tf Q (you) Tj 19 0 Td (did) Tj ET", "you did");
}

test "parts of one word stay together" {
    // Kerning by Td, and a space that is shown.
    try expectContentText("BT /F1 10 Tf 50 700 Td (you) Tj 15.5 0 Td (r) Tj ET", "your");
    try expectContentText("BT /F1 10 Tf 50 700 Td (you ) Tj 18.9 0 Td (did) Tj ET", "you did");
    // Letter spacing is part of the advance.
    try expectContentText("BT /F1 10 Tf 3 Tc 50 700 Td (you) Tj 25.1 0 Td (r) Tj ET", "your");
}
