import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Rect, Offset;
import 'package:flutter_test/flutter_test.dart';
import 'package:archive/archive.dart';
import 'package:excel/excel.dart' as xls;
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart';
import 'package:sg_reader/constants/branding.dart';
import 'package:sg_reader/models/document_file.dart';
import 'package:sg_reader/services/document_crypto_service.dart';
import 'package:sg_reader/services/document_service.dart';
import 'package:sg_reader/services/ocr_service.dart';
import 'package:sg_reader/services/pdf_powerhouse_service.dart';
import 'package:sg_reader/services/scanner_export_service.dart';
import 'package:sg_reader/services/scanner_service.dart';
import 'package:sg_reader/services/security_service.dart';
import 'package:sg_reader/services/table_extractor_service.dart';
import 'package:sg_reader/services/update_service.dart';
import 'package:sg_reader/services/watermark_service.dart';

/// Builds a minimal synthetic OLE2 CFB header + single directory sector containing [streamNames]
/// for testing encryption detection and filetype routing without external binary fixtures.
Uint8List _buildSyntheticOle2(List<String> streamNames) {
  const sectorSize = 512;
  // Layout: header (512) + sector 0 FAT (512) + sector 1 Directory (512)
  final bytes = Uint8List(512 + sectorSize * 2);
  final bd = ByteData.sublistView(bytes);

  // OLE2 Magic: D0 CF 11 E0 A1 B1 1A E1
  const magic = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1];
  for (int i = 0; i < magic.length; i++) {
    bytes[i] = magic[i];
  }
  bd.setUint16(0x1E, 9, Endian.little); // sectorShift = 9 -> 512
  bd.setUint16(0x20, 6, Endian.little); // miniSectorShift = 6 -> 64
  bd.setUint32(0x2C, 1, Endian.little); // 1 FAT sector
  bd.setUint32(0x30, 1, Endian.little); // first directory sector = 1
  bd.setUint32(0x44, 0xFFFFFFFE, Endian.little); // no DIFAT overflow
  bd.setUint32(0x48, 0, Endian.little);
  bd.setUint32(0x4C, 0, Endian.little); // DIFAT[0] -> sector 0 (FAT)

  // Fill remaining DIFAT entries with FREESECT
  for (int i = 1; i < 109; i++) {
    bd.setUint32(0x4C + i * 4, 0xFFFFFFFF, Endian.little);
  }

  // Sector 0: FAT
  const fatOff = 512;
  bd.setUint32(fatOff + 0, 0xFFFFFFFD, Endian.little); // FATSECT
  bd.setUint32(fatOff + 4, 0xFFFFFFFE, Endian.little); // Dir ENDOFCHAIN
  for (int i = 2; i < 128; i++) {
    bd.setUint32(fatOff + i * 4, 0xFFFFFFFF, Endian.little);
  }

  // Sector 1: Directory entries (4 x 128 bytes)
  const dirOff = 512 + sectorSize;
  void writeDirEntry(int slot, String name, int objType) {
    final eOff = dirOff + slot * 128;
    for (int c = 0; c < name.length; c++) {
      bd.setUint16(eOff + c * 2, name.codeUnitAt(c), Endian.little);
    }
    bd.setUint16(eOff + 0x40, (name.length + 1) * 2, Endian.little);
    bytes[eOff + 0x42] = objType;
  }

  writeDirEntry(0, 'Root Entry', 5);
  for (int i = 0; i < streamNames.length && i < 3; i++) {
    writeDirEntry(i + 1, streamNames[i], 2);
  }

  return bytes;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tempDir;
  late DocumentService docService;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('sg_test_');
    docService = DocumentService();
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('Structural Integrity & Regression Tests (v1.8.0)', () {
    // -------------------------------------------------------------
    // 1. ENCRYPTED PDF DETECTION, DECRYPTION & ALL 7 TOOL BRANCHES
    // -------------------------------------------------------------
    test('Encrypted PDF: Detect -> Reject Wrong Password -> Decrypt -> All PDF Tools Pass', () async {
      const secretPwd = 'SG@2026!';
      final encFile = File('${tempDir.path}/encrypted.pdf');
      final otherFile = File('${tempDir.path}/plain.pdf');

      // Build AES-128 encrypted PDF with both user & owner password
      final src = PdfDocument();
      src.security.algorithm = PdfEncryptionAlgorithm.aesx128Bit;
      src.security.userPassword = secretPwd;
      src.security.ownerPassword = 'Owner#$secretPwd';
      src.pages.add().graphics.drawString(
            'Confidential Contract Page 1',
            PdfStandardFont(PdfFontFamily.helvetica, 14),
          );
      src.pages.add().graphics.drawString(
            'Confidential Contract Page 2',
            PdfStandardFont(PdfFontFamily.helvetica, 14),
          );
      final encryptedBytes = Uint8List.fromList(src.saveSync());
      src.dispose();
      await encFile.writeAsBytes(encryptedBytes);

      // Plain second PDF for merge test (landscape size to verify page sizing)
      final plain = PdfDocument();
      plain.pageSettings.size = PdfPageSize.a4;
      plain.pageSettings.orientation = PdfPageOrientation.landscape;
      plain.pages.add().graphics.drawString(
            'Landscape Appendix',
            PdfStandardFont(PdfFontFamily.helvetica, 14),
          );
      await otherFile.writeAsBytes(plain.saveSync());
      plain.dispose();

      // Detection
      expect(DocumentCryptoService.isPdfEncrypted(encryptedBytes), true);
      expect(DocumentCryptoService.isPdfEncrypted(await otherFile.readAsBytes()), false);

      // Wrong password throws InvalidPasswordException
      await expectLater(
        DocumentCryptoService.decryptPdfBytes(encryptedBytes, 'wrong_password'),
        throwsA(isA<InvalidPasswordException>()),
      );

      // Correct password produces a readable unencrypted PDF buffer
      final decryptedBytes = await DocumentCryptoService.decryptPdfBytes(encryptedBytes, secretPwd);
      expect(DocumentCryptoService.isPdfEncrypted(decryptedBytes), false);
      final verifyDec = PdfDocument(inputBytes: decryptedBytes);
      expect(verifyDec.pages.count, 2);
      verifyDec.dispose();

      // All downstream PDF tools succeed with password
      final powerhouse = PdfPowerhouseService();

      // a) extractPagesText (Liquid Mode)
      final pagesText = await powerhouse.extractPagesText(encFile.path, password: secretPwd);
      expect(pagesText.length, 2);
      expect(pagesText[0].contains('Confidential Contract Page 1'), true);

      // b) stampSignature (Fill & Sign) with synthetic 4x4 PNG
      final sigImg = img.Image(width: 4, height: 4);
      img.fill(sigImg, color: img.ColorRgba8(0, 51, 153, 255));
      final sigPng = Uint8List.fromList(img.encodePng(sigImg));
      final signedPath = await powerhouse.stampSignature(
        pdfPath: encFile.path,
        signaturePngBytes: sigPng,
        pageIndex: 0,
        password: secretPwd,
        outputCustomPath: '${tempDir.path}/signed_out.pdf',
      );
      expect(File(signedPath).existsSync(), true);

      // c) compressPdf
      final compressed = await powerhouse.compressPdf(
        encFile.path,
        password: secretPwd,
        customOutputPath: '${tempDir.path}/compressed_out.pdf',
      );
      expect(File(compressed.path).existsSync(), true);

      // d) extractPages
      final split = await powerhouse.extractPages(
        inputPath: encFile.path,
        pageIndices: [1],
        password: secretPwd,
        customOutputPath: '${tempDir.path}/split_out.pdf',
      );
      expect(File(split.path).existsSync(), true);

      // e) mergePdfs (encrypted portrait + plain landscape preserving sizes)
      final merged = await powerhouse.mergePdfs(
        inputPaths: [encFile.path, otherFile.path],
        passwords: {encFile.path: secretPwd},
        customOutputPath: '${tempDir.path}/merged_out.pdf',
      );
      final verifyMerged = PdfDocument(inputBytes: await File(merged.path).readAsBytes());
      expect(verifyMerged.pages.count, 3);
      expect(verifyMerged.pages[2].size.width > verifyMerged.pages[2].size.height, true);
      verifyMerged.dispose();

      // f) addPdfAnnotation & redactPdfWatermarkArea
      await docService.addPdfAnnotation(
        encFile.path,
        pageIndex: 0,
        text: 'Approved Securely',
        password: secretPwd,
      );
      await docService.redactPdfWatermarkArea(
        encFile.path,
        pageIndex: 0,
        area: 'footer',
        password: secretPwd,
      );
    });

    // -------------------------------------------------------------
    // 2. ENCRYPTED OLE2 OFFICE DETECTION & LEGACY ROUTING
    // -------------------------------------------------------------
    test('OLE2 Detection: Encrypted OOXML not misclassified as Excel; legacy types accurate', () async {
      final encOffice = _buildSyntheticOle2(['EncryptionInfo', 'EncryptedPackage']);
      expect(DocumentCryptoService.isOle2Bytes(encOffice), true);
      expect(DocumentCryptoService.isEncryptedOfficeBytes(encOffice), true);
      expect(DocumentCryptoService.detectOle2LegacyOfficeType(encOffice), isNull);

      final extlessEnc = File('${tempDir.path}/mystery_file');
      await extlessEnc.writeAsBytes(encOffice);
      expect(DocumentFile.detectType(extlessEnc.path), DocumentType.unknown);

      final legacyDoc = _buildSyntheticOle2(['WordDocument']);
      expect(DocumentCryptoService.isEncryptedOfficeBytes(legacyDoc), false);
      expect(DocumentCryptoService.detectOle2LegacyOfficeType(legacyDoc), DocumentType.word);

      final legacyXls = _buildSyntheticOle2(['Workbook']);
      expect(DocumentCryptoService.detectOle2LegacyOfficeType(legacyXls), DocumentType.excel);

      final legacyPpt = _buildSyntheticOle2(['PowerPoint Document']);
      expect(DocumentCryptoService.detectOle2LegacyOfficeType(legacyPpt), DocumentType.powerpoint);
    });

    // -------------------------------------------------------------
    // 3. POWERPOINT (.pptx): NON-SEQUENTIAL SLIDES & IN-PLACE EDIT
    // -------------------------------------------------------------
    test('PowerPoint (.pptx): Non-sequential slide1/slide3, blank slide, in-place XML edit', () async {
      final pptxFile = File('${tempDir.path}/test_pres.pptx');
      final initialArchive = Archive();

      final slide1Xml = utf8.encode(
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main">'
        '<p:cSld><p:spTree><p:sp><p:txBody><a:p><a:r><a:rPr sz="2400" b="1"/><a:t>Original Slide 1</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld>'
        '</p:sld>',
      );
      final slide3Xml = utf8.encode(
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main">'
        '<p:cSld><p:spTree><p:sp><p:txBody><a:p><a:r><a:rPr sz="2000"/><a:t>Original Slide 3</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld>'
        '</p:sld>',
      );
      initialArchive.addFile(ArchiveFile('ppt/slides/slide1.xml', slide1Xml.length, slide1Xml));
      initialArchive.addFile(ArchiveFile('ppt/slides/slide3.xml', slide3Xml.length, slide3Xml));
      await pptxFile.writeAsBytes(ZipEncoder().encode(initialArchive)!);

      // Parse discovers slide1 AND slide3 in numeric order
      final slides = await docService.parsePptxSlides(pptxFile.path);
      expect(slides.length, 2);
      expect(slides[0].archivePath, 'ppt/slides/slide1.xml');
      expect(slides[1].archivePath, 'ppt/slides/slide3.xml');
      expect(slides[1].lines[0], 'Original Slide 3');

      // In-place edit on slide3 preserves existing <a:rPr> formatting attribute
      await docService.savePptxSlide(
        pptxFile.path,
        'ppt/slides/slide3.xml',
        ['Updated Slide 3 - सुरक्षा से ग्रोथ तक', 'Added Bullet Line'],
      );

      final reloaded = await docService.parsePptxSlides(pptxFile.path);
      expect(reloaded[1].lines[0], 'Updated Slide 3 - सुरक्षा से ग्रोथ तक');
      expect(reloaded[1].lines[1], 'Added Bullet Line');

      final rawZip = ZipDecoder().decodeBytes(await pptxFile.readAsBytes());
      final slide3Raw = utf8.decode(rawZip.findFile('ppt/slides/slide3.xml')!.content as List<int>);
      expect(slide3Raw.contains('sz="2000"'), true);

      // Corrupt bytes throw instead of silently returning []
      expect(
        () => docService.parsePptxSlidesFromBytes(Uint8List.fromList([1, 2, 3, 4])),
        throwsA(anything),
      );
    });

    // -------------------------------------------------------------
    // 4. OCR & SCANNER UTF-8 HINDI DOCX EXPORT
    // -------------------------------------------------------------
    test('OCR UTF-8 DOCX: Hindi Devanagari & XML special chars encode strictly as UTF-8', () async {
      final ocr = OcrService();
      const sample = 'Secure to Grow - सुरक्षा से ग्रोथ तक\nA & B < C "Quote" \'Single\'';
      final path = await ocr.exportToDocx(sample, 'hindi_test', customOutputDir: tempDir);

      final archive = ZipDecoder().decodeBytes(await File(path).readAsBytes());
      final docXml = utf8.decode(archive.findFile('word/document.xml')!.content as List<int>);
      expect(docXml.contains('सुरक्षा से ग्रोथ तक'), true);
      expect(docXml.contains('A &amp; B &lt; C &quot;Quote&quot; &apos;Single&apos;'), true);
    });

    test('Scanner & Multi-Format Export: PDF, UTF-8 DOCX & ZIP integrity', () async {
      final testImg = img.Image(width: 200, height: 300);
      img.fill(testImg, color: img.ColorRgb8(255, 255, 255));
      final imgBytes = Uint8List.fromList(img.encodeJpg(testImg));

      final scannedPages = [
        ScannedPage(
          id: 'page_1',
          originalBytes: imgBytes,
          processedBytes: imgBytes,
          currentFilter: ScanFilterType.autoRefine,
        ),
        ScannedPage(
          id: 'page_2',
          originalBytes: imgBytes,
          processedBytes: imgBytes,
          currentFilter: ScanFilterType.crispBw,
        ),
      ];

      final pdfResult = await ScannerExportService.exportDocument(
        pages: scannedPages,
        baseFileName: 'test_scan_export',
        format: ExportFormat.pdf,
        customOutputDir: tempDir,
      );
      expect(File(pdfResult.filePath).existsSync(), true);
      expect(pdfResult.docType, DocumentType.pdf);

      final docxResult = await ScannerExportService.exportDocument(
        pages: scannedPages,
        baseFileName: 'test_scan_export',
        format: ExportFormat.docx,
        customOutputDir: tempDir,
      );
      final docxArchive = ZipDecoder().decodeBytes(await File(docxResult.filePath).readAsBytes());
      final docXml = utf8.decode(docxArchive.findFile('word/document.xml')!.content as List<int>);
      expect(docXml.contains('•'), true);
      expect(docxArchive.findFile('word/media/image1.jpg') != null, true);
      expect(docxArchive.findFile('word/media/image2.jpg') != null, true);

      final zipResult = await ScannerExportService.exportDocument(
        pages: scannedPages,
        baseFileName: 'test_scan_export',
        format: ExportFormat.zip,
        customOutputDir: tempDir,
      );
      final zipArchive = ZipDecoder().decodeBytes(await File(zipResult.filePath).readAsBytes());
      expect(zipArchive.findFile('page_1.jpg') != null, true);
      expect(zipArchive.findFile('manifest.txt') != null, true);
    });

    // -------------------------------------------------------------
    // 5. TABLE EXTRACTOR NUMERIC CLASSIFICATION EDGE CASES
    // -------------------------------------------------------------
    test('TableExtractor: Preserves leading-zero IDs while parsing 0, 0.5, and formatted numbers', () {
      expect(TableExtractorService.parseCellValue('0'), isA<xls.DoubleCellValue>());
      expect((TableExtractorService.parseCellValue('0') as xls.DoubleCellValue).value, 0.0);

      expect(TableExtractorService.parseCellValue('0.5'), isA<xls.DoubleCellValue>());
      expect((TableExtractorService.parseCellValue('0.5') as xls.DoubleCellValue).value, 0.5);

      expect(TableExtractorService.parseCellValue('1,250.75'), isA<xls.DoubleCellValue>());
      expect((TableExtractorService.parseCellValue('1,250.75') as xls.DoubleCellValue).value, 1250.75);

      expect(TableExtractorService.parseCellValue('00123'), isA<xls.TextCellValue>());
      expect((TableExtractorService.parseCellValue('00123') as xls.TextCellValue).value.text, '00123');
    });

    // -------------------------------------------------------------
    // 6. WATERMARK SERVICE: TRUE MODIFIED FLAG & STRIPPING
    // -------------------------------------------------------------
    test('Watermark (.docx): Returns false when clean, true when watermark stripped', () async {
      final watermarkService = WatermarkService();
      final cleanDocx = File('${tempDir.path}/clean.docx');
      final cleanArchive = Archive();
      final cleanXml = utf8.encode(
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
        '<w:body><w:p><w:r><w:t>Clean Document</w:t></w:r></w:p></w:body></w:document>',
      );
      cleanArchive.addFile(ArchiveFile('word/document.xml', cleanXml.length, cleanXml));
      await cleanDocx.writeAsBytes(ZipEncoder().encode(cleanArchive)!);
      expect(await watermarkService.removeDocxWatermark(cleanDocx.path), false);

      final wmDocx = File('${tempDir.path}/watermarked.docx');
      final wmArchive = Archive();
      final wmXml = utf8.encode(
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" xmlns:v="urn:schemas-microsoft-com:vml">'
        '<w:body>'
        '<w:p><w:r><w:t>Real Document Content</w:t></w:r></w:p>'
        '<w:p><w:r><w:pict><v:shape id="PowerPlusWaterMarkObject35783163" type="#_x0000_m102"><v:textpath string="DRAFT"/></v:shape></w:pict></w:r></w:p>'
        '</w:body></w:document>',
      );
      wmArchive.addFile(ArchiveFile('word/document.xml', wmXml.length, wmXml));
      await wmDocx.writeAsBytes(ZipEncoder().encode(wmArchive)!);

      expect(await watermarkService.removeDocxWatermark(wmDocx.path), true);
      final updated = utf8.decode(
        ZipDecoder().decodeBytes(await wmDocx.readAsBytes()).findFile('word/document.xml')!.content as List<int>,
      );
      expect(updated.contains('PowerPlusWaterMarkObject'), false);
      expect(updated.contains('Real Document Content'), true);
    });

    // -------------------------------------------------------------
    // 7. IMAGE WATERMARK, SCANNER CROP, RECENTS, DELETION, BRANDING
    // -------------------------------------------------------------
    test('Scanner: 4-Point Perspective Crop & Adaptive Binarization', () async {
      final scanner = ScannerService();
      final testImg = img.Image(width: 400, height: 500);
      img.fill(testImg, color: img.ColorRgb8(240, 235, 230));
      for (int y = 50; y < 70; y++) {
        for (int x = 60; x < 340; x++) {
          testImg.setPixelRgb(x, y, 20, 20, 20);
        }
      }
      final rawJpg = Uint8List.fromList(img.encodeJpg(testImg));

      const corners = QuadCorners(
        topLeft: Offset(0.05, 0.05),
        topRight: Offset(0.95, 0.05),
        bottomRight: Offset(0.95, 0.95),
        bottomLeft: Offset(0.05, 0.95),
      );
      final croppedBytes = await scanner.cropPerspective(rawJpg, corners);
      final croppedImg = img.decodeImage(croppedBytes);
      expect(croppedImg != null && croppedImg.width > 300 && croppedImg.height > 400, true);
      expect((await scanner.processPage(croppedBytes, ScanFilterType.crispBw, 0)).isNotEmpty, true);
      expect((await scanner.processPage(croppedBytes, ScanFilterType.autoRefine, 0)).isNotEmpty, true);
    });

    test('Watermark Image: Color Stripper & Region Eraser', () async {
      final watermarkService = WatermarkService();
      final testImg = img.Image(width: 300, height: 400);
      img.fill(testImg, color: img.ColorRgb8(255, 255, 255));
      for (int y = 50; y < 60; y++) {
        for (int x = 40; x < 260; x++) {
          testImg.setPixelRgb(x, y, 30, 30, 30);
        }
      }
      for (int y = 150; y < 190; y++) {
        for (int x = 60; x < 240; x++) {
          testImg.setPixelRgb(x, y, 220, 30, 30);
        }
      }
      final rawBytes = Uint8List.fromList(img.encodeJpg(testImg));
      final strippedBytes = await watermarkService.removeColorWatermark(rawBytes, type: WatermarkColorType.redStamp);
      final strippedImg = img.decodeImage(strippedBytes)!;
      expect(strippedImg.getPixel(150, 170).r > 240, true);
      expect(strippedImg.getPixel(150, 55).r < 60, true);

      final erasedBytes = await watermarkService.eraseRegion(
        rawBytes,
        normLeft: 0.1,
        normTop: 0.85,
        normWidth: 0.8,
        normHeight: 0.12,
      );
      expect(erasedBytes.isNotEmpty, true);
    });

    test('Recent Documents & Permanent Deletion CRUD', () async {
      SharedPreferences.setMockInitialValues({});
      final originalFile1 = File('${tempDir.path}/Download_Doc1.pdf')..writeAsStringSync('orig1');
      final sandboxFile1 = File('${tempDir.path}/Sandbox_Doc1.pdf')..writeAsStringSync('sand1');
      final originalFile2 = File('${tempDir.path}/Download_Doc2.docx')..writeAsStringSync('orig2');
      final sandboxFile2 = File('${tempDir.path}/Sandbox_Doc2.docx')..writeAsStringSync('sand2');

      final doc1 = DocumentFile(
        path: sandboxFile1.path,
        originalPath: originalFile1.path,
        name: 'Doc1.pdf',
        sizeInBytes: 1024,
        type: DocumentType.pdf,
        lastOpened: DateTime.now(),
      );
      final doc2 = DocumentFile(
        path: sandboxFile2.path,
        originalPath: originalFile2.path,
        name: 'Doc2.docx',
        sizeInBytes: 2048,
        type: DocumentType.word,
        lastOpened: DateTime.now(),
      );

      await docService.saveRecentDocument(doc1);
      await docService.saveRecentDocument(doc2);
      expect((await docService.getRecentDocuments()).length, 2);

      expect(await docService.deleteDocumentPermanently(doc1), true);
      expect(sandboxFile1.existsSync(), false);
      expect(originalFile1.existsSync(), false);
      expect((await docService.getRecentDocuments()).length, 1);

      expect(await docService.deleteMultipleDocumentsPermanently([doc2]), 1);
      expect((await docService.getRecentDocuments()).isEmpty, true);
    });

    test('UpdateService, BrandConstants, OcrResult & SecurityService sync', () async {
      SharedPreferences.setMockInitialValues({});
      expect(UpdateService.currentVersionCode, BrandConstants.buildNumber);
      expect(UpdateService.currentVersionCode, 50);
      expect(BrandConstants.appVersion, '1.8.0');
      expect(BrandConstants.fullVersionDisplay, 'v1.8.0 • Build 50');
      expect(BrandConstants.fullTagline, 'Secure to Grow - सुरक्षा से ग्रोथ तक');

      final sampleResult = OcrResult(
        fullText: 'Social Googol SG Reader\nसुरक्षा से ग्रोथ तक',
        lines: ['Social Googol SG Reader', 'सुरक्षा से ग्रोथ तक'],
        wordCount: 8,
        charCount: 44,
        isDevanagari: true,
      );
      expect(sampleResult.isEmpty, false);
      expect(sampleResult.isDevanagari, true);

      final security = SecurityService();
      expect(await security.isEulaAccepted(), false);
      await security.setEulaAccepted(true);
      expect(await security.isEulaAccepted(), true);
    });
  });
}
