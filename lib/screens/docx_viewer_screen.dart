import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';
import 'package:webview_flutter/webview_flutter.dart';
import '../constants/theme.dart';
import '../models/document_file.dart';
import '../services/document_crypto_service.dart';
import '../services/document_service.dart';
import '../services/watermark_service.dart';
import '../widgets/password_prompt_dialog.dart';
import '../widgets/zoom_controls_dock.dart';

class DocxViewerScreen extends StatefulWidget {
  final DocumentFile document;

  const DocxViewerScreen({Key? key, required this.document}) : super(key: key);

  @override
  State<DocxViewerScreen> createState() => _DocxViewerScreenState();
}

class _DocxViewerScreenState extends State<DocxViewerScreen> {
  final DocumentService _docService = DocumentService();
  WebViewController? _controller;
  bool _isWebViewReady = false;
  bool _isPreparing = true;
  bool _isLocked = false;
  bool _isLegacyBinary = false;
  String? _errorMessage;
  Uint8List? _pendingBytes;
  double _currentZoom = 1.0;

  @override
  void initState() {
    super.initState();
    _prepareDocument();
  }

  Future<void> _prepareDocument() async {
    if (mounted) {
      setState(() {
        _isPreparing = true;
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
          _errorMessage = 'Word document does not exist on disk.';
          _isPreparing = false;
        });
        return;
      }

      final bytes = await file.readAsBytes();
      if (DocumentCryptoService.isEncryptedOfficeBytes(bytes)) {
        final unlocked = await _promptAndDecryptOffice();
        if (unlocked == null) return;
        _pendingBytes = unlocked;
      } else if (DocumentCryptoService.isOle2Bytes(bytes)) {
        if (!mounted) return;
        setState(() {
          _isLegacyBinary = true;
          _isPreparing = false;
        });
        return;
      } else {
        _pendingBytes = bytes;
      }

      _initOrSendToWebView();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = 'Unable to open Word document: $e';
        _isPreparing = false;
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
          _isPreparing = false;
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
                  CircularProgressIndicator(color: SGTheme.accent),
                  SizedBox(width: 16),
                  Text('Decrypting Word file...', style: TextStyle(color: SGTheme.text)),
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
          _errorMessage = 'Failed to decrypt Word document: $e';
          _isPreparing = false;
        });
        return null;
      }
    }
    return null;
  }

  void _initOrSendToWebView() {
    if (_controller == null) {
      _controller = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setBackgroundColor(const Color(0xFFECE8E1))
        ..addJavaScriptChannel(
          'SGReaderBridge',
          onMessageReceived: (JavaScriptMessage msg) {
            _handleBridgeMessage(msg.message);
          },
        )
        ..loadFlutterAsset('assets/offline_editors/word/word_editor.html');
    } else if (_isWebViewReady) {
      _sendDocumentToWebView();
    }

    if (mounted) {
      setState(() {
        _isPreparing = false;
      });
    }
  }

  Future<void> _sendDocumentToWebView() async {
    final controller = _controller;
    final bytes = _pendingBytes;
    if (controller == null || bytes == null) return;

    try {
      final base64String = base64Encode(bytes);
      // JSON-encode both arguments so filenames containing apostrophes, backslashes, or Unicode never break JS
      await controller.runJavaScript(
        'window.loadDocument(${jsonEncode(base64String)}, ${jsonEncode(widget.document.name)});',
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Error loading Word document: $e')),
      );
    }
  }

  void _handleBridgeMessage(String rawJson) {
    try {
      final data = jsonDecode(rawJson) as Map<String, dynamic>;
      final action = data['action'];
      final payload = (data['payload'] as Map?) ?? {};

      if (action == 'ready') {
        _isWebViewReady = true;
        _sendDocumentToWebView();
      } else if (action == 'zoomChanged') {
        if (mounted && payload['zoom'] != null) {
          setState(() {
            _currentZoom = (payload['zoom'] as num).toDouble().clamp(0.35, 4.0);
          });
        }
      } else if (action == 'save') {
        final b64 = payload['base64'] as String?;
        if (b64 != null) {
          _saveFileFromBase64(b64);
        }
      } else if (action == 'error') {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text("Word engine notice: ${payload['error']}"),
              backgroundColor: SGTheme.accentDeep,
            ),
          );
        }
      }
    } catch (e) {
      debugPrint('Bridge parsing error: $e');
    }
  }

  Future<void> _saveFileFromBase64(String base64Data) async {
    try {
      final bytes = base64Decode(base64Data);
      final isLegacy = widget.document.name.toLowerCase().endsWith('.doc');
      final overrideName = isLegacy
          ? '${widget.document.name.substring(0, widget.document.name.length - 4)}.docx'
          : null;

      final outcome = await _docService.persistEditedDocument(
        widget.document,
        bytes,
        overrideFileName: overrideName,
      );
      _pendingBytes = bytes;

      if (!outcome.savedToOriginal) {
        final savedFile = File(outcome.savedPath);
        await _docService.saveRecentDocument(DocumentFile(
          path: savedFile.path,
          name: savedFile.uri.pathSegments.last,
          sizeInBytes: bytes.length,
          type: DocumentType.word,
          lastOpened: DateTime.now(),
        ));
      }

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
        SnackBar(content: Text('Failed to save Word document: $e'), backgroundColor: Colors.red),
      );
    }
  }

  void _triggerSave() {
    _controller?.runJavaScript('window.saveDocument();');
  }

  Future<void> _cleanDocxWatermark() async {
    if (_pendingBytes == null || _isLocked || _isLegacyBinary) return;

    // Work against a temporary copy if the source was encrypted so we never corrupt the original encrypted file
    final watermarkService = WatermarkService();
    final success = await watermarkService.removeDocxWatermark(widget.document.path);
    if (!mounted) return;
    if (success) {
      _pendingBytes = await File(widget.document.path).readAsBytes();
      await _sendDocumentToWebView();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Watermark shapes removed from Word document.'),
          backgroundColor: Color(0xFF4F7A4A),
          duration: Duration(seconds: 3),
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No OpenXML watermarks detected in this document.')),
      );
    }
  }

  Future<void> _shareDocument() async {
    try {
      await Share.shareXFiles(
        [XFile(widget.document.path)],
        text: "Sharing Word document ${widget.document.name} via Social Googol's SG Reader",
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Error sharing file: $e')),
      );
    }
  }

  void _updateZoom(double newZoom) {
    final clamped = newZoom.clamp(0.35, 4.0);
    _controller?.runJavaScript('window.setZoomScale($clamped);');
    setState(() {
      _currentZoom = clamped;
    });
  }

  @override
  Widget build(BuildContext context) {
    final bool actionsEnabled = !_isPreparing && !_isLocked && !_isLegacyBinary && _errorMessage == null;

    return Scaffold(
      backgroundColor: const Color(0xFFEAE9E7),
      appBar: AppBar(
        backgroundColor: const Color(0xFF185ABD),
        iconTheme: const IconThemeData(color: Colors.white),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.document.name,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: Colors.white),
              overflow: TextOverflow.ellipsis,
            ),
            const Text(
              'Microsoft Word (.docx)',
              style: TextStyle(fontSize: 11, color: Color(0xFFE2ECF9)),
            ),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.cleaning_services_outlined, color: Colors.white),
            tooltip: 'Remove Watermark from Word Document',
            onPressed: actionsEnabled ? _cleanDocxWatermark : null,
          ),
          IconButton(
            icon: const Icon(Icons.save_outlined, color: Colors.white),
            tooltip: 'Save Word Document',
            onPressed: actionsEnabled ? _triggerSave : null,
          ),
          IconButton(
            icon: const Icon(Icons.share_outlined, color: Colors.white),
            tooltip: 'Share Word Document',
            onPressed: _shareDocument,
          ),
        ],
      ),
      body: SafeArea(
        child: _isPreparing
            ? const Center(child: CircularProgressIndicator(color: Color(0xFF185ABD)))
            : _isLocked
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          const Icon(Icons.lock_outline_rounded, color: Color(0xFF185ABD), size: 54),
                          const SizedBox(height: 16),
                          const Text(
                            'This Word document is password-protected',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: Color(0xFF242424), fontSize: 17, fontWeight: FontWeight.bold),
                          ),
                          const SizedBox(height: 16),
                          ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF185ABD)),
                            icon: const Icon(Icons.lock_open_rounded, color: Colors.white),
                            label: const Text('Enter Password', style: TextStyle(color: Colors.white)),
                            onPressed: _prepareDocument,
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
                              const Icon(Icons.info_outline_rounded, color: Color(0xFF185ABD), size: 52),
                              const SizedBox(height: 16),
                              const Text(
                                'Legacy Word 97-2003 (.doc) Format',
                                textAlign: TextAlign.center,
                                style: TextStyle(color: Color(0xFF242424), fontSize: 17, fontWeight: FontWeight.bold),
                              ),
                              const SizedBox(height: 10),
                              const Text(
                                'SG Reader edits modern OpenXML Word (.docx) files offline. Please re-save this legacy binary .doc file as .docx in Microsoft Word or LibreOffice and open it again.',
                                textAlign: TextAlign.center,
                                style: TextStyle(color: Color(0xFF605E5C), fontSize: 13, height: 1.45),
                              ),
                              const SizedBox(height: 20),
                              ElevatedButton.icon(
                                style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF185ABD)),
                                icon: const Icon(Icons.share_outlined, color: Colors.white),
                                label: const Text('Share File', style: TextStyle(color: Colors.white)),
                                onPressed: _shareDocument,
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
                                  const Icon(Icons.error_outline, color: Color(0xFFB04A24), size: 48),
                                  const SizedBox(height: 14),
                                  Text(
                                    _errorMessage!,
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(color: Color(0xFF323130), fontSize: 13.5),
                                  ),
                                  const SizedBox(height: 18),
                                  ElevatedButton(
                                    style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF185ABD)),
                                    onPressed: _prepareDocument,
                                    child: const Text('Retry', style: TextStyle(color: Colors.white)),
                                  ),
                                ],
                              ),
                            ),
                          )
                        : Stack(
                            children: [
                              // Single authoritative pinch handler lives inside word_editor.html JS
                              WebViewWidget(controller: _controller!),
                              Positioned(
                                bottom: 24,
                                right: 18,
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
      ),
    );
  }
}
