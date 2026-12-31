import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';
import '../constants/theme.dart';
import '../models/document_file.dart';
import '../services/document_crypto_service.dart';
import '../services/document_service.dart';
import '../widgets/password_prompt_dialog.dart';
import '../widgets/zoom_controls_dock.dart';

class PptxViewerScreen extends StatefulWidget {
  final DocumentFile document;

  const PptxViewerScreen({Key? key, required this.document}) : super(key: key);

  @override
  State<PptxViewerScreen> createState() => _PptxViewerScreenState();
}

class _PptxViewerScreenState extends State<PptxViewerScreen> {
  final DocumentService _docService = DocumentService();
  List<PptxSlideData> _slides = [];
  Uint8List? _archiveBytes;
  bool _isLoading = true;
  bool _isLocked = false;
  bool _isLegacyBinary = false;
  bool _hasUnsavedEdits = false;
  String? _errorMessage;
  int _currentSlideIndex = 0;
  final PageController _pageController = PageController();
  double _currentZoom = 1.0;

  // Multi-touch pinch tracking for real-time finger zoom & pan
  final Map<int, Offset> _pointerPositions = {};
  double _initialPinchDistance = 0.0;
  double _pinchStartZoom = 1.0;
  Offset _panOffset = Offset.zero;
  Offset _lastFocalPoint = Offset.zero;

  @override
  void initState() {
    super.initState();
    _loadPptx();
  }

  Future<void> _loadPptx() async {
    if (mounted) {
      setState(() {
        _isLoading = true;
        _isLocked = false;
        _isLegacyBinary = false;
        _errorMessage = null;
      });
    }

    try {
      final file = File(widget.document.path);
      if (!await file.exists()) {
        if (!mounted) return;
        setState(() {
          _errorMessage = 'Presentation file does not exist on disk.';
          _isLoading = false;
        });
        return;
      }

      Uint8List bytes = await file.readAsBytes();
      if (DocumentCryptoService.isEncryptedOfficeBytes(bytes)) {
        final unlocked = await _promptAndDecryptOffice();
        if (unlocked == null) return;
        bytes = unlocked;
      } else if (DocumentCryptoService.isOle2Bytes(bytes)) {
        if (!mounted) return;
        setState(() {
          _isLegacyBinary = true;
          _isLoading = false;
        });
        return;
      }

      final parsed = await _docService.parsePptxSlidesFromBytes(bytes);
      if (!mounted) return;
      setState(() {
        _archiveBytes = bytes;
        _slides = parsed;
        _currentSlideIndex = 0;
        _isLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = 'Unable to parse PowerPoint presentation: $e';
        _isLoading = false;
      });
    }
  }

  Future<Uint8List?> _promptAndDecryptOffice() async {
    String? errorMsg;
    while (mounted) {
      final entered = await PasswordPromptDialog.show(
        context,
        documentName: widget.document.name,
        errorMessage: errorMsg,
      );
      if (!mounted) return null;
      if (entered == null) {
        setState(() {
          _isLocked = true;
          _isLoading = false;
        });
        return null;
      }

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
                  CircularProgressIndicator(color: Color(0xFFC43E1C)),
                  SizedBox(width: 16),
                  Text('Decrypting presentation...', style: TextStyle(color: SGTheme.text)),
                ],
              ),
            ),
          ),
        ),
      );

      try {
        final decrypted = await DocumentCryptoService.decryptOfficeFile(
          widget.document.path,
          entered,
        );
        if (!mounted) return null;
        Navigator.of(context, rootNavigator: true).pop();
        return decrypted;
      } on InvalidPasswordException {
        if (!mounted) return null;
        Navigator.of(context, rootNavigator: true).pop();
        errorMsg = 'Incorrect password. Please try again.';
      } catch (e) {
        if (!mounted) return null;
        Navigator.of(context, rootNavigator: true).pop();
        setState(() {
          _errorMessage = 'Failed to decrypt presentation: $e';
          _isLoading = false;
        });
        return null;
      }
    }
    return null;
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  void _updateZoom(double newZoom) {
    final clamped = newZoom.clamp(0.35, 4.0);
    setState(() {
      _currentZoom = clamped;
      if (clamped <= 1.0) {
        _panOffset = Offset.zero;
      }
    });
  }

  Future<void> _saveCurrentSlide(int slideIdx) async {
    final sourceBytes = _archiveBytes;
    if (sourceBytes == null || slideIdx < 0 || slideIdx >= _slides.length) return;

    final slide = _slides[slideIdx];
    final updatedBytes = await _docService.savePptxSlideBytes(
      sourceBytes,
      slideArchivePath: slide.archivePath,
      updatedLines: slide.lines,
    );
    _archiveBytes = updatedBytes;

    final outcome = await _docService.persistEditedDocument(widget.document, updatedBytes);
    if (!outcome.savedToOriginal) {
      final savedFile = File(outcome.savedPath);
      await _docService.saveRecentDocument(DocumentFile(
        path: savedFile.path,
        name: savedFile.uri.pathSegments.last,
        sizeInBytes: updatedBytes.length,
        type: DocumentType.powerpoint,
        lastOpened: DateTime.now(),
      ));
    }

    if (!mounted) return;
    setState(() => _hasUnsavedEdits = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(outcome.userMessage),
        backgroundColor: const Color(0xFF4F7A4A),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Future<void> _sharePresentation() async {
    try {
      await Share.shareXFiles(
        [XFile(widget.document.path)],
        text: "Sharing PowerPoint presentation ${widget.document.name} via Social Googol's SG Reader",
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Error sharing presentation: $e')),
      );
    }
  }

  void _editSlideLine(int slideIdx, int lineIdx, String currentText) {
    final textController = TextEditingController(text: currentText);

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.white,
        title: Text(
          'Edit Line ${lineIdx + 1} (Slide ${_slides[slideIdx].slideNumber})',
          style: const TextStyle(color: Color(0xFF242424), fontSize: 16, fontWeight: FontWeight.bold),
        ),
        content: TextField(
          controller: textController,
          autofocus: true,
          maxLines: 4,
          style: const TextStyle(color: Color(0xFF242424)),
          decoration: InputDecoration(
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
            labelText: 'Slide Text',
            labelStyle: const TextStyle(color: Color(0xFF605E5C)),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(color: Color(0xFFC43E1C), width: 2),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel', style: TextStyle(color: Color(0xFF605E5C))),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFC43E1C),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
            ),
            onPressed: () async {
              final newText = textController.text;
              Navigator.pop(ctx);

              setState(() {
                _slides[slideIdx].lines[lineIdx] = newText;
                _hasUnsavedEdits = true;
              });

              try {
                await _saveCurrentSlide(slideIdx);
              } catch (e) {
                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('Failed to save slide: $e'), backgroundColor: Colors.red),
                );
              }
            },
            child: const Text('Save', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  void _addBulletToSlide() {
    if (_slides.isEmpty) return;
    final textController = TextEditingController();

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.white,
        title: Text(
          'Add Line to Slide ${_slides[_currentSlideIndex].slideNumber}',
          style: const TextStyle(color: Color(0xFF242424), fontSize: 16, fontWeight: FontWeight.bold),
        ),
        content: TextField(
          controller: textController,
          autofocus: true,
          style: const TextStyle(color: Color(0xFF242424)),
          decoration: InputDecoration(
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
            labelText: 'New Line / Bullet',
            labelStyle: const TextStyle(color: Color(0xFF605E5C)),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(color: Color(0xFFC43E1C), width: 2),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel', style: TextStyle(color: Color(0xFF605E5C))),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFC43E1C),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
            ),
            onPressed: () async {
              final newText = textController.text.trim();
              Navigator.pop(ctx);
              if (newText.isEmpty) return;

              setState(() {
                _slides[_currentSlideIndex].lines.add(newText);
                _hasUnsavedEdits = true;
              });

              try {
                await _saveCurrentSlide(_currentSlideIndex);
              } catch (e) {
                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('Failed to save slide: $e'), backgroundColor: Colors.red),
                );
              }
            },
            child: const Text('Add & Save', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool canEdit = !_isLoading && !_isLocked && !_isLegacyBinary && _errorMessage == null && _slides.isNotEmpty;

    return Scaffold(
      backgroundColor: const Color(0xFFEAE9E7),
      appBar: AppBar(
        backgroundColor: const Color(0xFFC43E1C),
        foregroundColor: Colors.white,
        elevation: 1,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.document.name,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: Colors.white),
              overflow: TextOverflow.ellipsis,
            ),
            if (_slides.isNotEmpty)
              Text(
                'Slide ${_currentSlideIndex + 1} of ${_slides.length} • Microsoft PowerPoint',
                style: const TextStyle(fontSize: 11, color: Color(0xFFFFD8CC), fontWeight: FontWeight.w500),
              ),
          ],
        ),
        actions: [
          IconButton(
            icon: Icon(
              _hasUnsavedEdits ? Icons.save : Icons.save_outlined,
              color: Colors.white,
            ),
            tooltip: 'Save Presentation',
            onPressed: canEdit
                ? () async {
                    try {
                      await _saveCurrentSlide(_currentSlideIndex);
                    } catch (e) {
                      if (!mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('Failed to save: $e'), backgroundColor: Colors.red),
                      );
                    }
                  }
                : null,
          ),
          IconButton(
            icon: const Icon(Icons.share_outlined, color: Colors.white),
            tooltip: 'Share Presentation',
            onPressed: _sharePresentation,
          ),
        ],
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator(color: Color(0xFFC43E1C)))
          : _isLocked
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(Icons.lock_outline_rounded, color: Color(0xFFC43E1C), size: 54),
                        const SizedBox(height: 16),
                        const Text(
                          'This PowerPoint file is password-protected',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Color(0xFF242424), fontSize: 17, fontWeight: FontWeight.bold),
                        ),
                        const SizedBox(height: 16),
                        ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFC43E1C)),
                          icon: const Icon(Icons.lock_open_rounded, color: Colors.white),
                          label: const Text('Enter Password', style: TextStyle(color: Colors.white)),
                          onPressed: _loadPptx,
                        ),
                        TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text('Go Back'),
                        ),
                      ],
                    ),
                  ),
                )
              : _isLegacyBinary
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            const Icon(Icons.info_outline_rounded, color: Color(0xFFC43E1C), size: 52),
                            const SizedBox(height: 16),
                            const Text(
                              'Legacy PowerPoint 97-2003 (.ppt) Format',
                              textAlign: TextAlign.center,
                              style: TextStyle(color: Color(0xFF242424), fontSize: 17, fontWeight: FontWeight.bold),
                            ),
                            const SizedBox(height: 10),
                            const Text(
                              'SG Reader supports modern OpenXML PowerPoint (.pptx) files offline. Please re-save this legacy binary .ppt presentation as .pptx and open it again.',
                              textAlign: TextAlign.center,
                              style: TextStyle(color: Color(0xFF605E5C), fontSize: 13, height: 1.45),
                            ),
                            const SizedBox(height: 20),
                            ElevatedButton.icon(
                              style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFC43E1C)),
                              icon: const Icon(Icons.share_outlined, color: Colors.white),
                              label: const Text('Share File', style: TextStyle(color: Colors.white)),
                              onPressed: _sharePresentation,
                            ),
                            TextButton(
                              onPressed: () => Navigator.pop(context),
                              child: const Text('Go Back'),
                            ),
                          ],
                        ),
                      ),
                    )
                  : _errorMessage != null
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                const Icon(Icons.error_outline, color: Color(0xFFC43E1C), size: 48),
                                const SizedBox(height: 14),
                                Text(
                                  _errorMessage!,
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(color: Color(0xFF323130), fontSize: 13.5),
                                ),
                                const SizedBox(height: 18),
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    OutlinedButton(
                                      onPressed: _loadPptx,
                                      child: const Text('Retry'),
                                    ),
                                    const SizedBox(width: 12),
                                    ElevatedButton(
                                      style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFC43E1C)),
                                      onPressed: () => Navigator.pop(context),
                                      child: const Text('Go Back', style: TextStyle(color: Colors.white)),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        )
                      : _slides.isEmpty
                          ? const Center(
                              child: Text(
                                'No slides found in this presentation.',
                                style: TextStyle(color: Color(0xFF605E5C)),
                              ),
                            )
                          : Stack(
                              children: [
                                Listener(
                                  behavior: HitTestBehavior.translucent,
                                  onPointerDown: (event) {
                                    _pointerPositions[event.pointer] = event.position;
                                    if (_pointerPositions.length == 2) {
                                      final keys = _pointerPositions.keys.toList();
                                      _initialPinchDistance =
                                          (_pointerPositions[keys[0]]! - _pointerPositions[keys[1]]!).distance;
                                      _pinchStartZoom = _currentZoom;
                                    } else if (_pointerPositions.length == 1 && _currentZoom > 1.05) {
                                      _lastFocalPoint = event.position;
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
                                      final targetZoom = (_pinchStartZoom * ratio).clamp(0.35, 4.0);
                                      _updateZoom(targetZoom);
                                    } else if (_pointerPositions.length == 1 && _currentZoom > 1.05) {
                                      final delta = event.position - _lastFocalPoint;
                                      _lastFocalPoint = event.position;
                                      setState(() {
                                        _panOffset += delta;
                                      });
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
                                  child: PageView.builder(
                                    controller: _pageController,
                                    physics: _currentZoom > 1.05
                                        ? const NeverScrollableScrollPhysics()
                                        : const PageScrollPhysics(),
                                    itemCount: _slides.length,
                                    onPageChanged: (idx) {
                                      setState(() {
                                        _currentSlideIndex = idx;
                                        _currentZoom = 1.0;
                                        _panOffset = Offset.zero;
                                      });
                                    },
                                    itemBuilder: (ctx, slideIdx) {
                                      final slide = _slides[slideIdx];
                                      final slideLines = slide.lines;
                                      return Transform(
                                        alignment: Alignment.center,
                                        transform: Matrix4.identity()
                                          ..translate(_panOffset.dx, _panOffset.dy)
                                          ..scale(_currentZoom),
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 20.0),
                                          child: Center(
                                            child: AspectRatio(
                                              aspectRatio: 16 / 9,
                                              child: Container(
                                                decoration: BoxDecoration(
                                                  color: Colors.white,
                                                  borderRadius: BorderRadius.circular(10),
                                                  border: Border.all(color: const Color(0xFFD1D1D1), width: 1),
                                                  boxShadow: [
                                                    BoxShadow(
                                                      color: Colors.black.withOpacity(0.12),
                                                      blurRadius: 18,
                                                      offset: const Offset(0, 5),
                                                      spreadRadius: 1,
                                                    ),
                                                  ],
                                                ),
                                                child: Padding(
                                                  padding: const EdgeInsets.all(20.0),
                                                  child: Column(
                                                    crossAxisAlignment: CrossAxisAlignment.start,
                                                    children: [
                                                      Row(
                                                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                                        children: [
                                                          Container(
                                                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                                            decoration: BoxDecoration(
                                                              color: const Color(0xFFC43E1C),
                                                              borderRadius: BorderRadius.circular(4),
                                                            ),
                                                            child: Text(
                                                              'SLIDE ${slide.slideNumber} OF ${_slides.length}',
                                                              style: const TextStyle(
                                                                color: Colors.white,
                                                                fontSize: 10,
                                                                fontWeight: FontWeight.bold,
                                                                letterSpacing: 0.5,
                                                              ),
                                                            ),
                                                          ),
                                                          const Icon(Icons.slideshow_outlined, color: Color(0xFFC43E1C), size: 20),
                                                        ],
                                                      ),
                                                      const Divider(color: Color(0xFFEDEBE9), height: 18, thickness: 1),
                                                      Expanded(
                                                        child: slideLines.isEmpty
                                                            ? const Center(
                                                                child: Text(
                                                                  '(Blank slide — tap Add Bullet to insert text)',
                                                                  style: TextStyle(color: Color(0xFF8A8886), fontSize: 12.5),
                                                                ),
                                                              )
                                                            : ListView.builder(
                                                                itemCount: slideLines.length,
                                                                itemBuilder: (ctx, lineIdx) {
                                                                  final line = slideLines[lineIdx];
                                                                  final isHeading = lineIdx == 0;
                                                                  return InkWell(
                                                                    onTap: () => _editSlideLine(slideIdx, lineIdx, line),
                                                                    borderRadius: BorderRadius.circular(4),
                                                                    child: Padding(
                                                                      padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
                                                                      child: Row(
                                                                        crossAxisAlignment: CrossAxisAlignment.start,
                                                                        children: [
                                                                          if (!isHeading)
                                                                            const Padding(
                                                                              padding: EdgeInsets.only(top: 4, right: 8),
                                                                              child: Text(
                                                                                '•',
                                                                                style: TextStyle(
                                                                                  color: Color(0xFFC43E1C),
                                                                                  fontSize: 16,
                                                                                  fontWeight: FontWeight.bold,
                                                                                ),
                                                                              ),
                                                                            ),
                                                                          Expanded(
                                                                            child: Text(
                                                                              line,
                                                                              style: TextStyle(
                                                                                color: isHeading
                                                                                    ? const Color(0xFFC43E1C)
                                                                                    : const Color(0xFF242424),
                                                                                fontSize: isHeading ? 17 : 14,
                                                                                fontWeight: isHeading ? FontWeight.bold : FontWeight.w400,
                                                                                height: 1.4,
                                                                              ),
                                                                            ),
                                                                          ),
                                                                        ],
                                                                      ),
                                                                    ),
                                                                  );
                                                                },
                                                              ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      );
                                    },
                                  ),
                                ),
                                Positioned(
                                  bottom: 24,
                                  right: 16,
                                  child: ZoomControlsDock(
                                    currentZoom: _currentZoom,
                                    minZoom: 0.35,
                                    maxZoom: 4.0,
                                    onZoomIn: () => _updateZoom(_currentZoom + 0.25),
                                    onZoomOut: () => _updateZoom(_currentZoom - 0.25),
                                    onResetZoom: () => _updateZoom(1.0),
                                  ),
                                ),
                              ],
                            ),
      floatingActionButtonLocation: FloatingActionButtonLocation.startFloat,
      floatingActionButton: canEdit
          ? FloatingActionButton.extended(
              backgroundColor: const Color(0xFFC43E1C),
              icon: const Icon(Icons.add, color: Colors.white),
              label: const Text('Add Bullet', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
              onPressed: _addBulletToSlide,
            )
          : null,
    );
  }
}
