import 'package:flutter/material.dart';
import '../constants/theme.dart';

/// Branded, reusable password prompt dialog shared across PDF, Word, Excel, and PowerPoint viewers.
class PasswordPromptDialog extends StatefulWidget {
  final String documentName;
  final String? errorMessage;

  const PasswordPromptDialog({
    Key? key,
    required this.documentName,
    this.errorMessage,
  }) : super(key: key);

  /// Shows the modal dialog and returns the entered password string, or null if cancelled.
  static Future<String?> show(
    BuildContext context, {
    required String documentName,
    String? errorMessage,
  }) {
    return showDialog<String?>(
      context: context,
      barrierDismissible: false,
      builder: (_) => PasswordPromptDialog(
        documentName: documentName,
        errorMessage: errorMessage,
      ),
    );
  }

  @override
  State<PasswordPromptDialog> createState() => _PasswordPromptDialogState();
}

class _PasswordPromptDialogState extends State<PasswordPromptDialog> {
  final TextEditingController _controller = TextEditingController();
  bool _obscure = true;
  String? _localError;

  @override
  void initState() {
    super.initState();
    _localError = widget.errorMessage;
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final value = _controller.text;
    if (value.isEmpty) {
      setState(() {
        _localError = 'Please enter the document password.';
      });
      return;
    }
    Navigator.pop(context, value);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: SGTheme.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: const BorderSide(color: SGTheme.borderStrong),
      ),
      title: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: SGTheme.accentSoft,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: SGTheme.accentBorder),
            ),
            child: const Icon(Icons.lock_outline_rounded, color: SGTheme.accent, size: 22),
          ),
          const SizedBox(width: 12),
          const Expanded(
            child: Text(
              'Password Protected',
              style: TextStyle(color: SGTheme.text, fontSize: 17, fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.documentName,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: SGTheme.textSecondary, fontSize: 12.5, fontWeight: FontWeight.w500),
          ),
          const SizedBox(height: 12),
          const Text(
            'Enter the password to unlock and view this document securely on-device.',
            style: TextStyle(color: SGTheme.textMuted, fontSize: 12, height: 1.4),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _controller,
            obscureText: _obscure,
            autofocus: true,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _submit(),
            style: const TextStyle(color: SGTheme.text, fontSize: 14),
            decoration: InputDecoration(
              labelText: 'Document Password',
              labelStyle: const TextStyle(color: SGTheme.accent),
              filled: true,
              fillColor: SGTheme.bgDark,
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: SGTheme.accent, width: 1.5),
              ),
              suffixIcon: IconButton(
                tooltip: _obscure ? 'Show password' : 'Hide password',
                icon: Icon(
                  _obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                  color: SGTheme.textSecondary,
                  size: 20,
                ),
                onPressed: () => setState(() => _obscure = !_obscure),
              ),
            ),
          ),
          if (_localError != null && _localError!.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: const Color(0xFFE5534B).withOpacity(0.12),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0xFFE5534B).withOpacity(0.35)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.error_outline, color: Color(0xFFE5534B), size: 16),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _localError!,
                      style: const TextStyle(color: Color(0xFFFF8A80), fontSize: 11.5),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, null),
          child: const Text('Cancel', style: TextStyle(color: SGTheme.textSecondary)),
        ),
        ElevatedButton.icon(
          style: ElevatedButton.styleFrom(
            backgroundColor: SGTheme.accentDeep,
            foregroundColor: Colors.white,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          ),
          icon: const Icon(Icons.lock_open_rounded, size: 18),
          label: const Text('Unlock', style: TextStyle(fontWeight: FontWeight.bold)),
          onPressed: _submit,
        ),
      ],
    );
  }
}
