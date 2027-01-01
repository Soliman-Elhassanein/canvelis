import 'dart:async';

import 'package:flutter/material.dart';

import '../ai/client.dart';
import '../ai/keys.dart';
import '../ai/labels.dart';
import '../ai/service.dart';
import '../settings.dart';
import '../theme/brand.dart';

class AiSettings extends StatefulWidget {
  const AiSettings({super.key, this.header, required this.settings, this.words = '', required this.client, required this.onSave});

  final Widget? header;
  final DeviceSettings settings;
  final String words;
  final AiClient client;
  final Future<void> Function(DeviceSettings) onSave;

  @override
  State<AiSettings> createState() => _AiSettingsState();
}

class _AiSettingsState extends State<AiSettings> {
  final key = TextEditingController();
  final model = TextEditingController();
  final address = TextEditingController();
  final keys = AiKeys();
  late AiService service;
  bool saved = false;
  bool _edited = false;
  bool memoryOnly = false;
  bool busy = false;
  AiFault? fault;
  Completer<void>? _checking;
  int _lookup = 0;

  String? get endpoint => service.customAddress ? address.text.trim() : null;

  @override
  void initState() {
    super.initState();
    final settings = widget.settings;
    select(settings.aiService, settings.aiModel, settings.aiAddress);
  }

  @override
  void didUpdateWidget(AiSettings oldWidget) {
    super.didUpdateWidget(oldWidget);
    final before = oldWidget.settings;
    final next = widget.settings;
    if (before.aiService != next.aiService || before.aiAddress != next.aiAddress || before.aiModel != next.aiModel) {
      select(next.aiService, next.aiModel, next.aiAddress);
    }
  }

  @override
  void dispose() {
    _cancelCheck();
    key.dispose();
    model.dispose();
    address.dispose();
    super.dispose();
  }

  void select(AiService next, String name, String url) {
    service = next;
    model.text = name;
    address.text = url.isEmpty ? next.address : url;
    lookup();
  }

  void _cancelCheck() {
    _lookup++;
    _checking?.complete();
    _checking = null;
    busy = false;
  }

  void editKey() {
    _cancelCheck();
    setState(() {
      saved = false;
      memoryOnly = false;
      _edited = true;
      fault = null;
    });
  }

  Future<void> lookup() async {
    _cancelCheck();
    final ticket = _lookup;
    setState(() {
      key.clear();
      _edited = false;
      memoryOnly = false;
      saved = false;
      fault = null;
    });
    if (endpoint == '') return;
    try {
      final found = await keys.read(service, address: endpoint);
      if (ticket != _lookup) return;
      setState(() {
        saved = found.key != null;
        memoryOnly = found.memoryOnly;
      });
    } on AiFault catch (error) {
      if (ticket != _lookup) return;
      setState(() => fault = error);
    }
  }

  Future<void> save({bool remove = false}) async {
    if (busy) return;
    setState(() {
      busy = true;
      fault = null;
    });
    final ticket = ++_lookup;
    final provider = service;
    final url = endpoint;
    final name = model.text.trim();
    final secret = key.text.trim();
    final writes = keys.pendingWrites(provider, address: url);
    var changed = false;
    void invalidate() {
      if (ticket != _lookup) return;
      changed = true;
      _checking?.complete();
      _checking = null;
    }

    void guard() {
      if (ticket != _lookup || changed) throw AiFault.storage;
    }

    Future<void> commit() async {
      guard();
      await widget.onSave(widget.settings.copyWith(aiService: provider, aiModel: name, aiAddress: url ?? ''));
    }

    try {
      if (writes.value != 0) throw AiFault.storage;
      if (remove) {
        final persisted = await keys.save(provider, null, address: url);
        guard();
        memoryOnly = !persisted;
        saved = false;
      } else {
        if (name.isEmpty || url == '') throw AiFault.address;
        writes.addListener(invalidate);
        final stored = _edited ? null : await keys.read(provider, address: url);
        guard();
        if (saved && stored?.key == null) throw AiFault.storage;
        final value = stored == null ? secret : stored.key ?? '';
        if (!provider.customAddress && value.isEmpty) throw AiFault.wrongKey;
        _checking = Completer<void>();
        await widget.client.checkKey(provider, value, address: url, cancel: _checking!.future);
        guard();
        writes.removeListener(invalidate);
        if (stored == null) {
          final persisted = await keys.save(provider, value.isEmpty ? null : value, address: url, commit: commit);
          guard();
          memoryOnly = !persisted;
        } else {
          await commit();
          guard();
          memoryOnly = stored.memoryOnly;
        }
        saved = value.isNotEmpty;
        _edited = false;
        key.clear();
      }
    } catch (error) {
      if (ticket == _lookup) fault = error is AiFault ? error : AiFault.saveFailed;
    } finally {
      writes.removeListener(invalidate);
      if (ticket == _lookup) {
        _checking = null;
        setState(() => busy = false);
      }
    }
  }

  Widget _field(TextEditingController controller, String hint, {bool secret = false, ValueChanged<String>? change}) =>
      DefaultTextEditingShortcuts(
        child: TextField(
          controller: controller,
          enabled: !busy,
          obscureText: secret,
          enableSuggestions: !secret,
          autocorrect: !secret,
          enableIMEPersonalizedLearning: !secret,
          onChanged: change,
          style: const TextStyle(fontSize: 15),
          decoration: InputDecoration(
            hintText: hint,
            isDense: true,
            filled: true,
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(9)),
            contentPadding: const EdgeInsets.all(10),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final who = service == AiService.claude ? 'Anthropic' : aiNames[service]!;
    final destination = service.customAddress ? (endpoint!.isEmpty ? 'the address above' : endpoint!) : who;
    final request = VisualRequest(widget.words, model: model.text.trim(), service: service);
    final max = request.maximumDollars;
    final cost = max != null
        ? 'First request up to \$${max.toStringAsFixed(2)}, including 64,000 tokens for thinking and writing.'
        : request.cost(0, 0) == null ? 'The price is not known.' : 'Cost depends on usage.';
    final claude = service == AiService.claude && request.model == defaultModel;
    final note = TextStyle(fontSize: 13, height: 1.4, color: t.graphite);
    final fields = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12,
      children: [
        ?widget.header,
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final entry in aiNames.entries)
              ChoiceChip(
                label: Text(entry.value),
                selected: entry.key == service,
                showCheckmark: false,
                onSelected: busy
                    ? null
                    : (_) => select(entry.key, entry.key == AiService.claude ? defaultModel : '', ''),
              ),
          ],
        ),
        if (service.customAddress) _field(address, 'Service address', change: (_) => lookup()),
        _field(
          model,
          'Model name',
          change: (_) => setState(() {
            if (busy) _cancelCheck();
          }),
        ),
        Text('Visuals · ${claude ? 'Claude Opus 5.6 · ' : ''}$cost A failed answer may cost a second request. '
            'If you stop, $who may still charge for work so far.', style: note),
        Text('What is sent', style: TextStyle(color: t.ink, fontWeight: FontWeight.w600)),
        Text('Chat sends your question, the selected skill and up to eight recent exchanges with this model to $destination. '
            'Changing the service or model starts a fresh context. Each answer is limited to 4,096 tokens.', style: note),
        Text('Your words and Canvelis’s rules for a visual go to $destination. '
            'When you change a visual, its code goes too. '
            'If the answer fails, the answer and error go back once for a fix. '
            'Your drawing, other boxes, canvas name and files stay here.'
            '${service == AiService.claude ? ' Anthropic keeps requests for 30 days.' : ''}', style: note),
        if (saved)
          Row(
            children: [
              const Expanded(child: Text('Key saved')),
              TextButton(onPressed: busy ? null : editKey, child: const Text('Change')),
              TextButton(onPressed: busy ? null : () => save(remove: true), child: const Text('Remove')),
            ],
          )
        else
          _field(
            key,
            service.customAddress ? 'Key, if it needs one' : 'Paste your $who key',
            secret: true,
            change: (_) => editKey(),
          ),
        Text(
          '${service == AiService.claude ? 'Get a key at platform.claude.com/settings/keys. Anthropic bills you, not Canvelis. ' : ''}The key goes only to this service and is never saved in a canvas.',
          style: note,
        ),
        if (memoryOnly)
          Text(
            saved ? 'This key is kept only until Canvelis closes.' : 'The saved key may return when Canvelis restarts.',
            style: note,
          ),
        if (fault case final error?) Text(aiFaultMessage(error, who), style: TextStyle(color: t.danger)),
        if (busy) const LinearProgressIndicator(),
      ],
    );
    return Column(
      children: [
        Expanded(child: SingleChildScrollView(padding: const EdgeInsets.all(20), child: fields)),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
          child: Align(
            alignment: Alignment.centerRight,
            child: FilledButton(onPressed: busy ? null : save, child: const Text('Check and save')),
          ),
        ),
      ],
    );
  }
}
