import 'package:flutter/material.dart';

import '../pdf_links.dart';
import '../theme/brand.dart';
import 'open_pdf.dart';
import 'pdf_password.dart';

class PdfTroubleView extends StatelessWidget {
  const PdfTroubleView({super.key, required this.pdf, required this.onFind});

  final OpenPdf pdf;
  final VoidCallback onFind;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final trouble = pdf.trouble!;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 300),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(
              switch (trouble) {
                PdfTrouble.missing => 'Canvelis can’t find “${pdfFileName(pdf.path)}”. It may have been moved or renamed.',
                PdfTrouble.locked => 'This PDF is locked with a password. Canvelis never saves it, so it asks each time.',
                PdfTrouble.damaged => "Canvelis can't open this PDF. It may be damaged.",
              },
              softWrap: true,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 14, height: 1.4, color: t.ink),
            ),
            if (trouble == PdfTrouble.locked) ...[
              const SizedBox(height: 16),
              PdfPasswordField(wrong: pdf.wrongPassword, onTyped: (password) {
                Focus.of(context).requestFocus();
                pdf.unlock(password);
              }),
            ] else ...[
              const SizedBox(height: 16),
              FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size(120, 48)),
                onPressed: onFind,
                child: const Text('Find file'),
              ),
            ],
          ]),
        ),
      ),
    );
  }
}
