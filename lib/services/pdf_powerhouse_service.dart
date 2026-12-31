import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Rect, Offset;
import 'package:path_provider/path_provider.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart';
import '../models/document_file.dart';

/// Industrial-Strength PDF Powerhouse Service
/// Handles Digital Signatures, Page Merge/Split, Compression, and Text Extraction
/// with full password-protected PDF support.
class PdfPowerhouseService {
  /// Stamp a digital signature (transparent PNG) onto a target PDF page.
  /// When [stampRect] is omitted, computes a proportional bottom-right placement
  /// relative to the actual page dimensions (works for A4, Letter, Landscape, etc.).
  Future<String> stampSignature({
    required String pdfPath,
    required Uint8List signaturePngBytes,
    required int pageIndex,
    Rect? stampRect,
    String? password,
    String? outputCustomPath,
  }) async {
    final file = File(pdfPath);
    if (!await file.exists()) {
      throw Exception('Target PDF file does not exist.');
    }

    final inputBytes = await file.readAsBytes();
    final document = password != null && password.isNotEmpty
        ? PdfDocument(inputBytes: inputBytes, password: password)
        : PdfDocument(inputBytes: inputBytes);

    try {
      if (pageIndex < 0 || pageIndex >= document.pages.count) {
        throw Exception('Invalid page index: $pageIndex. Document has ${document.pages.count} pages.');
      }

      final targetPage = document.pages[pageIndex];
      final pageSize = targetPage.size;
      final resolvedRect = stampRect ??
          Rect.fromLTWH(
            (pageSize.width * 0.56).clamp(16.0, pageSize.width - 120.0),
            (pageSize.height * 0.80).clamp(16.0, pageSize.height - 60.0),
            (pageSize.width * 0.36).clamp(100.0, pageSize.width - 32.0),
            (pageSize.height * 0.11).clamp(48.0, 120.0),
          );

      final bitmap = PdfBitmap(signaturePngBytes);
      targetPage.graphics.drawImage(bitmap, resolvedRect);

      final savedBytes = await document.save();

      String outputPath;
      if (outputCustomPath != null) {
        outputPath = outputCustomPath;
      } else {
        // Save signed copy to persistent app documents storage (never ephemeral cacheDir)
        final appDir = await getApplicationDocumentsDirectory();
        final rawName = file.uri.pathSegments.last;
        final baseName = rawName.toLowerCase().endsWith('.pdf')
            ? rawName.substring(0, rawName.length - 4)
            : rawName;
        outputPath = '${appDir.path}/${baseName}_signed_${DateTime.now().millisecondsSinceEpoch}.pdf';
      }

      final outputFile = File(outputPath);
      await outputFile.writeAsBytes(savedBytes, flush: true);
      return outputPath;
    } finally {
      document.dispose();
    }
  }

  /// Merge multiple PDF files in sequential order into a single unified PDF.
  /// Preserves each source page's exact dimensions and orientation (no A4 clipping).
  Future<DocumentFile> mergePdfs({
    required List<String> inputPaths,
    Map<String, String>? passwords,
    String? mergedFileName,
    String? customOutputPath,
  }) async {
    if (inputPaths.length < 2) {
      throw Exception('At least 2 PDF files are required for merging.');
    }

    final outputPdf = PdfDocument();
    outputPdf.pageSettings.margins.all = 0;
    int totalPagesAdded = 0;

    try {
      for (final path in inputPaths) {
        final file = File(path);
        if (!await file.exists()) {
          throw Exception('File not found: ${file.uri.pathSegments.last}');
        }

        final bytes = await file.readAsBytes();
        final pwd = passwords?[path];
        final srcDoc = pwd != null && pwd.isNotEmpty
            ? PdfDocument(inputBytes: bytes, password: pwd)
            : PdfDocument(inputBytes: bytes);

        try {
          for (int i = 0; i < srcDoc.pages.count; i++) {
            final srcPage = srcDoc.pages[i];
            final pageSize = srcPage.size;
            final section = outputPdf.sections!.add();
            section.pageSettings.margins.all = 0;
            section.pageSettings.size = pageSize;
            section.pageSettings.orientation = pageSize.width > pageSize.height
                ? PdfPageOrientation.landscape
                : PdfPageOrientation.portrait;
            final newPage = section.pages.add();
            final template = srcPage.createTemplate();
            newPage.graphics.drawPdfTemplate(template, Offset.zero, pageSize);
            totalPagesAdded++;
          }
        } finally {
          srcDoc.dispose();
        }
      }

      if (totalPagesAdded == 0) {
        throw Exception('No pages found in the selected PDF files.');
      }

      final mergedBytes = await outputPdf.save();

      final finalName = mergedFileName ?? 'Merged_Document_${DateTime.now().millisecondsSinceEpoch}.pdf';
      final savedPath = customOutputPath ?? '${(await getApplicationDocumentsDirectory()).path}/$finalName';

      final mergedFile = File(savedPath);
      await mergedFile.writeAsBytes(mergedBytes, flush: true);

      return DocumentFile(
        path: savedPath,
        name: finalName,
        sizeInBytes: await mergedFile.length(),
        type: DocumentType.pdf,
        lastOpened: DateTime.now(),
      );
    } finally {
      outputPdf.dispose();
    }
  }

  /// Split/Extract specific 0-based [pageIndices] from a PDF and save as a new document.
  /// Preserves each source page's exact dimensions and orientation.
  Future<DocumentFile> extractPages({
    required String inputPath,
    required List<int> pageIndices,
    String? password,
    String? outputFileName,
    String? customOutputPath,
  }) async {
    final file = File(inputPath);
    if (!await file.exists()) {
      throw Exception('Source PDF does not exist.');
    }
    if (pageIndices.isEmpty) {
      throw Exception('Select at least one page to extract.');
    }

    final inputBytes = await file.readAsBytes();
    final srcDoc = password != null && password.isNotEmpty
        ? PdfDocument(inputBytes: inputBytes, password: password)
        : PdfDocument(inputBytes: inputBytes);
    final outputPdf = PdfDocument();
    outputPdf.pageSettings.margins.all = 0;

    try {
      int extractedCount = 0;
      for (final pageIndex in pageIndices) {
        if (pageIndex >= 0 && pageIndex < srcDoc.pages.count) {
          final srcPage = srcDoc.pages[pageIndex];
          final pageSize = srcPage.size;
          final section = outputPdf.sections!.add();
          section.pageSettings.margins.all = 0;
          section.pageSettings.size = pageSize;
          section.pageSettings.orientation = pageSize.width > pageSize.height
              ? PdfPageOrientation.landscape
              : PdfPageOrientation.portrait;
          final newPage = section.pages.add();
          final template = srcPage.createTemplate();
          newPage.graphics.drawPdfTemplate(template, Offset.zero, pageSize);
          extractedCount++;
        }
      }

      if (extractedCount == 0) {
        throw Exception('No valid pages matched the selected range (1-${srcDoc.pages.count}).');
      }

      final extractedBytes = await outputPdf.save();

      final name = outputFileName ?? 'Extracted_Pages_${DateTime.now().millisecondsSinceEpoch}.pdf';
      final savedPath = customOutputPath ?? '${(await getApplicationDocumentsDirectory()).path}/$name';

      final outputFile = File(savedPath);
      await outputFile.writeAsBytes(extractedBytes, flush: true);

      return DocumentFile(
        path: savedPath,
        name: name,
        sizeInBytes: await outputFile.length(),
        type: DocumentType.pdf,
        lastOpened: DateTime.now(),
      );
    } finally {
      srcDoc.dispose();
      outputPdf.dispose();
    }
  }

  /// Smart PDF Compressor: optimizes PDF streams and flattens redundant objects.
  Future<DocumentFile> compressPdf(
    String inputPath, {
    String? password,
    String? customOutputPath,
  }) async {
    final file = File(inputPath);
    if (!await file.exists()) {
      throw Exception('Target PDF does not exist.');
    }

    final originalBytes = await file.readAsBytes();
    final document = password != null && password.isNotEmpty
        ? PdfDocument(inputBytes: originalBytes, password: password)
        : PdfDocument(inputBytes: originalBytes);

    try {
      document.compressionLevel = PdfCompressionLevel.best;
      final compressedBytes = await document.save();

      final rawName = file.uri.pathSegments.last;
      final baseName = rawName.toLowerCase().endsWith('.pdf')
          ? rawName.substring(0, rawName.length - 4)
          : rawName;
      final name = '${baseName}_compressed_${DateTime.now().millisecondsSinceEpoch}.pdf';
      final savedPath = customOutputPath ?? '${(await getApplicationDocumentsDirectory()).path}/$name';

      final outputFile = File(savedPath);
      await outputFile.writeAsBytes(compressedBytes, flush: true);

      return DocumentFile(
        path: savedPath,
        name: name,
        sizeInBytes: await outputFile.length(),
        type: DocumentType.pdf,
        lastOpened: DateTime.now(),
      );
    } finally {
      document.dispose();
    }
  }

  /// Extract complete continuous text across all PDF pages for Liquid Responsive Mode & TTS.
  /// Throws explicitly on password/corruption errors so callers never show misleading blank pages.
  Future<List<String>> extractPagesText(String inputPath, {String? password}) async {
    final file = File(inputPath);
    if (!await file.exists()) {
      throw Exception('Target PDF file does not exist.');
    }

    final inputBytes = await file.readAsBytes();
    final document = password != null && password.isNotEmpty
        ? PdfDocument(inputBytes: inputBytes, password: password)
        : PdfDocument(inputBytes: inputBytes);

    try {
      final extractor = PdfTextExtractor(document);
      final List<String> pagesText = [];
      for (int i = 0; i < document.pages.count; i++) {
        final pageText = extractor.extractText(startPageIndex: i, endPageIndex: i);
        pagesText.add(pageText.trim());
      }
      return pagesText;
    } finally {
      document.dispose();
    }
  }
}
