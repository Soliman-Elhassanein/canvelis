import 'package:flutter/material.dart';

import '../canvas/adapters/pdf_reader_web.dart' if (dart.library.ffi) '../canvas/adapters/pdf_reader.dart';
import '../canvas/app/pdf_pages.dart';
import '../theme/brand.dart';

typedef UnlockedPdf = ({PdfBook book, String? password});

Future<UnlockedPdf?> readPdfAskingPassword(BuildContext Function() context, bool Function() alive, String path) async {
  String? password;
  while (true) {
    try {
      final book = await readPdfBook(path, password: password);
      if (book.pageCount < 1) throw const FormatException('no pages');
      return (book: book, password: password);
    } on PdfNeedsPassword {
      if (!alive()) return null;
      final wrong = password != null;
      password = await showDialog<String>(context: context(), builder: (_) => _PasswordDialog(wrong: wrong));
      if (password == null) return null;
    }
  }
}

class _PasswordDialog extends StatelessWidget {
  const _PasswordDialog({required this.wrong});

  final bool wrong;

  @override
  Widget build(BuildContext context) => AlertDialog(
    backgroundColor: BrandTokens.of(context).surface,
    surfaceTintColor: Colors.transparent,
    title: const Text('This PDF is locked'),
    content: SizedBox(
      width: 320,
      child: PdfPasswordField(wrong: wrong, focused: true, onTyped: (password) => Navigator.of(context).pop(password)),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        style: TextButton.styleFrom(minimumSize: const Size(80, 48)),
        child: const Text('Cancel'),
      ),
    ],
  );
}

class PdfPasswordField extends StatefulWidget {
  const PdfPasswordField({super.key, required this.wrong, required this.onTyped, this.focused = false});

  final bool wrong;
  final bool focused;
  final ValueChanged<String> onTyped;

  @override
  State<PdfPasswordField> createState() => _PdfPasswordFieldState();
}

class _PdfPasswordFieldState extends State<PdfPasswordField> {
  final _text = TextEditingController();

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _open() {
    if (_text.text.isNotEmpty) widget.onTyped(_text.text);
  }

  @override
  Widget build(BuildContext context) => DefaultTextEditingShortcuts(
    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Expanded(
        child: TextField(
          key: const ValueKey('pdf-password'),
          controller: _text,
          autofocus: widget.focused,
          obscureText: true,
          enableSuggestions: false,
          autocorrect: false,
          keyboardType: TextInputType.visiblePassword,
          onSubmitted: (_) => _open(),
          decoration: InputDecoration(
            labelText: 'Password',
            errorText: widget.wrong ? "That password didn't work." : null,
            errorMaxLines: 2,
          ),
        ),
      ),
      const SizedBox(width: 8),
      FilledButton(
        style: FilledButton.styleFrom(minimumSize: const Size(72, 48)),
        onPressed: _open,
        child: const Text('Open'),
      ),
    ]),
  );
}
