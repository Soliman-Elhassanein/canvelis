import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../feedback/feedback_client.dart';
import '../theme/brand.dart';
import 'image_import.dart';

class MessageUs extends StatefulWidget {
  const MessageUs({super.key, this.client, this.pickImagePath});

  final FeedbackClient? client;
  final Future<String?> Function()? pickImagePath;

  @override
  State<MessageUs> createState() => _MessageUsState();
}

class _Submission {
  _Submission(this.scope, this.draft, this.includeLog);

  final (String?, Uri?) scope;
  FeedbackDraft draft;
  final bool includeLog;
  Future<FeedbackResult>? pending;
  String? error;

  Future<FeedbackResult> submit(FeedbackClient client) async {
    if (includeLog && draft.log == null) {
      final log = await client.previewLog();
      draft = FeedbackDraft(
        type: draft.type,
        message: draft.message,
        email: draft.email,
        images: draft.images,
        log: log,
        retryOf: draft,
      );
    }
    return client.submit(draft);
  }
}

class _MessageUsState extends State<MessageUs> {
  static _Submission? _current;
  bool _edited = false;
  final _message = TextEditingController();
  final _email = TextEditingController();
  final _images = <FeedbackImage>[];
  FeedbackClient? _client;
  FeedbackDraft? _retry;
  FeedbackType _type = FeedbackType.bug;
  String? _preview;
  bool _includeLog = false;
  bool _loading = true;
  bool _busy = false;
  bool _sent = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _restore();
  }

  @override
  void dispose() {
    if (_edited && _retry != null) _current = _snapshot();
    _message.dispose();
    _email.dispose();
    super.dispose();
  }

  Future<void> _restore() async {
    try {
      final client = widget.client ?? FeedbackClient();
      _client = client;
      final current = _current?.scope == client.draftScope ? _current : null;
      final draft = current?.draft ?? await client.loadDraft();
      if (!mounted || draft == null) return;
      _retry = draft;
      _type = draft.type;
      _message.text = draft.message;
      _email.text = draft.email ?? '';
      _images.addAll(draft.images);
      _preview = draft.log;
      _includeLog = current?.includeLog ?? (draft.log != null);
      _error = current?.error;
      if (current != null && current.pending != null) {
        _busy = true;
        _follow(current);
      }
    } catch (_) {
      _error = _client == null ? 'Messaging is unavailable in this build.' : 'Couldn’t load the saved message.';
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _edit() {
    _edited = true;
    if (_sent || _error != null) {
      setState(() {
        _sent = false;
        _error = null;
      });
    }
  }

  Future<void> _addImage() async {
    if (_busy) return;
    _edit();
    if (_images.length >= 4) {
      setState(() => _error = 'Attach up to four images.');
      return;
    }
    setState(() => _busy = true);
    try {
      final picked = await pickImageBytes(pickImagePath: widget.pickImagePath);
      if (!mounted) return;
      final bytes = picked.bytes;
      if (bytes == null) {
        _error = picked.error;
        return;
      }
      final image = await FeedbackImage.fromBytes(bytes);
      if (mounted) _images.add(image);
    } on FormatException catch (error) {
      _error = error.message;
    } catch (_) {
      _error = 'Couldn’t open this image.';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _showPreview() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final log = _preview ??= await _client!.previewLog();
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Failure log'),
          content: SingleChildScrollView(child: Text(log.isEmpty ? 'No failures recorded.' : log)),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close')),
          ],
        ),
      );
    } catch (_) {
      _error = 'Couldn’t read the failure log.';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  _Submission _snapshot() => _Submission(
    _client!.draftScope,
    FeedbackDraft(
      type: _type,
      message: _message.text,
      email: _email.text.trim().isEmpty ? null : _email.text.trim(),
      images: _images,
      log: _includeLog ? _preview : null,
      retryOf: _retry,
    ),
    _includeLog,
  );

  Future<void> _send() async {
    if (_busy) return;
    final message = _message.text;
    final email = _email.text.trim();
    if (message.trim().isEmpty || message.runes.length > 10000) {
      setState(() => _error = 'Write a message of up to 10,000 characters.');
      return;
    }
    if (email.isNotEmpty && !RegExp(r'^[^\s@]+@[^\s@.]+(?:\.[^\s@.]+)+$').hasMatch(email)) {
      setState(() => _error = 'Enter a valid reply email or leave it blank.');
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _sent = false;
      _error = null;
    });
    _edited = false;
    final submission = _snapshot();
    _current = submission;
    submission.pending = submission.submit(_client!);
    await _follow(submission);
  }

  Future<void> _follow(_Submission submission) async {
    FeedbackResult? result;
    try {
      result = await submission.pending!;
      submission.error = switch (result) {
        FeedbackResult.delivered => null,
        FeedbackResult.unsaved => 'Couldn’t save this message on this device. It’s only available until you quit.',
        FeedbackResult.saved => submission.scope.$2 == null
            ? 'Message not sent. No local receiver is configured in this build.'
            : 'Message not sent. Check the local receiver and try again.',
        FeedbackResult.sending => 'This message is already being sent.',
      };
    } on FormatException catch (error) {
      submission.error = error.message;
    } catch (_) {
      submission.error = 'Couldn’t confirm delivery. Please try again.';
    }
    submission.pending = null;
    if ((result == FeedbackResult.delivered || result == FeedbackResult.saved) && _current == submission) {
      _current = null;
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = submission.error;
      _sent = result == FeedbackResult.delivered;
      if (_sent) {
        _retry = null;
        _preview = null;
        _includeLog = false;
        _message.clear();
        _email.clear();
        _images.clear();
      } else {
        _retry = submission.draft;
        _preview = submission.draft.log ?? _preview;
      }
    });
  }

  ImageProvider _thumbnail(FeedbackImage image) {
    final scale = math.min(1.0, 240 / math.max(image.width, image.height));
    return ResizeImage(
      MemoryImage(image.png),
      width: math.max(1, (image.width * scale).round()),
      height: math.max(1, (image.height * scale).round()),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const LinearProgressIndicator();
    if (_client == null) return Text(_error!);
    final t = BrandTokens.of(context);
    final heading = TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: t.ink);
    final phone = MediaQuery.sizeOf(context).width < 600;
    final sending = _busy && _current?.pending != null;
    final send = FilledButton.icon(
      style: FilledButton.styleFrom(minimumSize: const Size(140, 48)),
      onPressed: _busy ? null : _send,
      icon: const Icon(Icons.send_outlined),
      label: Text(sending ? 'Sending…' : _retry == null ? 'Send' : 'Retry'),
    );
    final note = Text('Nothing is sent until you tap Send.', style: TextStyle(color: t.graphite, fontSize: 14));
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SegmentedButton<FeedbackType>(
        expandedInsets: EdgeInsets.zero,
        showSelectedIcon: false,
        style: SegmentedButton.styleFrom(
          foregroundColor: t.ink,
          selectedBackgroundColor: t.ink,
          selectedForegroundColor: t.onInk,
          side: BorderSide(color: t.ink),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          padding: const EdgeInsets.symmetric(horizontal: 6),
          minimumSize: const Size(0, 48),
        ),
        segments: const [
          ButtonSegment(value: FeedbackType.bug, label: Text('Bug report')),
          ButtonSegment(value: FeedbackType.feature, label: Text('Feature request')),
        ],
        selected: {_type},
        onSelectionChanged: _busy ? null : (types) {
          _edit();
          setState(() => _type = types.single);
        },
      ),
      const SizedBox(height: 16),
      ExcludeSemantics(child: Text('Message', style: heading)),
      const SizedBox(height: 6),
      Semantics(
        label: 'Message',
        child: TextField(
          controller: _message,
          enabled: !_busy,
          minLines: 3,
          maxLines: 6,
          onChanged: (_) => _edit(),
        ),
      ),
      const SizedBox(height: 16),
      ExcludeSemantics(child: Text('Reply email (optional)', style: heading)),
      const SizedBox(height: 6),
      Semantics(
        label: 'Reply email (optional)',
        child: TextField(
          controller: _email,
          enabled: !_busy,
          autocorrect: false,
          keyboardType: TextInputType.emailAddress,
          decoration: const InputDecoration(hintText: 'you@example.com'),
          onChanged: (_) => _edit(),
        ),
      ),
      const SizedBox(height: 16),
      Text('Images (${_images.length} of 4)', style: heading),
      const SizedBox(height: 8),
      Wrap(spacing: 10, runSpacing: 8, children: [
        for (final (index, image) in _images.indexed)
          SizedBox.square(dimension: 80, child: Stack(fit: StackFit.expand, children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: Image(
                image: _thumbnail(image),
                fit: BoxFit.contain,
                semanticLabel: 'Image ${index + 1}',
              ),
            ),
            Align(alignment: Alignment.topRight, child: IconButton(
              tooltip: 'Remove image ${index + 1}',
              onPressed: _busy ? null : () {
                _edit();
                setState(() => _images.removeAt(index));
              },
              icon: CircleAvatar(radius: 12, backgroundColor: t.ink, child: Icon(Icons.close, size: 16, color: t.onInk)),
            )),
          ])),
        SizedBox.square(dimension: 80, child: CustomPaint(
          painter: _DashedBorder(t.edge),
          child: IconButton(
            tooltip: 'Add image',
            onPressed: _busy ? null : _addImage,
            icon: Icon(Icons.add, color: t.ink, size: 30),
          ),
        )),
      ]),
      const SizedBox(height: 8),
      Row(children: [
        Checkbox(
          semanticLabel: 'Include failure log',
          value: _includeLog,
          onChanged: _busy ? null : (value) {
            _edit();
            setState(() => _includeLog = value!);
          },
        ),
        const Expanded(child: ExcludeSemantics(child: Text('Include failure log'))),
        TextButton(
          onPressed: _busy ? null : _showPreview,
          child: const Text('Preview', style: TextStyle(decoration: TextDecoration.underline)),
        ),
      ]),
      if (_busy) const LinearProgressIndicator(),
      if (!sending && (_error != null || _sent || _retry != null))
        Semantics(liveRegion: true, child: Text(
          _error ?? (_sent ? 'Message sent to the local receiver.' : 'Unsent message. Review it before retrying.'),
          style: TextStyle(color: _error == null ? t.ink : t.danger),
        )),
      const SizedBox(height: 12),
      if (phone) ...[note, const SizedBox(height: 16), send]
      else Row(children: [Expanded(child: note), const SizedBox(width: 12), send]),
    ]);
  }
}

class _DashedBorder extends CustomPainter {
  const _DashedBorder(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    final path = Path()..addRRect(RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(10)));
    final edge = path.computeMetrics().first;
    for (double start = 0; start < edge.length; start += 10) {
      canvas.drawPath(edge.extractPath(start, start + 6), paint);
    }
  }

  @override
  bool shouldRepaint(_DashedBorder oldDelegate) => color != oldDelegate.color;
}
