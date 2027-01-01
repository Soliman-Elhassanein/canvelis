import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../ai/chat_skills.dart';

class _SkillRow extends PopupMenuEntry<VoidCallback> {
  const _SkillRow(this.name, this.selected, this.select, this.edit);

  final String name;
  final bool selected;
  final VoidCallback select;
  final VoidCallback edit;

  @override
  double get height => kMinInteractiveDimension;

  @override
  bool represents(VoidCallback? value) => value == select || value == edit;

  @override
  State<_SkillRow> createState() => _SkillRowState();
}

class _SkillRowState extends State<_SkillRow> {
  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(
        child: PopupMenuItem<VoidCallback>(
          value: widget.select,
          child: Row(
            children: [
              if (widget.selected)
                const Padding(padding: EdgeInsets.only(right: 6), child: Icon(Icons.check, size: 18)),
              Expanded(child: Text(widget.name, maxLines: 2, overflow: TextOverflow.ellipsis)),
            ],
          ),
        ),
      ),
      IconButton(
        tooltip: 'Edit ${widget.name}',
        icon: const Icon(Icons.edit_outlined, size: 18),
        onPressed: () => Navigator.pop(context, widget.edit),
      ),
    ],
  );
}

class _Conflict extends StatelessWidget {
  const _Conflict({this.removed = false});
  final bool removed;

  @override
  Widget build(BuildContext context) => AlertDialog(
    content: Text(removed ? 'This skill no longer exists.' : 'Skills changed. Reopen Skills and try again.'),
    actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close'))],
  );
}

class SkillsMenu extends StatefulWidget {
  const SkillsMenu({super.key, required this.skills});

  final ChatSkills skills;

  @override
  State<SkillsMenu> createState() => _SkillsMenuState();
}

class _SkillsMenuState extends State<SkillsMenu> {
  List<PopupMenuEntry<VoidCallback>> _choices(BuildContext _) {
    final skills = widget.skills;
    final items = skills.items;
    final selected = skills.selected;
    bool owns() => mounted && identical(widget.skills, skills);
    VoidCallback choose(String? name, {bool edit = false}) => () async {
      if (!mounted) return;
      if (!owns() || !identical(items, skills.items) || selected != skills.selected) {
        await showDialog<void>(context: context, builder: (_) => const _Conflict());
      } else if (edit) {
        await showDialog<void>(context: context, builder: (_) => _SkillEditor(skills, name, items, owns));
      } else if (name == null) {
        skills.clear();
      } else {
        skills.select(name);
      }
      if (mounted) setState(() {});
    };

    return [
      PopupMenuItem(value: choose(null, edit: true), child: const Text('New skill')),
      if (selected != null) PopupMenuItem(value: choose(null), child: const Text('Clear skill')),
      for (final name in items.keys) _SkillRow(name, selected == name, choose(name), choose(name, edit: true)),
    ];
  }

  bool _expanded = false;

  Future<void> _open() async {
    final overlay = Navigator.of(context).overlay!.context;
    final field = overlay.findRenderObject()! as RenderBox;
    final button = context.findRenderObject()! as RenderBox;
    final rect = MatrixUtils.transformRect(button.getTransformTo(field), Offset.zero & button.size);
    final media = MediaQuery.of(overlay);
    final safe = EdgeInsets.fromLTRB(0, media.padding.top, 0, math.max(media.padding.bottom, media.viewInsets.bottom));
    final room = const EdgeInsets.symmetric(vertical: 8).deflateRect(safe.deflateRect(Offset.zero & field.size));
    final below = math.max(0.0, room.bottom - rect.bottom);
    final above = math.max(0.0, rect.top - room.top);
    final items = _choices(context);
    final wanted = items.fold(kMaterialListPadding.vertical, (sum, item) => sum + item.height);
    final raised = wanted > below && above > below;
    final height = math.min(wanted, above);
    setState(() => _expanded = true);
    final choice = await showMenu<VoidCallback>(
      context: context,
      popUpAnimationStyle: AnimationStyle.noAnimation,
      position: RelativeRect.fromRect(
        Rect.fromLTWH(rect.left, raised ? rect.top - height : rect.bottom, rect.width, 0),
        Offset.zero & field.size,
      ),
      constraints: BoxConstraints(
        minWidth: 112,
        maxWidth: 280,
        minHeight: raised ? height : 0,
        maxHeight: raised ? height : below,
      ),
      items: items,
    );
    if (!mounted) return;
    setState(() => _expanded = false);
    choice?.call();
  }

  @override
  Widget build(BuildContext context) {
    final selected = widget.skills.selected;
    return Semantics(
      button: true,
      expanded: _expanded,
      child: Tooltip(message: 'Skills', child: InkWell(onTap: _open, child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                selected ?? 'Skills',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelLarge?.copyWith(
                  color: selected == null ? null : Theme.of(context).colorScheme.primary,
                ),
              ),
            ),
            const SizedBox(height: 48, child: Icon(Icons.arrow_drop_down, size: 18)),
          ],
        ),
      ))),
    );
  }
}

class _SkillEditor extends StatefulWidget {
  const _SkillEditor(this.skills, this.original, this.initial, this.owns);

  final Map<String, String> initial;
  final bool Function() owns;

  final ChatSkills skills;
  final String? original;

  @override
  State<_SkillEditor> createState() => _SkillEditorState();
}

class _SkillEditorState extends State<_SkillEditor> {
  late final _name = TextEditingController(text: widget.original);
  late final _instructions = TextEditingController(text: widget.initial[widget.original]);
  late var _expected = widget.initial;
  bool _conflict = false;

  bool get _stale => !widget.owns() || !identical(widget.skills.items, _expected);
  bool _deleting = false;
  bool _busy = false;
  bool _unconfirmed = false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _instructions.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy || _conflict) return;
    if (_stale) return setState(() => _conflict = true);
    final skills = widget.skills;
    final name = _name.text.trim();
    final instructions = _instructions.text.trim();
    if (!_unconfirmed && !_deleting && (name.isEmpty || instructions.isEmpty)) {
      setState(() => _error = 'Enter a name and instructions.');
      return;
    }
    setState(() => _busy = true);
    final write = _unconfirmed
        ? skills.retry()
        : _deleting
        ? skills.delete(widget.original!)
        : skills.save(name, instructions, replacing: widget.original);
    _expected = skills.items;
    final result = await write;
    if (!mounted) return;
    if (_stale || result == SkillWrite.conflict) return setState(() => _conflict = true);
    if (result == SkillWrite.saved) {
      Navigator.pop(context);
      return;
    }
    setState(() {
      _busy = false;
      _unconfirmed = result == SkillWrite.unconfirmed;
      _deleting = false;
      _error = 'Choose a different name.';
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_conflict) {
      return _Conflict(
        removed:
            widget.owns() &&
            !_unconfirmed &&
            widget.original != null &&
            !widget.skills.items.containsKey(widget.original),
      );
    }
    final editing = widget.original != null;
    final title = editing ? 'Edit skill' : 'New skill';
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        scrollable: true,
        insetPadding: const EdgeInsets.all(20),
        constraints: const BoxConstraints.tightFor(width: 420),
        title: Text(
          _unconfirmed
              ? 'Couldn’t save to this device'
              : _deleting
              ? 'Delete skill?'
              : title,
        ),
        content: _unconfirmed
            ? const Text('Changes may be lost when you close the canvas.')
            : _deleting
            ? Text('Delete “${widget.original}”?')
            : Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: _name,
                    enabled: !_busy,
                    autofocus: true,
                    textInputAction: TextInputAction.next,
                    decoration: const InputDecoration(labelText: 'Name'),
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: _instructions,
                    enabled: !_busy,
                    minLines: 3,
                    maxLines: 6,
                    decoration: const InputDecoration(labelText: 'Instructions', alignLabelWithHint: true),
                  ),
                  if (_error != null) Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                ],
              ),
        actions: [
          if (editing && !_deleting && !_unconfirmed)
            TextButton(onPressed: _busy ? null : () => setState(() => _deleting = true), child: const Text('Delete')),
          TextButton(
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: Text(_unconfirmed ? 'Close' : 'Cancel'),
          ),
          FilledButton(
            onPressed: _busy ? null : _submit,
            child: Text(
              _unconfirmed
                  ? 'Retry'
                  : _deleting
                  ? 'Delete'
                  : 'Save',
            ),
          ),
        ],
      ),
    );
  }
}
