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
import '../widgets/password_prompt_dialog.dart';
import '../widgets/zoom_controls_dock.dart';

class ExcelEditorScreen extends StatefulWidget {
  final DocumentFile document;

  const ExcelEditorScreen({Key? key, required this.document}) : super(key: key);

  @override
  State<ExcelEditorScreen> createState() => _ExcelEditorScreenState();
}

class _ExcelEditorScreenState extends State<ExcelEditorScreen> {
  final DocumentService _docService = DocumentService();
  WebViewController? _controller;
  bool _isWebViewReady = false;
  bool _isPreparing = true;
  bool _isLocked = false;
  String? _errorMessage;
  Uint8List? _pendingBytes;
  double _currentZoom = 1.0;

  @override
  void initState() {
    super.initState();
    _prepareSpreadsheet();
  }

  Future<void> _prepareSpreadsheet() async {
    if (mounted) {
      setState(() {
        _isPreparing = true;
        _isLocked = false;
        _errorMessage = null;
      });
    }

    try {
      final file = File(widget.document.path);
      if (!await file.exists()) {
        if (!mounted) return;
        setState(() {
          _errorMessage = 'Spreadsheet file does not exist on disk.';
          _isPreparing = false;
        });
        return;
      }

      final bytes = await file.readAsBytes();
      if (DocumentCryptoService.isEncryptedOfficeBytes(bytes)) {
        final unlocked = await _promptAndDecryptOffice();
        if (unlocked == null) return;
        _pendingBytes = unlocked;
      } else {
        _pendingBytes = bytes;
      }

      _initOrSendToWebView();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = 'Unable to open spreadsheet: $e';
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
                  CircularProgressIndicator(color: Color(0xFF107C41)),
                  SizedBox(width: 16),
                  Text('Decrypting spreadsheet...', style: TextStyle(color: SGTheme.text)),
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
          _errorMessage = 'Failed to decrypt spreadsheet: $e';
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
        ..setBackgroundColor(SGTheme.bgDark)
        ..addJavaScriptChannel(
          'SGReaderBridge',
          onMessageReceived: (JavaScriptMessage msg) {
            _handleBridgeMessage(msg.message);
          },
        )
        ..loadFlutterAsset('assets/offline_editors/excel/excel_editor.html');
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
      // JSON-encode both arguments so filenames with apostrophes, backslashes, or Unicode never break JS
      await controller.runJavaScript(
        'window.loadDocument(${jsonEncode(base64String)}, ${jsonEncode(widget.document.name)});',
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Error loading spreadsheet: $e')),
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
            _currentZoom = (payload['zoom'] as num).toDouble().clamp(0.35, 3.5);
          });
        }
      } else if (action == 'save') {
        final b64 = payload['base64'] as String?;
        final format = payload['format'] as String?;
        if (b64 != null) {
          _saveFileFromBase64(b64, format: format);
        }
      } else if (action == 'error') {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text("Spreadsheet engine: ${payload['error']}"),
              backgroundColor: SGTheme.accentDeep,
            ),
          );
        }
      }
    } catch (e) {
      debugPrint('Bridge parsing error: $e');
    }
  }

  Future<void> _saveFileFromBase64(String base64Data, {String? format}) async {
    try {
      final bytes = base64Decode(base64Data);
      // Never write .xlsx bytes into a .xls file — save as a clean .xlsx copy instead
      final isLegacyXls = widget.document.name.toLowerCase().endsWith('.xls') && format != 'csv';
      final overrideName = isLegacyXls
          ? '${widget.document.name.substring(0, widget.document.name.length - 4)}.xlsx'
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
          type: DocumentType.excel,
          lastOpened: DateTime.now(),
        ));
      }

      if (!mounted) return;
      final message = isLegacyXls
          ? 'Saved upgraded workbook copy as ${overrideName!}.'
          : outcome.userMessage;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(message),
          backgroundColor: const Color(0xFF4F7A4A),
          duration: const Duration(seconds: 3),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to save spreadsheet: $e'), backgroundColor: Colors.red),
      );
    }
  }

  void _triggerSave() {
    _controller?.runJavaScript('window.saveDocument();');
  }

  Future<void> _shareSpreadsheet() async {
    try {
      await Share.shareXFiles(
        [XFile(widget.document.path)],
        text: "Sharing spreadsheet ${widget.document.name} via Social Googol's SG Reader",
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Error sharing file: $e')),
      );
    }
  }

  void _updateZoom(double newZoom) {
    final clamped = newZoom.clamp(0.35, 3.5);
    _controller?.runJavaScript('window.setZoomScale($clamped);');
    setState(() {
      _currentZoom = clamped;
    });
  }

  @override
  Widget build(BuildContext context) {
    final bool actionsEnabled = !_isPreparing && !_isLocked && _errorMessage == null;

    return Scaffold(
      backgroundColor: const Color(0xFFF3F2F1),
      appBar: AppBar(
        backgroundColor: const Color(0xFF107C41),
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
            const Text(
              'Microsoft Excel (.xlsx, .xls, .csv)',
              style: TextStyle(fontSize: 11, color: Color(0xFFD0F0DC), fontWeight: FontWeight.w500),
            ),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.save_outlined, color: Colors.white),
            tooltip: 'Save Spreadsheet',
            onPressed: actionsEnabled ? _triggerSave : null,
          ),
          IconButton(
            icon: const Icon(Icons.share_outlined, color: Colors.white),
            tooltip: 'Share Spreadsheet',
            onPressed: _shareSpreadsheet,
          ),
        ],
      ),
      body: SafeArea(
        child: _isPreparing
            ? const Center(child: CircularProgressIndicator(color: Color(0xFF107C41)))
            : _isLocked
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          const Icon(Icons.lock_outline_rounded, color: Color(0xFF107C41), size: 54),
                          const SizedBox(height: 16),
                          const Text(
                            'This Excel workbook is password-protected',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: Color(0xFF242424), fontSize: 17, fontWeight: FontWeight.bold),
                          ),
                          const SizedBox(height: 16),
                          ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF107C41)),
                            icon: const Icon(Icons.lock_open_rounded, color: Colors.white),
                            label: const Text('Enter Password', style: TextStyle(color: Colors.white)),
                            onPressed: _prepareSpreadsheet,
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
                                style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF107C41)),
                                onPressed: _prepareSpreadsheet,
                                child: const Text('Retry', style: TextStyle(color: Colors.white)),
                              ),
                            ],
                          ),
                        ),
                      )
                    : Stack(
                        children: [
                          // Single authoritative pinch handler lives inside excel_editor.html JS
                          WebViewWidget(controller: _controller!),
                          Positioned(
                            bottom: 24,
                            right: 18,
                            child: ZoomControlsDock(
                              currentZoom: _currentZoom,
                              minZoom: 0.35,
                              maxZoom: 3.5,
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
