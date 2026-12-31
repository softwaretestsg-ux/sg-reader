import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Rect;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:archive/archive.dart';
import 'package:xml/xml.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart';
import '../models/document_file.dart';

/// Describes where an edited document save actually persisted.
class SaveOutcome {
  final bool savedToOriginal;
  final String savedPath;
  final String targetKind; // 'original_uri', 'original_path', or 'copy_only'

  const SaveOutcome({
    required this.savedToOriginal,
    required this.savedPath,
    required this.targetKind,
  });

  String get userMessage => savedToOriginal
      ? 'Saved directly to the original file.'
      : 'Saved a copy in SG Reader storage (original file is read-only).';
}

/// Represents a single PowerPoint slide along with its exact archive path (e.g. ppt/slides/slide3.xml).
class PptxSlideData {
  final String archivePath;
  final int slideNumber;
  final List<String> lines;

  PptxSlideData({
    required this.archivePath,
    required this.slideNumber,
    required this.lines,
  });
}

class DocumentService {
  static const String _recentDocsKey = 'recent_documents_v1';
  static const MethodChannel _channel = MethodChannel('com.socialgoogol.sgreader/open_file');

  /// Checks whether Android All Files Access / Storage permission is granted.
  /// Fails closed (`false`) on platform errors so permission checks are never bypassed silently.
  Future<bool> hasStoragePermission() async {
    try {
      if (!Platform.isAndroid) return true;
      final result = await _channel.invokeMethod<bool>('hasStoragePermission');
      return result ?? false;
    } catch (e) {
      debugPrint('Error checking storage permission: $e');
      return false;
    }
  }

  /// Requests Android All Files Access / Storage permission from system settings.
  Future<void> requestStoragePermission() async {
    if (!Platform.isAndroid) return;
    await _channel.invokeMethod('requestStoragePermission');
  }

  /// Picks a document reliably across all Android versions.
  /// Prefers native SAF document picker to retain persistable read/write/delete permissions
  /// and genuine storage paths, falling back to FilePicker if needed.
  Future<DocumentFile?> pickDocument() async {
    // 1. Try native platform picker on Android (captures real path & persistable URI)
    try {
      if (Platform.isAndroid) {
        final nativeMap = await _channel.invokeMethod<Map>('pickDocument');
        if (nativeMap != null) {
          final map = Map<String, dynamic>.from(nativeMap);
          final filePath = map['path'] as String?;
          final originalPath = map['originalPath'] as String?;
          final uriStr = map['uri'] as String?;
          final fileName = map['name'] as String? ?? 'Document';
          final mimeType = map['mimeType'] as String?;
          final size = (map['sizeInBytes'] as num?)?.toInt() ?? 0;

          if (filePath != null && await File(filePath).exists()) {
            // Use full 3-layer detection (extension -> MIME -> magic bytes)
            final docType = DocumentFile.detectType(filePath, mimeType: mimeType);
            final doc = DocumentFile(
              path: filePath,
              originalPath: (originalPath != null && originalPath.isNotEmpty) ? originalPath : null,
              uri: (uriStr != null && uriStr.isNotEmpty) ? uriStr : null,
              name: fileName,
              sizeInBytes: size > 0 ? size : await File(filePath).length(),
              type: docType,
              lastOpened: DateTime.now(),
            );
            await saveRecentDocument(doc);
            return doc;
          }
        }
        return null;
      }
    } catch (e) {
      debugPrint('Native picker exception, falling back to FilePicker: $e');
    }

    // 2. Fallback to FilePicker (collision-safe persistent storage copy)
    final result = await FilePicker.platform.pickFiles(
      type: FileType.any,
      withData: true,
    );

    if (result == null || result.files.isEmpty) {
      return null;
    }

    final pickedFile = result.files.single;
    final sanitizedName = _sanitizeFileName(pickedFile.name);
    final originalPath = pickedFile.path;

    final appDir = await getApplicationDocumentsDirectory();
    final bucket = (DateTime.now().microsecondsSinceEpoch ^ sanitizedName.hashCode).toRadixString(16);
    final safeDir = Directory('${appDir.path}/imported_docs/$bucket');
    if (!await safeDir.exists()) {
      await safeDir.create(recursive: true);
    }
    final safeFile = File('${safeDir.path}/$sanitizedName');

    if (pickedFile.bytes != null && pickedFile.bytes!.isNotEmpty) {
      await safeFile.writeAsBytes(pickedFile.bytes!, flush: true);
    } else if (originalPath != null && originalPath.isNotEmpty) {
      final original = File(originalPath);
      if (!await original.exists()) {
        throw Exception('Selected file could not be accessed.');
      }
      await original.copy(safeFile.path);
    } else {
      throw Exception('Selected file did not provide readable content.');
    }

    final length = await safeFile.length();
    final docType = DocumentFile.detectType(safeFile.path);

    final doc = DocumentFile(
      path: safeFile.path,
      originalPath: originalPath,
      name: sanitizedName,
      sizeInBytes: length,
      type: docType,
      lastOpened: DateTime.now(),
    );

    await saveRecentDocument(doc);
    return doc;
  }

  /// Writes edited [bytes] to a persistent path AND attempts to write back to the user's
  /// original file via Android SAF ContentResolver URI or writable `originalPath`.
  /// Always reports truthfully whether the original file or a copy was written.
  Future<SaveOutcome> persistEditedDocument(
    DocumentFile doc,
    Uint8List bytes, {
    String? overrideFileName,
  }) async {
    final targetName = _sanitizeFileName(overrideFileName ?? doc.name);
    final bool renamingFormat = overrideFileName != null && overrideFileName != doc.name;

    // 1. Write to working copy path (or persistent app docs dir if renaming/copying)
    File localFile;
    if (renamingFormat) {
      final appDir = await getApplicationDocumentsDirectory();
      final outDir = Directory('${appDir.path}/saved_documents');
      if (!await outDir.exists()) {
        await outDir.create(recursive: true);
      }
      localFile = File('${outDir.path}/$targetName');
    } else {
      localFile = File(doc.path);
      if (!await localFile.parent.exists()) {
        await localFile.parent.create(recursive: true);
      }
    }
    await localFile.writeAsBytes(bytes, flush: true);

    // If changing file extension (e.g. .xls -> .xlsx), do NOT overwrite the original .xls file with .xlsx bytes
    if (renamingFormat) {
      return SaveOutcome(
        savedToOriginal: false,
        savedPath: localFile.path,
        targetKind: 'copy_only',
      );
    }

    // 2. On Android, attempt safe write-back to original URI / originalPath
    if (Platform.isAndroid &&
        ((doc.uri != null && doc.uri!.isNotEmpty) ||
            (doc.originalPath != null && doc.originalPath!.isNotEmpty))) {
      try {
        final raw = await _channel.invokeMethod<Map>('writeFileBack', {
          'sourcePath': localFile.path,
          'originalPath': doc.originalPath,
          'uri': doc.uri,
        });
        if (raw != null) {
          final map = Map<String, dynamic>.from(raw);
          final savedTo = map['savedTo'] as String? ?? 'copy_only';
          final path = map['path'] as String? ?? localFile.path;
          if (savedTo == 'original_uri' || savedTo == 'original_path') {
            return SaveOutcome(savedToOriginal: true, savedPath: path, targetKind: savedTo);
          }
        }
      } catch (e) {
        debugPrint('Write-back to original failed, keeping saved copy: $e');
      }
    } else if (doc.originalPath == null && doc.uri == null) {
      // File already lives in app-owned storage (e.g. scanned, merged, created in-app)
      return SaveOutcome(
        savedToOriginal: true,
        savedPath: localFile.path,
        targetKind: 'original_path',
      );
    }

    // 3. Ensure copy survives cache eviction by mirroring into app documents if currently inside cache
    String persistentPath = localFile.path;
    try {
      final appDir = await getApplicationDocumentsDirectory();
      if (!localFile.path.startsWith(appDir.path)) {
        final outDir = Directory('${appDir.path}/saved_documents');
        if (!await outDir.exists()) {
          await outDir.create(recursive: true);
        }
        final copyFile = File('${outDir.path}/$targetName');
        await copyFile.writeAsBytes(bytes, flush: true);
        persistentPath = copyFile.path;
      }
    } catch (e) {
      debugPrint('Failed mirroring edited copy to persistent storage: $e');
    }

    return SaveOutcome(
      savedToOriginal: false,
      savedPath: persistentPath,
      targetKind: 'copy_only',
    );
  }

  /// Saves recent document entry
  Future<void> saveRecentDocument(DocumentFile doc) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      List<DocumentFile> recents = await getRecentDocuments();

      recents.removeWhere((item) => item.path == doc.path);
      recents.insert(0, doc);

      if (recents.length > 25) {
        recents = recents.sublist(0, 25);
      }

      final rawJsonList = recents.map((item) => jsonEncode(item.toJson())).toList();
      await prefs.setStringList(_recentDocsKey, rawJsonList);
    } catch (e) {
      debugPrint('Error saving recent document: $e');
    }
  }

  /// Retrieves list of recent documents that still exist on disk
  Future<List<DocumentFile>> getRecentDocuments() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final rawList = prefs.getStringList(_recentDocsKey) ?? [];

      final List<DocumentFile> list = [];
      for (final raw in rawList) {
        try {
          final map = jsonDecode(raw) as Map<String, dynamic>;
          final path = map['path'] as String?;
          if (path != null && await File(path).exists()) {
            list.add(DocumentFile.fromJson(map));
          }
        } catch (e) {
          debugPrint('Skipping malformed recent document entry: $e');
        }
      }
      return list;
    } catch (e) {
      debugPrint('Error reading recent documents: $e');
      return [];
    }
  }

  /// Clears all recent documents history
  Future<void> clearRecentDocuments() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_recentDocsKey);
  }

  /// Removes a single recent document entry from history by path
  Future<void> removeRecentDocument(String filePath) async {
    final prefs = await SharedPreferences.getInstance();
    final List<DocumentFile> recents = await getRecentDocuments();
    recents.removeWhere((item) => item.path == filePath);

    final rawJsonList = recents.map((item) => jsonEncode(item.toJson())).toList();
    await prefs.setStringList(_recentDocsKey, rawJsonList);
  }

  /// Permanently deletes document from device storage using ONLY exact tracked paths/URIs.
  /// Never deletes arbitrary files by bare filename in public directories.
  Future<bool> deleteDocumentPermanently(DocumentFile doc) async {
    bool deleted = false;

    // 1. Delete primary file path
    try {
      final f = File(doc.path);
      if (await f.exists()) {
        await f.delete();
        deleted = true;
      }
    } catch (e) {
      debugPrint('Could not delete primary file ${doc.path}: $e');
    }

    // 2. Delete original source path if different
    if (doc.originalPath != null && doc.originalPath != doc.path) {
      try {
        final orig = File(doc.originalPath!);
        if (await orig.exists()) {
          await orig.delete();
          deleted = true;
        }
      } catch (e) {
        debugPrint('Could not delete original file ${doc.originalPath}: $e');
      }
    }

    // 3. Request native Android ContentResolver / DocumentsContract / MediaStore deletion (exact URI/path only)
    try {
      if (Platform.isAndroid) {
        final nativeResult = await _channel.invokeMethod<bool>('deleteFilePermanently', {
          'path': doc.path,
          'originalPath': doc.originalPath,
          'uri': doc.uri,
        });
        if (nativeResult == true) {
          deleted = true;
        }
      }
    } catch (e) {
      debugPrint('Native platform deletion channel notice: $e');
    }

    // 4. Remove from Recent Documents
    await removeRecentDocument(doc.path);
    if (doc.originalPath != null) {
      await removeRecentDocument(doc.originalPath!);
    }

    return deleted;
  }

  /// Permanently deletes a list of documents from device storage (Batch Deletion)
  Future<int> deleteMultipleDocumentsPermanently(List<DocumentFile> docs) async {
    int count = 0;
    for (final doc in docs) {
      final success = await deleteDocumentPermanently(doc);
      if (success) count++;
    }
    return count;
  }

  // ==========================================
  // 1. PDF OPERATIONS (ANNOTATE / REDACT WITH PASSWORD SUPPORT)
  // ==========================================

  /// Adds an annotation, note, or endorsement stamp to a PDF document and saves it.
  /// Supports password-protected PDFs via optional [password].
  Future<void> addPdfAnnotation(
    String filePath, {
    required int pageIndex,
    required String text,
    String position = 'top',
    String author = 'Social Googol Verified',
    String? password,
  }) async {
    final file = File(filePath);
    final bytes = await file.readAsBytes();
    final document = password != null && password.isNotEmpty
        ? PdfDocument(inputBytes: bytes, password: password)
        : PdfDocument(inputBytes: bytes);

    try {
      if (pageIndex >= 0 && pageIndex < document.pages.count) {
        final page = document.pages[pageIndex];
        final font = PdfStandardFont(PdfFontFamily.helvetica, 12, style: PdfFontStyle.bold);
        final subFont = PdfStandardFont(PdfFontFamily.helvetica, 9);
        final accentColor = PdfColor(176, 74, 36); // #B04A24 Terracotta
        final textColor = PdfColor(31, 25, 19);

        final double pageWidth = page.size.width;
        final double pageHeight = page.size.height;
        final double bannerWidth = (pageWidth - 60).clamp(100.0, 800.0);
        const double bannerHeight = 38;
        const double x = 30;
        final double y = position == 'top' ? 24 : (pageHeight - bannerHeight - 24);

        page.graphics.drawRectangle(
          brush: PdfSolidBrush(PdfColor(254, 248, 243)),
          pen: PdfPen(accentColor, width: 1.5),
          bounds: Rect.fromLTWH(x, y, bannerWidth, bannerHeight),
        );

        page.graphics.drawString(
          text,
          font,
          brush: PdfSolidBrush(accentColor),
          bounds: Rect.fromLTWH(x + 10, y + 4, bannerWidth - 20, 16),
        );

        final dateStr = DateTime.now().toLocal().toString().split('.')[0];
        page.graphics.drawString(
          '$author • $dateStr',
          subFont,
          brush: PdfSolidBrush(textColor),
          bounds: Rect.fromLTWH(x + 10, y + 20, bannerWidth - 20, 14),
        );
      }

      final updatedBytes = document.saveSync();
      await file.writeAsBytes(updatedBytes, flush: true);
    } finally {
      document.dispose();
    }
  }

  /// Covers an unwanted watermark, footer stamp, or header on a PDF page with clean white paper.
  /// Supply either exact [bounds] or a relative [area] ('footer', 'header', 'bottom_right')
  /// which scales dynamically to the actual target page dimensions.
  Future<void> redactPdfWatermarkArea(
    String filePath, {
    required int pageIndex,
    Rect? bounds,
    String area = 'footer',
    String? password,
  }) async {
    final file = File(filePath);
    final bytes = await file.readAsBytes();
    final document = password != null && password.isNotEmpty
        ? PdfDocument(inputBytes: bytes, password: password)
        : PdfDocument(inputBytes: bytes);

    try {
      if (pageIndex >= 0 && pageIndex < document.pages.count) {
        final page = document.pages[pageIndex];
        final w = page.size.width;
        final h = page.size.height;

        Rect targetBounds;
        if (bounds != null) {
          targetBounds = bounds;
        } else if (area == 'header') {
          targetBounds = Rect.fromLTWH(0, 0, w, h * 0.075);
        } else if (area == 'bottom_right') {
          targetBounds = Rect.fromLTWH(w * 0.62, h * 0.88, w * 0.38, h * 0.12);
        } else {
          targetBounds = Rect.fromLTWH(0, h * 0.92, w, h * 0.08);
        }

        page.graphics.drawRectangle(
          brush: PdfSolidBrush(PdfColor(255, 255, 255)),
          bounds: targetBounds,
        );
      }

      final updatedBytes = document.saveSync();
      await file.writeAsBytes(updatedBytes, flush: true);
    } finally {
      document.dispose();
    }
  }

  // ==========================================
  // 2. POWERPOINT (PPTX) OPERATIONS (NON-SEQUENTIAL & IN-PLACE EDITING)
  // ==========================================

  /// Parses all slides from an in-memory PPTX ZIP byte array.
  /// Discovers `ppt/slides/slide<N>.xml` entries via regex sorted numerically,
  /// preserving blank slides and exact archive paths so saves never overwrite the wrong slide.
  Future<List<PptxSlideData>> parsePptxSlidesFromBytes(Uint8List bytes) async {
    final archive = ZipDecoder().decodeBytes(bytes);
    final slidePattern = RegExp(r'^ppt/slides/slide(\d+)\.xml$', caseSensitive: false);

    final matched = <_IndexedSlideEntry>[];
    for (final entry in archive) {
      if (!entry.isFile) continue;
      final m = slidePattern.firstMatch(entry.name);
      if (m != null) {
        matched.add(_IndexedSlideEntry(int.parse(m.group(1)!), entry));
      }
    }
    matched.sort((a, b) => a.number.compareTo(b.number));

    final List<PptxSlideData> slides = [];
    for (final item in matched) {
      final rawBytes = item.entry.content is List<int>
          ? item.entry.content as List<int>
          : (item.entry.content as dynamic).toList() as List<int>;
      final xmlContent = utf8.decode(rawBytes);
      final document = XmlDocument.parse(xmlContent);

      final List<String> slideTexts = [];
      for (final t in document.findAllElements('a:t')) {
        final text = t.innerText.trim();
        if (text.isNotEmpty) {
          slideTexts.add(text);
        }
      }
      slides.add(PptxSlideData(
        archivePath: item.entry.name,
        slideNumber: item.number,
        lines: slideTexts,
      ));
    }

    return slides;
  }

  /// Parses all slides from a PPTX file on disk. Throws on invalid/encrypted archives.
  Future<List<PptxSlideData>> parsePptxSlides(String filePath) async {
    final bytes = await File(filePath).readAsBytes();
    return parsePptxSlidesFromBytes(bytes);
  }

  /// Updates an existing PPTX slide XML in-place (preserving shapes, styles, images & layouts)
  /// and returns the updated archive bytes. Also writes back to [filePath] when [writeToFile] is true.
  Future<Uint8List> savePptxSlideBytes(
    Uint8List sourceArchiveBytes, {
    required String slideArchivePath,
    required List<String> updatedLines,
  }) async {
    final archive = ZipDecoder().decodeBytes(sourceArchiveBytes);
    final slideEntry = archive.findFile(slideArchivePath);
    if (slideEntry == null) {
      throw Exception('Slide entry $slideArchivePath was not found in presentation.');
    }

    final rawBytes = slideEntry.content is List<int>
        ? slideEntry.content as List<int>
        : (slideEntry.content as dynamic).toList() as List<int>;
    final document = XmlDocument.parse(utf8.decode(rawBytes));

    // Patch existing non-empty <a:t> text nodes in place to retain formatting, layout & media
    final nonEmptyNodes = document
        .findAllElements('a:t')
        .where((node) => node.innerText.trim().isNotEmpty)
        .toList();

    for (int i = 0; i < nonEmptyNodes.length && i < updatedLines.length; i++) {
      nonEmptyNodes[i].innerText = updatedLines[i];
    }

    // If new bullets/lines were added beyond existing <a:t> nodes, append minimal text shapes to <p:spTree>
    if (updatedLines.length > nonEmptyNodes.length) {
      final spTrees = document.findAllElements('p:spTree');
      if (spTrees.isNotEmpty) {
        final spTree = spTrees.first;
        int nextShapeId = document.findAllElements('p:cNvPr').length + 10;
        for (int i = nonEmptyNodes.length; i < updatedLines.length; i++) {
          final shapeXml = '<p:sp>'
              '<p:nvSpPr><p:cNvPr id="${nextShapeId++}" name="SG Text ${i + 1}"/><p:cNvSpPr/><p:nvPr/></p:nvSpPr>'
              '<p:spPr/>'
              '<p:txBody><a:bodyPr/><a:p><a:r><a:t>${_escapeXml(updatedLines[i])}</a:t></a:r></a:p></p:txBody>'
              '</p:sp>';
          final fragment = XmlDocument.parse(
            '<root xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" '
            'xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main">$shapeXml</root>',
          );
          spTree.children.add(fragment.rootElement.firstElementChild!.copy());
        }
      }
    }

    final newXmlBytes = utf8.encode(document.toXmlString());
    final updatedArchive = Archive();
    for (final file in archive) {
      if (file.name == slideArchivePath) {
        updatedArchive.addFile(ArchiveFile(slideArchivePath, newXmlBytes.length, newXmlBytes));
      } else {
        updatedArchive.addFile(file);
      }
    }

    final encodedZip = ZipEncoder().encode(updatedArchive);
    if (encodedZip == null) {
      throw Exception('Failed to encode updated PowerPoint presentation.');
    }
    return Uint8List.fromList(encodedZip);
  }

  /// Convenience wrapper updating a PPTX slide on disk by archive path.
  Future<void> savePptxSlide(
    String filePath,
    String slideArchivePath,
    List<String> updatedLines,
  ) async {
    final bytes = await File(filePath).readAsBytes();
    final updatedBytes = await savePptxSlideBytes(
      bytes,
      slideArchivePath: slideArchivePath,
      updatedLines: updatedLines,
    );
    await File(filePath).writeAsBytes(updatedBytes, flush: true);
  }

  static String _sanitizeFileName(String raw) {
    final base = raw
        .replaceAll('\\', '/')
        .split('/')
        .last
        .replaceAll('..', '_')
        .replaceAll(RegExp(r'[/\\:*?"<>|]'), '_')
        .trim();
    return base.isEmpty ? 'document' : base;
  }

  static String _escapeXml(String input) {
    return input
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;')
        .replaceAll('"', '&quot;')
        .replaceAll("'", '&apos;');
  }
}

class _IndexedSlideEntry {
  final int number;
  final ArchiveFile entry;
  _IndexedSlideEntry(this.number, this.entry);
}
