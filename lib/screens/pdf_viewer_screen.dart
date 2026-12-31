import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:syncfusion_flutter_pdfviewer/pdfviewer.dart';
import 'package:share_plus/share_plus.dart';
import '../constants/theme.dart';
import '../models/document_file.dart';
import '../services/document_crypto_service.dart';
import '../services/document_service.dart';
import '../services/pdf_powerhouse_service.dart';
import '../widgets/liquid_reader_view.dart';
import '../widgets/password_prompt_dialog.dart';
import '../widgets/signature_pad_dialog.dart';
import '../widgets/zoom_controls_dock.dart';

class PdfViewerScreen extends StatefulWidget {
  final DocumentFile document;

  const PdfViewerScreen({Key? key, required this.document}) : super(key: key);

  @override
  State<PdfViewerScreen> createState() => _PdfViewerScreenState();
}

class _PdfViewerScreenState extends State<PdfViewerScreen> {
  late PdfViewerController _pdfViewerController;
  final PdfPowerhouseService _powerhouseService = PdfPowerhouseService();
  final DocumentService _docService = DocumentService();

  late DocumentFile _activeDoc;
  Key _reloadKey = UniqueKey();
  int _currentPage = 1;
  int _totalPages = 0;
  bool _isCheckingDocument = true;
  bool _isLocked = false;
  Uint8List? _decryptedPdfBytes;
  String? _activePassword;
  String? _errorMessage;
  double _currentZoom = 1.0;

  // Liquid Reflow & Accessibility TTS
  bool _isLiquidMode = false;
  List<String> _extractedPagesText = [];
  bool _isLoadingLiquid = false;

  // Search feature
  bool _isSearching = false;
  final TextEditingController _searchController = TextEditingController();
  PdfTextSearchResult? _searchResult;

  // Multi-touch pinch tracking for sub-100% zoom
  final Map<int, Offset> _pointerPositions = {};
  double _initialPinchDistance = 0.0;
  double _pinchStartZoom = 1.0;

  @override
  void initState() {
    super.initState();
    _activeDoc = widget.document;
    _pdfViewerController = PdfViewerController();
    _preparePdfDocument();
  }

  @override
  void dispose() {
    _pdfViewerController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _preparePdfDocument({bool forcePrompt = false}) async {
    if (mounted) {
      setState(() {
        _isCheckingDocument = true;
        _errorMessage = null;
        _isLocked = false;
      });
    }

    try {
      final file = File(_activeDoc.path);
      if (!await file.exists()) {
        if (!mounted) return;
        setState(() {
          _errorMessage = 'PDF file could not be found on device storage.';
          _isCheckingDocument = false;
        });
        return;
      }

      final bytes = await file.readAsBytes();
      final bool encrypted = forcePrompt || DocumentCryptoService.isPdfEncrypted(bytes);

      if (!encrypted) {
        if (!mounted) return;
        setState(() {
          _decryptedPdfBytes = null;
          _activePassword = null;
          _isLocked = false;
          _isCheckingDocument = false;
          _reloadKey = UniqueKey();
        });
        return;
      }

      // If we already hold a working password (e.g. after editing/reloading), try it silently first
      if (_activePassword != null && !forcePrompt) {
        try {
          final decrypted = await DocumentCryptoService.decryptPdfBytes(bytes, _activePassword!);
          if (!mounted) return;
          setState(() {
            _decryptedPdfBytes = decrypted;
            _isLocked = false;
            _isCheckingDocument = false;
            _reloadKey = UniqueKey();
          });
          return;
        } on InvalidPasswordException {
          // Prompt user again below
        }
      }

      await _promptForPdfPassword(bytes);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = 'Unable to open PDF document: $e';
        _isCheckingDocument = false;
      });
    }
  }

  Future<void> _promptForPdfPassword(Uint8List encryptedBytes) async {
    String? errorMsg;

    while (mounted) {
      final entered = await PasswordPromptDialog.show(
        context,
        documentName: _activeDoc.name,
        errorMessage: errorMsg,
      );

      if (!mounted) return;
      if (entered == null) {
        setState(() {
          _isLocked = true;
          _isCheckingDocument = false;
          _errorMessage = null;
        });
        return;
      }

      // Show lightweight unlock spinner while decrypting in memory
      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (_) => const Center(
          child: Card(
            color: SGTheme.surface,
            child: Padding(
              padding: EdgeInsets.all(20),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(color: SGTheme.accent),
                  SizedBox(width: 16),
                  Text('Unlocking PDF...', style: TextStyle(color: SGTheme.text)),
                ],
              ),
            ),
          ),
        ),
      );

      try {
        final decrypted = await DocumentCryptoService.decryptPdfBytes(encryptedBytes, entered);
        if (!mounted) return;
        Navigator.of(context, rootNavigator: true).pop();
        setState(() {
          _activePassword = entered;
          _decryptedPdfBytes = decrypted;
          _isLocked = false;
          _errorMessage = null;
          _isCheckingDocument = false;
          _extractedPagesText = [];
          _reloadKey = UniqueKey();
        });
        return;
      } on InvalidPasswordException {
        if (!mounted) return;
        Navigator.of(context, rootNavigator: true).pop();
        errorMsg = 'Incorrect password. Please try again.';
      } catch (e) {
        if (!mounted) return;
        Navigator.of(context, rootNavigator: true).pop();
        setState(() {
          _errorMessage = 'Failed to unlock PDF: $e';
          _isCheckingDocument = false;
        });
        return;
      }
    }
  }

  void _updateZoom(double newZoom) {
    final clamped = newZoom.clamp(0.35, 5.0);
    if (clamped >= 1.0) {
      _pdfViewerController.zoomLevel = clamped;
    } else {
      _pdfViewerController.zoomLevel = 1.0;
    }
    setState(() {
      _currentZoom = clamped;
    });
  }

  void _onSearch(String query) {
    if (query.trim().isEmpty) {
      _searchResult?.clear();
      setState(() {
        _searchResult = null;
      });
      return;
    }
    _searchResult = _pdfViewerController.searchText(query);
    setState(() {});
  }

  Future<void> _shareFile(String path, String name) async {
    try {
      await Share.shareXFiles(
        [XFile(path)],
        text: "Sharing $name via Social Googol's SG Reader",
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Error sharing file: $e')),
      );
    }
  }

  Future<void> _toggleLiquidMode() async {
    if (_isLiquidMode) {
      setState(() => _isLiquidMode = false);
      return;
    }

    if (_extractedPagesText.isNotEmpty) {
      setState(() => _isLiquidMode = true);
      return;
    }

    setState(() => _isLoadingLiquid = true);
    try {
      final pages = await _powerhouseService.extractPagesText(
        _activeDoc.path,
        password: _activePassword,
      );
      if (!mounted) return;
      setState(() {
        _extractedPagesText = pages;
        _isLiquidMode = true;
        _isLoadingLiquid = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _isLoadingLiquid = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not reflow document: $e')),
      );
    }
  }

  Future<void> _showFillAndSignDialog() async {
    if (_isLocked) return;
    final signatureBytes = await SignaturePadDialog.show(context);
    if (signatureBytes == null || !mounted) return;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Center(
        child: CircularProgressIndicator(color: SGTheme.accent),
      ),
    );

    try {
      final targetPage = (_currentPage - 1).clamp(0, (_totalPages > 0 ? _totalPages - 1 : 0));
      final signedPath = await _powerhouseService.stampSignature(
        pdfPath: _activeDoc.path,
        signaturePngBytes: signatureBytes,
        pageIndex: targetPage,
        password: _activePassword,
      );

      final signedFile = File(signedPath);
      final signedBytes = await signedFile.readAsBytes();
      final signedName = signedFile.uri.pathSegments.last;
      final signedDoc = DocumentFile(
        path: signedPath,
        name: signedName,
        sizeInBytes: signedBytes.length,
        type: DocumentType.pdf,
        lastOpened: DateTime.now(),
      );
      await _docService.saveRecentDocument(signedDoc);

      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pop(); // close loader

      setState(() {
        _activeDoc = signedDoc;
        _activePassword = null;
        _decryptedPdfBytes = signedBytes;
        _extractedPagesText = [];
        _reloadKey = UniqueKey();
      });

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Signature stamped on Page $_currentPage and opened as signed copy.'),
          backgroundColor: const Color(0xFF107C41),
          action: SnackBarAction(
            label: 'SHARE',
            textColor: Colors.white,
            onPressed: () => _shareFile(signedDoc.path, signedDoc.name),
          ),
          duration: const Duration(seconds: 4),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pop(); // close loader
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to stamp signature: $e'), backgroundColor: Colors.red),
      );
    }
  }

  Future<void> _compressPdf() async {
    if (_isLocked) return;
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Center(
        child: Card(
          color: SGTheme.surface,
          child: Padding(
            padding: EdgeInsets.all(24.0),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                CircularProgressIndicator(color: SGTheme.accent),
                SizedBox(height: 16),
                Text('Optimizing & Compressing PDF...', style: TextStyle(color: Colors.white)),
              ],
            ),
          ),
        ),
      ),
    );

    try {
      final compressedDoc = await _powerhouseService.compressPdf(
        _activeDoc.path,
        password: _activePassword,
      );
      await _docService.saveRecentDocument(compressedDoc);

      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pop(); // close loader

      final originalKb = (_activeDoc.sizeInBytes / 1024).round();
      final compressedKb = (compressedDoc.sizeInBytes / 1024).round();
      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: SGTheme.surface,
          title: const Text('PDF Compressed Successfully', style: TextStyle(color: Colors.white)),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Original Size: $originalKb KB', style: const TextStyle(color: SGTheme.textSecondary)),
              Text(
                'Compressed Size: $compressedKb KB',
                style: const TextStyle(color: Color(0xFF66BB6A), fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 10),
              Text(
                'Saved to Recents: ${compressedDoc.name}',
                style: const TextStyle(color: Colors.white70, fontSize: 12),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Close', style: TextStyle(color: SGTheme.textSecondary)),
            ),
            TextButton.icon(
              icon: const Icon(Icons.share_outlined, size: 16, color: SGTheme.accent),
              label: const Text('Share', style: TextStyle(color: SGTheme.accent)),
              onPressed: () {
                Navigator.pop(ctx);
                _shareFile(compressedDoc.path, compressedDoc.name);
              },
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: SGTheme.accentDeep),
              onPressed: () {
                Navigator.pop(ctx);
                Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => PdfViewerScreen(document: compressedDoc)),
                );
              },
              child: const Text('Open', style: TextStyle(color: Colors.white)),
            ),
          ],
        ),
      );
    } catch (e) {
      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Compression error: $e'), backgroundColor: Colors.red),
      );
    }
  }

  /// Parses a human page range string such as "1-3,5" into sorted 0-based page indices.
  List<int> _parsePageRange(String input, int totalPages) {
    final result = <int>{};
    final parts = input.split(',');
    for (final raw in parts) {
      final part = raw.trim();
      if (part.isEmpty) continue;
      if (part.contains('-')) {
        final bounds = part.split('-');
        if (bounds.length != 2) {
          throw FormatException('Invalid range "$part". Use format like 1-3,5.');
        }
        final start = int.tryParse(bounds[0].trim());
        final end = int.tryParse(bounds[1].trim());
        if (start == null || end == null || start < 1 || end > totalPages || start > end) {
          throw FormatException('Range "$part" is outside valid pages (1-$totalPages).');
        }
        for (int p = start; p <= end; p++) {
          result.add(p - 1);
        }
      } else {
        final single = int.tryParse(part);
        if (single == null || single < 1 || single > totalPages) {
          throw FormatException('Page "$part" is outside valid pages (1-$totalPages).');
        }
        result.add(single - 1);
      }
    }
    final sorted = result.toList()..sort();
    return sorted;
  }

  void _showExtractPagesDialog() {
    if (_isLocked || _totalPages <= 0) return;
    final rangeController = TextEditingController(text: '$_currentPage');
    String? errorText;

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          backgroundColor: SGTheme.surface,
          title: const Text('Split / Extract Pages', style: TextStyle(color: SGTheme.text)),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Enter page numbers or ranges (1-$_totalPages), e.g. 1-3,5:',
                style: const TextStyle(color: SGTheme.textSecondary, fontSize: 12.5),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: rangeController,
                autofocus: true,
                style: const TextStyle(color: SGTheme.text),
                decoration: InputDecoration(
                  labelText: 'Pages to Extract',
                  labelStyle: const TextStyle(color: SGTheme.accent),
                  errorText: errorText,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel', style: TextStyle(color: SGTheme.textSecondary)),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: SGTheme.accentDeep),
              onPressed: () async {
                List<int> indices;
                try {
                  indices = _parsePageRange(rangeController.text, _totalPages);
                  if (indices.isEmpty) {
                    setDialogState(() => errorText = 'Enter at least one page.');
                    return;
                  }
                } catch (e) {
                  setDialogState(() => errorText = e.toString().replaceFirst('FormatException: ', ''));
                  return;
                }
                Navigator.pop(ctx);
                await _executeExtractPages(indices);
              },
              child: const Text('Extract PDF', style: TextStyle(color: Colors.white)),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _executeExtractPages(List<int> pageIndices) async {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Center(child: CircularProgressIndicator(color: SGTheme.accent)),
    );

    try {
      final extractedDoc = await _powerhouseService.extractPages(
        inputPath: _activeDoc.path,
        pageIndices: pageIndices,
        password: _activePassword,
      );
      await _docService.saveRecentDocument(extractedDoc);

      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pop();

      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: SGTheme.surface,
          title: const Text('Pages Extracted', style: TextStyle(color: SGTheme.text)),
          content: Text(
            'Created "${extractedDoc.name}" (${pageIndices.length} ${pageIndices.length == 1 ? "page" : "pages"}) and added to Recents.',
            style: const TextStyle(color: SGTheme.textSecondary, fontSize: 13),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Close', style: TextStyle(color: SGTheme.textSecondary)),
            ),
            TextButton.icon(
              icon: const Icon(Icons.share_outlined, size: 16, color: SGTheme.accent),
              label: const Text('Share', style: TextStyle(color: SGTheme.accent)),
              onPressed: () {
                Navigator.pop(ctx);
                _shareFile(extractedDoc.path, extractedDoc.name);
              },
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: SGTheme.accentDeep),
              onPressed: () {
                Navigator.pop(ctx);
                Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => PdfViewerScreen(document: extractedDoc)),
                );
              },
              child: const Text('Open', style: TextStyle(color: Colors.white)),
            ),
          ],
        ),
      );
    } catch (e) {
      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to extract pages: $e'), backgroundColor: Colors.red),
      );
    }
  }

  void _showEditPdfDialog() {
    if (_isLocked) return;
    final textController = TextEditingController();
    String selectedPosition = 'top';

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: SGTheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) => Padding(
          padding: EdgeInsets.only(
            left: 20,
            right: 20,
            top: 20,
            bottom: MediaQuery.of(ctx).viewInsets.bottom + 20,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    'Edit & Annotate PDF',
                    style: TextStyle(color: SGTheme.text, fontSize: 17, fontWeight: FontWeight.bold),
                  ),
                  IconButton(
                    tooltip: 'Close',
                    icon: const Icon(Icons.close, color: SGTheme.textMuted),
                    onPressed: () => Navigator.pop(ctx),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                'Add an official revision note or stamp to Page $_currentPage.',
                style: const TextStyle(color: SGTheme.textSecondary, fontSize: 13),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: textController,
                autofocus: true,
                style: const TextStyle(color: SGTheme.text),
                decoration: InputDecoration(
                  labelText: 'Note / Endorsement Text',
                  hintText: 'e.g. Verified by Social Googol, Approved, Reviewed...',
                  labelStyle: const TextStyle(color: SGTheme.accent),
                  hintStyle: const TextStyle(color: SGTheme.textMuted),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: const BorderSide(color: SGTheme.accent),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  const Text('Position: ', style: TextStyle(color: SGTheme.textSecondary, fontSize: 13)),
                  const SizedBox(width: 8),
                  ChoiceChip(
                    label: const Text('Top Header'),
                    selected: selectedPosition == 'top',
                    selectedColor: SGTheme.accentDeep,
                    labelStyle: TextStyle(
                      color: selectedPosition == 'top' ? Colors.white : SGTheme.text,
                      fontSize: 12,
                    ),
                    onSelected: (val) {
                      if (val) setSheetState(() => selectedPosition = 'top');
                    },
                  ),
                  const SizedBox(width: 8),
                  ChoiceChip(
                    label: const Text('Bottom Footer'),
                    selected: selectedPosition == 'bottom',
                    selectedColor: SGTheme.accentDeep,
                    labelStyle: TextStyle(
                      color: selectedPosition == 'bottom' ? Colors.white : SGTheme.text,
                      fontSize: 12,
                    ),
                    onSelected: (val) {
                      if (val) setSheetState(() => selectedPosition = 'bottom');
                    },
                  ),
                ],
              ),
              const SizedBox(height: 20),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  icon: const Icon(Icons.save_outlined, color: Colors.white),
                  label: const Text(
                    'Save Changes to PDF',
                    style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                  ),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: SGTheme.accentDeep,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  ),
                  onPressed: () async {
                    final note = textController.text.trim();
                    if (note.isEmpty) return;
                    Navigator.pop(ctx);
                    await _savePdfNote(note, selectedPosition);
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _savePdfNote(String note, String position) async {
    try {
      await _docService.addPdfAnnotation(
        _activeDoc.path,
        pageIndex: _currentPage > 0 ? _currentPage - 1 : 0,
        text: note,
        position: position,
        password: _activePassword,
      );

      final updatedBytes = await File(_activeDoc.path).readAsBytes();
      final outcome = await _docService.persistEditedDocument(_activeDoc, updatedBytes);
      await _preparePdfDocument();

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(outcome.userMessage),
          backgroundColor: const Color(0xFF4F7A4A),
          duration: const Duration(seconds: 3),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Error saving PDF note: $e'),
          backgroundColor: const Color(0xFFE5534B),
        ),
      );
    }
  }

  void _showWatermarkRedactDialog() {
    if (_isLocked) return;
    String selectedArea = 'footer';

    showModalBottomSheet(
      context: context,
      backgroundColor: SGTheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) => Padding(
          padding: const EdgeInsets.all(20.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: SGTheme.accent.withOpacity(0.15),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: const Icon(Icons.cleaning_services_outlined, color: SGTheme.accent, size: 24),
                  ),
                  const SizedBox(width: 12),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Remove Watermark from PDF',
                        style: TextStyle(color: SGTheme.text, fontSize: 17, fontWeight: FontWeight.bold),
                      ),
                      Text(
                        'Clean unwanted stamps or footers on Page $_currentPage',
                        style: const TextStyle(color: SGTheme.textSecondary, fontSize: 12),
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 16),
              const Text('Select Watermark Location on Page:', style: TextStyle(color: SGTheme.textSecondary, fontSize: 13)),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                children: [
                  ChoiceChip(
                    label: const Text('Bottom Footer'),
                    selected: selectedArea == 'footer',
                    selectedColor: SGTheme.accentDeep,
                    labelStyle: TextStyle(color: selectedArea == 'footer' ? Colors.white : SGTheme.text),
                    onSelected: (val) {
                      if (val) setSheetState(() => selectedArea = 'footer');
                    },
                  ),
                  ChoiceChip(
                    label: const Text('Top Header'),
                    selected: selectedArea == 'header',
                    selectedColor: SGTheme.accentDeep,
                    labelStyle: TextStyle(color: selectedArea == 'header' ? Colors.white : SGTheme.text),
                    onSelected: (val) {
                      if (val) setSheetState(() => selectedArea = 'header');
                    },
                  ),
                  ChoiceChip(
                    label: const Text('Bottom-Right Corner'),
                    selected: selectedArea == 'bottom_right',
                    selectedColor: SGTheme.accentDeep,
                    labelStyle: TextStyle(color: selectedArea == 'bottom_right' ? Colors.white : SGTheme.text),
                    onSelected: (val) {
                      if (val) setSheetState(() => selectedArea = 'bottom_right');
                    },
                  ),
                ],
              ),
              const SizedBox(height: 20),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: SGTheme.accent,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  ),
                  icon: const Icon(Icons.cleaning_services_outlined, size: 20),
                  label: const Text('Clean Watermark on Current Page'),
                  onPressed: () async {
                    Navigator.pop(ctx);
                    await _applyPdfWhiteout(selectedArea);
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _applyPdfWhiteout(String area) async {
    try {
      await _docService.redactPdfWatermarkArea(
        _activeDoc.path,
        pageIndex: _currentPage > 0 ? _currentPage - 1 : 0,
        area: area,
        password: _activePassword,
      );

      final updatedBytes = await File(_activeDoc.path).readAsBytes();
      final outcome = await _docService.persistEditedDocument(_activeDoc, updatedBytes);
      await _preparePdfDocument();

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Watermark cleared. ${outcome.userMessage}'),
          backgroundColor: const Color(0xFF4F7A4A),
          duration: const Duration(seconds: 3),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Error cleaning PDF watermark: $e')),
      );
    }
  }

  Widget _buildPdfViewer() {
    if (_decryptedPdfBytes != null) {
      return SfPdfViewer.memory(
        _decryptedPdfBytes!,
        key: _reloadKey,
        controller: _pdfViewerController,
        canShowPasswordDialog: false,
        canShowScrollHead: true,
        canShowScrollStatus: true,
        enableDoubleTapZooming: true,
        enableTextSelection: true,
        maxZoomLevel: 5.0,
        pageLayoutMode: PdfPageLayoutMode.continuous,
        scrollDirection: PdfScrollDirection.vertical,
        onDocumentLoaded: (PdfDocumentLoadedDetails details) {
          setState(() {
            _totalPages = details.document.pages.count;
          });
        },
        onZoomLevelChanged: (PdfZoomDetails details) {
          if (details.newZoomLevel >= 1.0) {
            setState(() => _currentZoom = details.newZoomLevel);
          }
        },
        onPageChanged: (PdfPageChangedDetails details) {
          setState(() => _currentPage = details.newPageNumber);
        },
        onDocumentLoadFailed: (PdfDocumentLoadFailedDetails details) {
          if (DocumentCryptoService.isPasswordError(details.description)) {
            _preparePdfDocument(forcePrompt: true);
            return;
          }
          setState(() {
            _errorMessage = 'Unable to render PDF document: ${details.description}';
          });
        },
      );
    }

    return SfPdfViewer.file(
      File(_activeDoc.path),
      key: _reloadKey,
      controller: _pdfViewerController,
      canShowPasswordDialog: false,
      canShowScrollHead: true,
      canShowScrollStatus: true,
      enableDoubleTapZooming: true,
      enableTextSelection: true,
      maxZoomLevel: 5.0,
      pageLayoutMode: PdfPageLayoutMode.continuous,
      scrollDirection: PdfScrollDirection.vertical,
      onDocumentLoaded: (PdfDocumentLoadedDetails details) {
        setState(() {
          _totalPages = details.document.pages.count;
        });
      },
      onZoomLevelChanged: (PdfZoomDetails details) {
        if (details.newZoomLevel >= 1.0) {
          setState(() => _currentZoom = details.newZoomLevel);
        }
      },
      onPageChanged: (PdfPageChangedDetails details) {
        setState(() => _currentPage = details.newPageNumber);
      },
      onDocumentLoadFailed: (PdfDocumentLoadFailedDetails details) {
        if (DocumentCryptoService.isPasswordError(details.description)) {
          _preparePdfDocument(forcePrompt: true);
          return;
        }
        setState(() {
          _errorMessage = 'Unable to render PDF document: ${details.description}';
        });
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: SGTheme.bgDark,
      appBar: AppBar(
        backgroundColor: SGTheme.surface,
        title: _isSearching
            ? TextField(
                controller: _searchController,
                autofocus: true,
                style: const TextStyle(color: SGTheme.text, fontSize: 15),
                decoration: InputDecoration(
                  hintText: 'Search in PDF...',
                  hintStyle: const TextStyle(color: SGTheme.textMuted),
                  border: InputBorder.none,
                  suffixIcon: _searchResult != null && _searchResult!.totalInstanceCount > 0
                      ? Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              '${_searchResult!.currentInstanceIndex} of ${_searchResult!.totalInstanceCount}',
                              style: const TextStyle(color: SGTheme.accent, fontSize: 12),
                            ),
                            IconButton(
                              tooltip: 'Previous match',
                              icon: const Icon(Icons.keyboard_arrow_up, color: SGTheme.text, size: 20),
                              onPressed: () => _searchResult?.previousInstance(),
                            ),
                            IconButton(
                              tooltip: 'Next match',
                              icon: const Icon(Icons.keyboard_arrow_down, color: SGTheme.text, size: 20),
                              onPressed: () => _searchResult?.nextInstance(),
                            ),
                          ],
                        )
                      : null,
                ),
                onChanged: _onSearch,
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _activeDoc.name,
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: SGTheme.text),
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (_totalPages > 0)
                    Text(
                      'Page $_currentPage of $_totalPages${_activePassword != null ? " • Unlocked" : ""}',
                      style: const TextStyle(fontSize: 11, color: SGTheme.textSecondary),
                    ),
                ],
              ),
        actions: [
          IconButton(
            icon: Icon(
              _isLiquidMode ? Icons.auto_stories : Icons.auto_stories_outlined,
              color: _isLiquidMode ? Colors.amber : SGTheme.accent,
            ),
            tooltip: _isLiquidMode ? 'Exit Liquid Reflow' : 'Liquid Mode (Mobile Reflow & TTS)',
            onPressed: _isLocked ? null : _toggleLiquidMode,
          ),
          IconButton(
            icon: const Icon(Icons.draw, color: SGTheme.accent, size: 22),
            tooltip: 'Digital Signature (Fill & Sign)',
            onPressed: _isLocked ? null : _showFillAndSignDialog,
          ),
          IconButton(
            tooltip: _isSearching ? 'Close search' : 'Search PDF',
            icon: Icon(_isSearching ? Icons.close : Icons.search, color: SGTheme.text),
            onPressed: _isLocked
                ? null
                : () {
                    setState(() {
                      if (_isSearching) {
                        _isSearching = false;
                        _searchResult?.clear();
                        _searchResult = null;
                        _searchController.clear();
                      } else {
                        _isSearching = true;
                      }
                    });
                  },
          ),
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert, color: SGTheme.text),
            tooltip: 'PDF Powerhouse Tools',
            onSelected: (val) {
              if (val == 'compress') {
                _compressPdf();
              } else if (val == 'extract') {
                _showExtractPagesDialog();
              } else if (val == 'watermark') {
                _showWatermarkRedactDialog();
              } else if (val == 'note') {
                _showEditPdfDialog();
              } else if (val == 'share') {
                _shareFile(_activeDoc.path, _activeDoc.name);
              }
            },
            itemBuilder: (ctx) => const [
              PopupMenuItem(
                value: 'compress',
                child: Row(
                  children: [
                    Icon(Icons.compress, size: 18, color: Color(0xFF107C41)),
                    SizedBox(width: 8),
                    Text('Compress PDF (<2MB)'),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'extract',
                child: Row(
                  children: [
                    Icon(Icons.content_cut_rounded, size: 18, color: SGTheme.accent),
                    SizedBox(width: 8),
                    Text('Split / Extract Pages'),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'watermark',
                child: Row(
                  children: [
                    Icon(Icons.cleaning_services_outlined, size: 18, color: SGTheme.accent),
                    SizedBox(width: 8),
                    Text('Remove Watermark'),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'note',
                child: Row(
                  children: [
                    Icon(Icons.edit_note, size: 18, color: SGTheme.accent),
                    SizedBox(width: 8),
                    Text('Add Note & Annotate'),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'share',
                child: Row(
                  children: [
                    Icon(Icons.share_outlined, size: 18, color: SGTheme.accent),
                    SizedBox(width: 8),
                    Text('Share PDF'),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
      body: _isCheckingDocument || _isLoadingLiquid
          ? Center(
              child: Card(
                color: SGTheme.surface,
                child: Padding(
                  padding: const EdgeInsets.all(24.0),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const CircularProgressIndicator(color: SGTheme.accent),
                      const SizedBox(height: 16),
                      Text(
                        _isLoadingLiquid
                            ? 'Reflowing Pages for Mobile & TTS...'
                            : 'Preparing PDF securely...',
                        style: const TextStyle(color: Colors.white),
                      ),
                    ],
                  ),
                ),
              ),
            )
          : _isLocked
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24.0),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(Icons.lock_outline_rounded, color: SGTheme.accent, size: 54),
                        const SizedBox(height: 16),
                        const Text(
                          'This PDF is password-protected',
                          style: TextStyle(color: SGTheme.text, fontSize: 17, fontWeight: FontWeight.bold),
                        ),
                        const SizedBox(height: 8),
                        const Text(
                          'Enter the password to decrypt and read this document safely on your device.',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: SGTheme.textSecondary, fontSize: 13),
                        ),
                        const SizedBox(height: 20),
                        ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(backgroundColor: SGTheme.accentDeep),
                          icon: const Icon(Icons.lock_open_rounded, color: Colors.white),
                          label: const Text('Enter Password', style: TextStyle(color: Colors.white)),
                          onPressed: () => _preparePdfDocument(forcePrompt: true),
                        ),
                        const SizedBox(height: 8),
                        TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text('Go Back', style: TextStyle(color: SGTheme.textSecondary)),
                        ),
                      ],
                    ),
                  ),
                )
              : _isLiquidMode
                  ? LiquidReaderView(
                      pagesText: _extractedPagesText,
                      documentTitle: _activeDoc.name,
                      onExitLiquidMode: () => setState(() => _isLiquidMode = false),
                    )
                  : _errorMessage != null
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24.0),
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                const Icon(Icons.error_outline, color: SGTheme.accent, size: 48),
                                const SizedBox(height: 16),
                                Text(
                                  _errorMessage!,
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(color: SGTheme.textSecondary, fontSize: 14),
                                ),
                                const SizedBox(height: 20),
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    OutlinedButton(
                                      onPressed: () => _preparePdfDocument(),
                                      child: const Text('Retry', style: TextStyle(color: SGTheme.accent)),
                                    ),
                                    const SizedBox(width: 12),
                                    ElevatedButton(
                                      style: ElevatedButton.styleFrom(backgroundColor: SGTheme.accentDeep),
                                      onPressed: () => Navigator.pop(context),
                                      child: const Text('Go Back', style: TextStyle(color: Colors.white)),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        )
                      : Stack(
                          children: [
                            Listener(
                              onPointerDown: (event) {
                                _pointerPositions[event.pointer] = event.position;
                                if (_pointerPositions.length == 2) {
                                  final keys = _pointerPositions.keys.toList();
                                  _initialPinchDistance =
                                      (_pointerPositions[keys[0]]! - _pointerPositions[keys[1]]!).distance;
                                  _pinchStartZoom = _currentZoom;
                                }
                              },
                              onPointerMove: (event) {
                                if (_pointerPositions.containsKey(event.pointer)) {
                                  _pointerPositions[event.pointer] = event.position;
                                }
                                if (_pointerPositions.length == 2 && _initialPinchDistance > 10.0) {
                                  final keys = _pointerPositions.keys.toList();
                                  final currentDist =
                                      (_pointerPositions[keys[0]]! - _pointerPositions[keys[1]]!).distance;
                                  final ratio = currentDist / _initialPinchDistance;
                                  final targetZoom = (_pinchStartZoom * ratio).clamp(0.35, 5.0);
                                  if (targetZoom < 1.0 || _currentZoom < 1.0) {
                                    _updateZoom(targetZoom);
                                  }
                                }
                              },
                              onPointerUp: (event) {
                                _pointerPositions.remove(event.pointer);
                                if (_pointerPositions.length < 2) {
                                  _initialPinchDistance = 0.0;
                                }
                              },
                              onPointerCancel: (event) {
                                _pointerPositions.remove(event.pointer);
                                if (_pointerPositions.length < 2) {
                                  _initialPinchDistance = 0.0;
                                }
                              },
                              child: Transform.scale(
                                scale: _currentZoom < 1.0 ? _currentZoom : 1.0,
                                alignment: Alignment.topCenter,
                                child: _buildPdfViewer(),
                              ),
                            ),
                            Positioned(
                              bottom: 24,
                              right: 18,
                              child: ZoomControlsDock(
                                currentZoom: _currentZoom,
                                minZoom: 0.35,
                                maxZoom: 5.0,
                                onZoomIn: () => _updateZoom(_currentZoom + 0.25),
                                onZoomOut: () => _updateZoom(_currentZoom - 0.25),
                                onResetZoom: () => _updateZoom(1.0),
                              ),
                            ),
                          ],
                        ),
    );
  }
}
