import 'dart:async';

import 'package:flutter/material.dart';

import '../ai/client.dart';
import '../ai/keys.dart';
import '../ai/labels.dart';
import '../ai/service.dart';
import '../settings.dart';
import '../theme/brand.dart';

class AiSettings extends StatefulWidget {
  const AiSettings({super.key, required this.settings, this.words = '', required this.client, required this.onSave});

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
  void dispose() {
    _lookup++;
    _checking?.complete();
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

  Future<void> lookup() async {
    final ticket = ++_lookup;
    setState(() {
      key.clear();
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
    _lookup++;
    final url = endpoint;
    final name = model.text.trim();
    final secret = key.text.trim();
    try {
      if (remove) {
        await keys.save(service, null, address: url);
        memoryOnly = false;
        saved = false;
      } else {
        final value = saved ? (await keys.read(service, address: url)).key ?? '' : secret;
        if (!mounted) return;
        if (name.isEmpty || url == '') throw AiFault.address;
        if (!service.customAddress && value.isEmpty) throw AiFault.wrongKey;
        _checking = Completer<void>();
        await widget.client.checkKey(service, value, address: url, cancel: _checking!.future);
        if (!mounted) return;
        if (!saved && value.isNotEmpty) memoryOnly = !await keys.save(service, value, address: url);
        if (!mounted) return;
        await widget.onSave(widget.settings.copyWith(aiService: service, aiModel: name, aiAddress: url ?? ''));
        if (!mounted) return;
        saved = value.isNotEmpty;
        key.clear();
      }
    } on AiFault catch (error) {
      if (mounted) fault = error;
    } finally {
      if (mounted) {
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
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12,
      children: [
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
        _field(model, 'Model name', change: (_) => setState(() {})),
        Text('${claude ? 'Claude Opus 5.6 · ' : ''}$cost A failed answer may cost a second request. '
            'If you stop, $who may still charge for work so far.', style: note),
        Text('What is sent', style: TextStyle(color: t.ink, fontWeight: FontWeight.w600)),
        Text('Your words and Canvelis’s rules for a visual go to $destination. '
            'When you change a visual, its code goes too. '
            'If the answer fails, the answer and error go back once for a fix. '
            'Your drawing, other boxes, canvas name and files stay here.'
            '${service == AiService.claude ? ' Anthropic keeps requests for 30 days.' : ''}', style: note),
        if (saved)
          Row(
            children: [
              const Expanded(child: Text('Key saved')),
              TextButton(
                onPressed: busy ? null : () => setState(() => saved = false),
                child: const Text('Change'),
              ),
              TextButton(onPressed: busy ? null : () => save(remove: true), child: const Text('Remove')),
            ],
          )
        else
          _field(key, service.customAddress ? 'Key, if it needs one' : 'Paste your $who key', secret: true),
        Text(
          '${service == AiService.claude ? 'Get a key at platform.claude.com/settings/keys. Anthropic bills you, not Canvelis. ' : ''}The key goes only to this service and is never saved in a canvas.',
          style: note,
        ),
        if (memoryOnly) Text('This key is kept only until Canvelis closes.', style: note),
        if (fault case final error?) Text(aiFaultMessage(error, who), style: TextStyle(color: t.danger)),
        if (busy) const LinearProgressIndicator(),
        Align(
          alignment: Alignment.centerRight,
          child: FilledButton(onPressed: busy ? null : save, child: const Text('Check and save')),
        ),
      ],
    );
  }
}
