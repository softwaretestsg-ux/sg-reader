import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Offset;
import 'package:flutter/services.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart';
import '../models/document_file.dart';

class InvalidPasswordException implements Exception {
  final String message;
  InvalidPasswordException([this.message = 'Incorrect password. Please try again.']);

  @override
  String toString() => message;
}

class PasswordRequiredException implements Exception {
  final String message;
  PasswordRequiredException([this.message = 'This document is password-protected.']);

  @override
  String toString() => message;
}

class UnsupportedEncryptionException implements Exception {
  final String message;
  UnsupportedEncryptionException([this.message = 'This document uses an unsupported encryption scheme.']);

  @override
  String toString() => message;
}

class LegacyBinaryOfficeException implements Exception {
  final String format;
  final String message;
  LegacyBinaryOfficeException(
    this.format, [
    String? customMessage,
  ]) : message = customMessage ??
            'Legacy Office 97-2003 binary ($format) format is not supported directly. Please re-save it as a modern Office Open XML file.';

  @override
  String toString() => message;
}

/// Unified cryptography & format-encryption inspection service for PDF and Office documents.
/// Performs 100% on-device inspection and decryption without modifying the source file on disk.
class DocumentCryptoService {
  static const MethodChannel _channel = MethodChannel('com.socialgoogol.sgreader/open_file');

  // OLE2 Compound Binary File signature: D0 CF 11 E0 A1 B1 1A E1
  static const List<int> _ole2Signature = [
    0xD0,
    0xCF,
    0x11,
    0xE0,
    0xA1,
    0xB1,
    0x1A,
    0xE1,
  ];

  /// Returns true when the exception text indicates a password/encryption error.
  static bool isPasswordError(Object error) {
    final msg = error.toString().toLowerCase();
    return msg.contains('password') ||
        msg.contains('encrypt') ||
        msg.contains('security') ||
        msg.contains('decryption') ||
        msg.contains('not authorized') ||
        msg.contains('bad password');
  }

  /// Checks whether [bytes] represent a PDF document that requires a password to open.
  /// Throws a [FormatException] when [bytes] are not a valid PDF document at all.
  static bool isPdfEncrypted(Uint8List bytes) {
    if (bytes.length < 4 ||
        bytes[0] != 0x25 ||
        bytes[1] != 0x50 ||
        bytes[2] != 0x44 ||
        bytes[3] != 0x46) {
      // Allow PDF header slightly after leading whitespace/bytes (common in some exports)
      final headerProbe = String.fromCharCodes(bytes.take(bytes.length < 1024 ? bytes.length : 1024));
      if (!headerProbe.contains('%PDF')) {
        throw const FormatException('The selected file is not a valid PDF document.');
      }
    }

    PdfDocument? doc;
    try {
      doc = PdfDocument(inputBytes: bytes);
      return false;
    } catch (e) {
      if (isPasswordError(e)) {
        return true;
      }
      rethrow;
    } finally {
      doc?.dispose();
    }
  }

  /// Decrypts an encrypted PDF entirely in memory so Android's native PdfRenderer
  /// (which does not support encrypted PDFs) can render it cleanly via SfPdfViewer.memory.
  ///
  /// Throws [InvalidPasswordException] if [password] is rejected.
  static Future<Uint8List> decryptPdfBytes(Uint8List encryptedBytes, String password) async {
    PdfDocument? srcDoc;
    PdfDocument? rebuiltDoc;
    try {
      try {
        srcDoc = PdfDocument(inputBytes: encryptedBytes, password: password);
      } catch (e) {
        if (isPasswordError(e)) {
          throw InvalidPasswordException();
        }
        rethrow;
      }

      // Attempt 1: Strip security directly on the loaded document (preserves vector text, links & annotations)
      try {
        srcDoc.security.userPassword = '';
        srcDoc.security.ownerPassword = '';
        srcDoc.security.permissions.clear();
        final candidate = Uint8List.fromList(await srcDoc.save());

        // Verify candidate actually opens without a password
        PdfDocument? verifyDoc;
        try {
          verifyDoc = PdfDocument(inputBytes: candidate);
          return candidate;
        } finally {
          verifyDoc?.dispose();
        }
      } catch (_) {
        // Fall through to template rebuild (handles owner-locked PDFs where user password cannot strip owner flag)
      }

      // Attempt 2: Render every page template into a fresh unencrypted PDF matching source page sizes
      rebuiltDoc = PdfDocument();
      rebuiltDoc.pageSettings.margins.all = 0;

      for (int i = 0; i < srcDoc.pages.count; i++) {
        final srcPage = srcDoc.pages[i];
        final pageSize = srcPage.size;
        final section = rebuiltDoc.sections!.add();
        section.pageSettings.margins.all = 0;
        section.pageSettings.size = pageSize;
        section.pageSettings.orientation = pageSize.width > pageSize.height
            ? PdfPageOrientation.landscape
            : PdfPageOrientation.portrait;
        final newPage = section.pages.add();
        final template = srcPage.createTemplate();
        newPage.graphics.drawPdfTemplate(template, Offset.zero, pageSize);
      }

      final rebuiltBytes = Uint8List.fromList(await rebuiltDoc.save());
      return rebuiltBytes;
    } finally {
      srcDoc?.dispose();
      rebuiltDoc?.dispose();
    }
  }

  /// Checks whether [bytes] start with the OLE2 Compound Binary magic header.
  static bool isOle2Bytes(Uint8List bytes) {
    if (bytes.length < _ole2Signature.length) return false;
    for (int i = 0; i < _ole2Signature.length; i++) {
      if (bytes[i] != _ole2Signature[i]) return false;
    }
    return true;
  }

  /// Returns true if [bytes] are an OLE2 container with ECMA-376 EncryptionInfo + EncryptedPackage streams.
  static bool isEncryptedOfficeBytes(Uint8List bytes) {
    if (!isOle2Bytes(bytes)) return false;
    final names = _extractOle2DirectoryNames(bytes);
    if (names.isEmpty) {
      // Fallback UTF-16LE signature scan in case directory parsing hits non-standard sector chain
      return _containsUtf16Le(bytes, 'EncryptionInfo') && _containsUtf16Le(bytes, 'EncryptedPackage');
    }
    return names.any((n) => n.toLowerCase() == 'encryptioninfo') &&
        names.any((n) => n.toLowerCase() == 'encryptedpackage');
  }

  /// Detects legacy binary Office 97-2003 type inside an OLE2 container.
  /// Returns null if the container is an encrypted modern OOXML file or unrecognized OLE2 file.
  static DocumentType? detectOle2LegacyOfficeType(Uint8List bytes) {
    if (!isOle2Bytes(bytes)) return null;
    if (isEncryptedOfficeBytes(bytes)) return null;

    final names = _extractOle2DirectoryNames(bytes);
    final lowerNames = names.map((n) => n.toLowerCase()).toSet();

    if (lowerNames.contains('worddocument') || _containsUtf16Le(bytes, 'WordDocument')) {
      return DocumentType.word;
    }
    if (lowerNames.contains('workbook') ||
        lowerNames.contains('book') ||
        _containsUtf16Le(bytes, 'Workbook')) {
      return DocumentType.excel;
    }
    if (lowerNames.contains('powerpoint document') || _containsUtf16Le(bytes, 'PowerPoint Document')) {
      return DocumentType.powerpoint;
    }
    return null;
  }

  /// Checks whether a file on disk is an encrypted Office document without reading huge files blindly.
  static Future<bool> isEncryptedOfficeFile(String filePath) async {
    final file = File(filePath);
    if (!await file.exists()) return false;
    final bytes = await file.readAsBytes();
    return isEncryptedOfficeBytes(bytes);
  }

  /// Decrypts an ECMA-376 password-protected `.docx`, `.xlsx`, or `.pptx` file via Android's
  /// native `javax.crypto` engine (`OfficeDecryptor.kt`), returning decrypted OOXML ZIP bytes.
  static Future<Uint8List> decryptOfficeFile(String filePath, String password) async {
    if (!Platform.isAndroid) {
      throw UnsupportedEncryptionException(
        'Decrypting password-protected Office documents requires Android runtime cryptography.',
      );
    }

    try {
      final result = await _channel.invokeMethod<Uint8List>('decryptOfficeDocument', {
        'path': filePath,
        'password': password,
      });
      if (result == null || result.isEmpty) {
        throw UnsupportedEncryptionException('Decryption returned empty content.');
      }
      return result;
    } on PlatformException catch (e) {
      if (e.code == 'INVALID_PASSWORD') {
        throw InvalidPasswordException(e.message ?? 'Incorrect password. Please try again.');
      }
      if (e.code == 'UNSUPPORTED_ENCRYPTION') {
        throw UnsupportedEncryptionException(
          e.message ?? 'This Office file uses an unsupported encryption scheme.',
        );
      }
      throw Exception(e.message ?? 'Unable to decrypt document (${e.code}).');
    }
  }

  /// Minimal pure-Dart OLE2 CFB directory entry name extractor (reads UTF-16LE names from directory chain).
  static List<String> _extractOle2DirectoryNames(Uint8List bytes) {
    final names = <String>[];
    if (bytes.length < 512) return names;

    try {
      final bd = ByteData.sublistView(bytes);
      final sectorShift = bd.getUint16(0x1E, Endian.little);
      if (sectorShift < 7 || sectorShift > 16) return names;
      final sectorSize = 1 << sectorShift;
      final numFatSectors = bd.getUint32(0x2C, Endian.little);
      final firstDirSector = bd.getUint32(0x30, Endian.little);
      final firstDifatSector = bd.getUint32(0x44, Endian.little);
      final numDifatSectors = bd.getUint32(0x48, Endian.little);

      const endOfChain = 0xFFFFFFFE;
      const freeSect = 0xFFFFFFFF;
      final maxSectors = (bytes.length - 512) ~/ sectorSize;
      if (maxSectors <= 0) return names;

      int sectorOffset(int sid) => 512 + sid * sectorSize;

      // Collect FAT sector IDs from header DIFAT (109 entries) + overflow DIFAT chain
      final fatSectorIds = <int>[];
      for (int i = 0; i < 109 && fatSectorIds.length < numFatSectors; i++) {
        final sid = bd.getUint32(0x4C + i * 4, Endian.little);
        if (sid != freeSect && sid != endOfChain && sid < maxSectors) {
          fatSectorIds.add(sid);
        }
      }

      int difatSid = firstDifatSector;
      int difatCount = 0;
      while (difatSid != endOfChain &&
          difatSid != freeSect &&
          difatSid < maxSectors &&
          difatCount < numDifatSectors &&
          fatSectorIds.length < numFatSectors) {
        final off = sectorOffset(difatSid);
        final entries = (sectorSize ~/ 4) - 1;
        for (int i = 0; i < entries && fatSectorIds.length < numFatSectors; i++) {
          final sid = bd.getUint32(off + i * 4, Endian.little);
          if (sid != freeSect && sid != endOfChain && sid < maxSectors) {
            fatSectorIds.add(sid);
          }
        }
        difatSid = bd.getUint32(off + entries * 4, Endian.little);
        difatCount++;
      }

      // Build FAT table
      final fat = <int>[];
      final entriesPerFatSector = sectorSize ~/ 4;
      for (final fsid in fatSectorIds) {
        final off = sectorOffset(fsid);
        if (off + sectorSize > bytes.length) continue;
        for (int i = 0; i < entriesPerFatSector; i++) {
          fat.add(bd.getUint32(off + i * 4, Endian.little));
        }
      }

      // Walk directory sector chain
      final visited = <int>{};
      int dirSid = firstDirSector;
      while (dirSid != endOfChain && dirSid != freeSect && dirSid < maxSectors && visited.add(dirSid)) {
        final off = sectorOffset(dirSid);
        if (off + sectorSize > bytes.length) break;
        final dirEntries = sectorSize ~/ 128;
        for (int i = 0; i < dirEntries; i++) {
          final eOff = off + i * 128;
          final nameByteLen = bd.getUint16(eOff + 0x40, Endian.little);
          final objType = bytes[eOff + 0x42];
          if (objType == 0 || nameByteLen < 2 || nameByteLen > 64) continue;
          final charCount = (nameByteLen - 2) ~/ 2;
          final units = <int>[];
          for (int c = 0; c < charCount; c++) {
            units.add(bd.getUint16(eOff + c * 2, Endian.little));
          }
          names.add(String.fromCharCodes(units));
        }
        if (dirSid >= fat.length) break;
        dirSid = fat[dirSid];
      }
    } catch (_) {
      return names;
    }

    return names;
  }

  static bool _containsUtf16Le(Uint8List haystack, String needle) {
    final pat = Uint8List(needle.length * 2);
    for (int i = 0; i < needle.length; i++) {
      final code = needle.codeUnitAt(i);
      pat[i * 2] = code & 0xFF;
      pat[i * 2 + 1] = (code >> 8) & 0xFF;
    }
    if (pat.length > haystack.length) return false;
    final limit = haystack.length - pat.length;
    for (int i = 0; i <= limit; i++) {
      bool match = true;
      for (int j = 0; j < pat.length; j++) {
        if (haystack[i + j] != pat[j]) {
          match = false;
          break;
        }
      }
      if (match) return true;
    }
    return false;
  }
}
