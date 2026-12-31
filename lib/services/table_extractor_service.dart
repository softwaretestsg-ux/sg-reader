import 'dart:io';
import 'dart:ui' show Rect;
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:excel/excel.dart' as xls;
import 'package:path_provider/path_provider.dart';
import '../models/document_file.dart';

class _TableElement {
  final String text;
  final Rect rect;

  _TableElement({required this.text, required this.rect});
}

/// 100% On-Device Photo-to-Spreadsheet Table Extractor (Bilingual: English & Hindi Devanagari)
/// Converts paper tables, invoices, price lists, and schedules into editable Microsoft Excel (.xlsx) files.
class TableExtractorService {
  /// Classifies a cell string into a numeric Excel value or text value.
  /// Preserves leading-zero identifiers (e.g. "00123") as text while converting "0", "0.5", "1,250.75" to numbers.
  static xls.CellValue parseCellValue(String raw) {
    final cellValue = raw.trim();
    if (cellValue.isEmpty) return xls.TextCellValue('');

    final normalized = cellValue.replaceAll(',', '');
    final isLeadingZeroCode = normalized.length > 1 &&
        normalized.startsWith('0') &&
        !normalized.startsWith('0.');

    if (!isLeadingZeroCode) {
      final numVal = num.tryParse(normalized);
      if (numVal != null) {
        return xls.DoubleCellValue(numVal.toDouble());
      }
    }
    return xls.TextCellValue(cellValue);
  }

  /// Extract a structured table from an image file and save as an Excel (.xlsx) document.
  Future<DocumentFile> extractTableToExcel(
    String imagePath, {
    String? customSheetName,
    String? customOutputPath,
    bool devanagariSupport = true,
  }) async {
    final file = File(imagePath);
    if (!await file.exists()) {
      throw Exception('Target image does not exist.');
    }

    // 1. Run ML Kit Text Recognition (Latin + optional Devanagari parity with OcrService)
    final inputImage = InputImage.fromFilePath(imagePath);
    RecognizedText? recognizedText;

    final latinRecognizer = TextRecognizer(script: TextRecognitionScript.latin);
    try {
      recognizedText = await latinRecognizer.processImage(inputImage);
    } finally {
      await latinRecognizer.close();
    }

    if (devanagariSupport) {
      final devaRecognizer = TextRecognizer(script: TextRecognitionScript.devanagiri);
      try {
        final devaText = await devaRecognizer.processImage(inputImage);
        if (devaText.blocks.isNotEmpty &&
            (_containsDevanagari(devaText.text) || recognizedText.blocks.isEmpty)) {
          recognizedText = devaText;
        }
      } catch (_) {
        // Retain Latin recognition result if Devanagari model is unavailable
      } finally {
        await devaRecognizer.close();
      }
    }

    if (recognizedText.blocks.isEmpty) {
      throw Exception('No text or table cells detected in the captured image.');
    }

    // 2. Collect all recognized text elements with bounding boxes
    final List<_TableElement> elements = [];
    double totalHeight = 0;
    int elementCount = 0;

    for (final block in recognizedText.blocks) {
      for (final line in block.lines) {
        if (line.text.trim().isEmpty) continue;
        elements.add(_TableElement(text: line.text.trim(), rect: line.boundingBox));
        totalHeight += line.boundingBox.height;
        elementCount++;
      }
    }

    if (elements.isEmpty) {
      throw Exception('No readable text lines found in document.');
    }

    final double avgLineHeight = elementCount > 0 ? (totalHeight / elementCount) : 24.0;
    final double rowThreshold = avgLineHeight * 0.7;

    // 3. Cluster into rows based on vertical (Y) coordinates
    elements.sort((a, b) => a.rect.top.compareTo(b.rect.top));

    final List<List<_TableElement>> rows = [];
    List<_TableElement> currentRow = [];
    double currentRowY = -1;

    for (final el in elements) {
      if (currentRow.isEmpty) {
        currentRow.add(el);
        currentRowY = el.rect.top;
      } else {
        if ((el.rect.top - currentRowY).abs() <= rowThreshold) {
          currentRow.add(el);
        } else {
          currentRow.sort((a, b) => a.rect.left.compareTo(b.rect.left));
          rows.add(List.from(currentRow));
          currentRow = [el];
          currentRowY = el.rect.top;
        }
      }
    }
    if (currentRow.isNotEmpty) {
      currentRow.sort((a, b) => a.rect.left.compareTo(b.rect.left));
      rows.add(currentRow);
    }

    // 4. Determine column grid alignments across rows
    final List<double> columnAnchors = [];
    final double colThreshold = avgLineHeight * 1.5;

    for (final row in rows) {
      for (final cell in row) {
        final cellLeft = cell.rect.left;
        bool matched = false;
        for (int i = 0; i < columnAnchors.length; i++) {
          if ((columnAnchors[i] - cellLeft).abs() <= colThreshold) {
            columnAnchors[i] = (columnAnchors[i] + cellLeft) / 2;
            matched = true;
            break;
          }
        }
        if (!matched) {
          columnAnchors.add(cellLeft);
        }
      }
    }
    columnAnchors.sort();

    // 5. Build 2D matrix
    final List<List<String>> tableMatrix = [];
    for (final row in rows) {
      final List<String> rowCells = List.filled(columnAnchors.length, '');
      for (final cell in row) {
        int bestCol = 0;
        double minDiff = double.infinity;
        for (int i = 0; i < columnAnchors.length; i++) {
          final diff = (columnAnchors[i] - cell.rect.left).abs();
          if (diff < minDiff) {
            minDiff = diff;
            bestCol = i;
          }
        }
        if (rowCells[bestCol].isNotEmpty) {
          rowCells[bestCol] += ' ${cell.text}';
        } else {
          rowCells[bestCol] = cell.text;
        }
      }
      tableMatrix.add(rowCells);
    }

    // 6. Generate Microsoft Excel (.xlsx) file
    final excel = xls.Excel.createExcel();
    final sheetName = customSheetName ?? 'Extracted_Table';
    final defaultSheet = excel.getDefaultSheet();
    if (defaultSheet != null && defaultSheet != sheetName) {
      excel.rename(defaultSheet, sheetName);
    }
    final sheet = excel[sheetName];

    for (int r = 0; r < tableMatrix.length; r++) {
      final rowData = tableMatrix[r];
      for (int c = 0; c < rowData.length; c++) {
        final cellValue = rowData[c].trim();
        if (cellValue.isEmpty) continue;
        final cellIndex = xls.CellIndex.indexByColumnRow(columnIndex: c, rowIndex: r);
        sheet.cell(cellIndex).value = parseCellValue(cellValue);
      }
    }

    final excelBytes = excel.encode();
    if (excelBytes == null) {
      throw Exception('Failed to encode spreadsheet workbook.');
    }

    final fileName = 'Table_Extracted_${DateTime.now().millisecondsSinceEpoch}.xlsx';
    final savedPath = customOutputPath ?? '${(await getApplicationDocumentsDirectory()).path}/$fileName';

    final outputFile = File(savedPath);
    await outputFile.writeAsBytes(excelBytes, flush: true);

    return DocumentFile(
      path: savedPath,
      name: fileName,
      sizeInBytes: await outputFile.length(),
      type: DocumentType.excel,
      lastOpened: DateTime.now(),
    );
  }

  static bool _containsDevanagari(String text) {
    for (int i = 0; i < text.length; i++) {
      final code = text.codeUnitAt(i);
      if (code >= 0x0900 && code <= 0x097F) {
        return true;
      }
    }
    return false;
  }
}
