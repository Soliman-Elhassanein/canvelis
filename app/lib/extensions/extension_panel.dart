import 'dart:convert';

import 'package:flutter/material.dart';

import '../theme/brand.dart';
import 'extension_host.dart';

/// Floating overlay that renders all panels advertised by [ExtensionHost].
class ExtensionPanelOverlay extends StatelessWidget {
  const ExtensionPanelOverlay({
    super.key,
    this.host,
    this.maxWidth = 300,
    this.maxHeight = 420,
  });

  final ExtensionHost? host;
  final double maxWidth;
  final double maxHeight;

  @override
  Widget build(BuildContext context) {
    final extensionHost = host ?? ExtensionHost.instance;
    return ListenableBuilder(
      listenable: extensionHost,
      builder: (context, _) {
        final panels = extensionHost.panels;
        if (panels.isEmpty) return const SizedBox.shrink();
        return ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxWidth, maxHeight: maxHeight),
          child: SingleChildScrollView(
            // Keep taps on panel padding/gaps from falling through to the
            // opaque canvas pointer surface underneath.
            child: Listener(
              behavior: HitTestBehavior.opaque,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 8,
                children: [
                  for (final panel in panels)
                    _ExtensionPanelCard(
                      key: ValueKey('extension-panel-${panel.id}'),
                      panel: panel,
                      host: extensionHost,
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ExtensionPanelCard extends StatelessWidget {
  const _ExtensionPanelCard({
    super.key,
    required this.panel,
    required this.host,
  });

  final PanelDescriptor panel;
  final ExtensionHost host;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final children = _panelChildren(panel.body);
    return Material(
      color: t.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 6,
      shadowColor: t.shadow.withValues(alpha: .25),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: t.line),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 12, 8),
            child: Row(
              spacing: 8,
              children: [
                Expanded(
                  child: Text(
                    panel.title.isEmpty ? panel.id : panel.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: t.ink,
                    ),
                  ),
                ),
                if (panel.package.isNotEmpty)
                  Text(
                    panel.package,
                    style: TextStyle(fontSize: 11, color: t.graphite),
                  ),
              ],
            ),
          ),
          Divider(height: 1, color: t.divider),
          Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8,
              children: [for (final node in children) _buildNode(t, node)],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNode(BrandTokens t, Map<String, dynamic> node) {
    final type = node['type'];
    if (type == 'panel') {
      final children = _panelChildren(node);
      if (children.isEmpty) return const SizedBox.shrink();
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [for (final child in children) _buildNode(t, child)],
      );
    }
    switch (type) {
      case 'text':
        {
          final text = node['text'];
          return Text(
            text is String ? text : '',
            style: TextStyle(fontSize: 13, color: t.ink),
          );
        }
      case 'button':
        {
          final id = node['id'];
          if (id is! String || id.isEmpty) return const SizedBox.shrink();
          final title = node['title'];
          return Align(
            alignment: AlignmentDirectional.centerStart,
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: t.actionFill,
                foregroundColor: t.onAction,
                elevation: 0,
                minimumSize: const Size(0, 34),
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
                textStyle: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              onPressed: () => _send(id, 'button', null),
              child: Text(title is String && title.isNotEmpty ? title : id),
            ),
          );
        }
      case 'list':
        {
          final items = node['items'];
          if (items is! List) return const SizedBox.shrink();
          final rows = <Widget>[];
          for (final raw in items) {
            final item = _asMap(raw);
            if (item == null) continue;
            final itemId = item['id'];
            if (itemId is! String || itemId.isEmpty) continue;
            final title = item['title'];
            final detail = item['detail'];
            final badge = item['badge'];
            rows.add(
              InkWell(
                key: ValueKey('extension-item-${panel.id}-$itemId'),
                borderRadius: BorderRadius.circular(8),
                onTap: () => _send(itemId, 'item', null),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 6,
                  ),
                  child: Row(
                    spacing: 8,
                    children: [
                      Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              title is String && title.isNotEmpty
                                  ? title
                                  : itemId,
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w500,
                                color: t.ink,
                              ),
                            ),
                            if (detail is String && detail.isNotEmpty)
                              Text(
                                detail,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: t.graphite,
                                ),
                              ),
                          ],
                        ),
                      ),
                      if (badge is String && badge.isNotEmpty)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: t.hover,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            badge,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: t.ink2,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            );
          }
          if (rows.isEmpty) return const SizedBox.shrink();
          return Container(
            decoration: BoxDecoration(
              border: Border.all(color: t.line),
              borderRadius: BorderRadius.circular(10),
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (index, row) in rows.indexed) ...[
                  if (index > 0) Divider(height: 1, color: t.divider),
                  row,
                ],
              ],
            ),
          );
        }
      case 'input':
        {
          final id = node['id'];
          if (id is! String || id.isEmpty) return const SizedBox.shrink();
          final value = node['value'];
          final placeholder = node['placeholder'];
          return _ExtensionInput(
            key: ValueKey('extension-input-${panel.id}-$id'),
            panelId: panel.id,
            widgetId: id,
            initialValue: value is String ? value : value?.toString() ?? '',
            placeholder: placeholder is String ? placeholder : null,
            host: host,
          );
        }
      default:
        return const SizedBox.shrink();
    }
  }

  void _send(String id, String type, String? value) {
    host.sendPanelEvent(
      panel.id,
      jsonEncode({'panel': panel.id, 'id': id, 'type': type, 'value': value}),
    );
  }
}

class _ExtensionInput extends StatefulWidget {
  const _ExtensionInput({
    super.key,
    required this.panelId,
    required this.widgetId,
    required this.initialValue,
    required this.placeholder,
    required this.host,
  });

  final String panelId;
  final String widgetId;
  final String initialValue;
  final String? placeholder;
  final ExtensionHost host;

  @override
  State<_ExtensionInput> createState() => _ExtensionInputState();
}

class _ExtensionInputState extends State<_ExtensionInput> {
  late final TextEditingController _controller;
  late final FocusNode _focusNode;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialValue);
    _focusNode = FocusNode();
  }

  @override
  void didUpdateWidget(covariant _ExtensionInput oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialValue != oldWidget.initialValue &&
        widget.initialValue != _controller.text) {
      _controller.value = TextEditingValue(
        text: widget.initialValue,
        selection: TextSelection.collapsed(offset: widget.initialValue.length),
      );
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _submit(String text) {
    widget.host.sendPanelEvent(
      widget.panelId,
      jsonEncode({
        'panel': widget.panelId,
        'id': widget.widgetId,
        'type': 'input',
        'value': text,
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return TextField(
      controller: _controller,
      focusNode: _focusNode,
      style: TextStyle(fontSize: 13, color: t.ink),
      cursorColor: t.accent,
      textInputAction: TextInputAction.done,
      onSubmitted: _submit,
      decoration: InputDecoration(
        isDense: true,
        hintText: widget.placeholder,
        hintStyle: TextStyle(color: t.graphite),
        filled: true,
        fillColor: t.desk,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 10,
          vertical: 10,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: t.line),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: t.line),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: t.accent, width: 1.5),
        ),
      ),
    );
  }
}

List<Map<String, dynamic>> _panelChildren(Map<String, dynamic> body) {
  if (body['type'] != 'panel') return [body];
  final children = body['children'];
  if (children is! List) return const [];
  return [
    for (final child in children) ?_asMap(child),
  ];
}

Map<String, dynamic>? _asMap(Object? value) {
  if (value is! Map) return null;
  try {
    return Map<String, dynamic>.from(value);
  } catch (_) {
    return null;
  }
}
