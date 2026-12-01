import 'package:flutter/material.dart';

/// Text-prompt dialog that owns its controller. The controller is disposed with the dialog's
/// State, after the route's exit animation has finished. (Disposing a controller right after
/// `await showDialog` while the dialog is still animating out caused the red
/// "_dependents.isEmpty" crash.)
class TextPromptDialog extends StatefulWidget {
  final String title;
  final String? message;
  final String hint;
  final String confirmLabel;
  final Color? confirmColor;
  final Widget? extra;
  final String? Function(String value)? validator;
  final Key? fieldKey;
  final Key? confirmKey;
  final String initialValue;

  const TextPromptDialog({
    super.key,
    required this.title,
    this.message,
    this.hint = '',
    this.confirmLabel = 'OK',
    this.confirmColor,
    this.extra,
    this.validator,
    this.fieldKey,
    this.confirmKey,
    this.initialValue = '',
  });

  @override
  State<TextPromptDialog> createState() => _TextPromptDialogState();
}

class _TextPromptDialogState extends State<TextPromptDialog> {
  late final TextEditingController _c = TextEditingController(text: widget.initialValue)
    ..selection = TextSelection(baseOffset: 0, extentOffset: widget.initialValue.length);
  String? _error;

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  void _submit() {
    final v = _c.text.trim();
    final err = widget.validator?.call(v);
    if (err != null) {
      setState(() => _error = err);
      return;
    }
    Navigator.of(context).pop(v);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (widget.message != null) Text(widget.message!),
          if (widget.extra != null) widget.extra!,
          TextField(
            key: widget.fieldKey,
            controller: _c,
            autofocus: true,
            decoration: InputDecoration(hintText: widget.hint, errorText: _error),
            onSubmitted: (_) => _submit(),
          ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('CANCEL')),
        ElevatedButton(
          key: widget.confirmKey,
          style: widget.confirmColor == null ? null : ElevatedButton.styleFrom(backgroundColor: widget.confirmColor),
          onPressed: _submit,
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}
