import 'package:canvelis/kit/chip.dart';
import 'package:canvelis/kit/rows.dart';
import 'package:canvelis/kit/scroll.dart';
import 'package:canvelis/kit/surfaces.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

typedef Draw = Widget Function(BrandTokens t);

void nothing() {}
void ignore(Object? value) {}

final scroll = ScrollController();

Widget list(ScrollController controller) => ListView(controller: controller, children: [
  for (var i = 0; i < 40; i++) SizedBox(height: 40, child: Text('$i')),
]);

Draw box(Color Function(BrandTokens t) color, double elevation, ShapeBorder Function(BrandTokens t) shape, {double? shadow, Clip clip = Clip.none}) =>
    (t) => Material(
      color: color(t), elevation: elevation, shape: shape(t), clipBehavior: clip,
      shadowColor: shadow == null ? null : t.shadow.withValues(alpha: shadow), child: const SizedBox(width: 200, height: 90, child: Text('Body')),
    );

ShapeBorder round(double radius, Color line) => RoundedRectangleBorder(borderRadius: BorderRadius.circular(radius), side: BorderSide(color: line));

Widget look(KitLook look) => KitSurface(look, child: const SizedBox(width: 200, height: 90, child: Text('Body')));

final cases = <String, (Draw, Draw)>{
  'compact toolbar': (box((t) => t.surface, 3, (t) => round(22, t.line)), (_) => look(KitLook.compactBar)),
  'compact panel': (box((t) => t.surface, 6, (t) => round(18, t.line)), (_) => look(KitLook.compactPanel)),
  'view lock pill': (box((t) => t.desk, 2, (t) => StadiumBorder(side: BorderSide(color: t.edge))), (_) => look(KitLook.status)),
  'one-time hint': (box((t) => t.ink, 3, (t) => const StadiumBorder()), (_) => look(KitLook.hint)),
  'toast': (box((t) => t.ink, 4, (t) => round(14, t.line.withValues(alpha: 0.2)), shadow: 0.3), (_) => look(KitLook.toast)),
  'command bar': (box((t) => t.surface, 12, (t) => round(16, t.line), shadow: 0.4, clip: Clip.antiAlias), (_) => look(KitLook.command)),
  'copy prompt': (box((t) => t.surface, 3, (t) => StadiumBorder(side: BorderSide(color: t.line))), (_) => look(KitLook.prompt)),
  'bookmark card': (
    (t) => Card(
      elevation: 0, margin: const EdgeInsets.only(top: 6), color: t.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10), side: BorderSide(color: t.line)), child: const Text('Body'),
    ),
    (_) => const KitCard(margin: EdgeInsets.only(top: 6), child: Text('Body')),
  ),
  for (final press in [nothing, null]) ...{
    'leading row ${press != null}': (
      (_) => ListTile(leading: const Icon(Icons.folder_open_outlined), title: const Text('Open .md'), onTap: press),
      (_) => KitRow('Open .md', press, icon: Icons.folder_open_outlined),
    ),
    'trailing row ${press != null}': (
      (_) => ListTile(title: const Text('Licences'), trailing: const Icon(Icons.chevron_right), onTap: press),
      (_) => KitRow('Licences', press, end: Icons.chevron_right),
    ),
    'command row ${press != null}': (
      (_) => ListTile(
        minTileHeight: 44, leading: const Icon(Icons.undo), onTap: press,
        title: const Text('A command with a name far too long for the narrow panel it sits in', maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      (_) => KitRow.command('A command with a name far too long for the narrow panel it sits in', press, icon: Icons.undo),
    ),
  },
  for (final on in [true, false]) ...{
    'settings tab $on': (
      (t) => Semantics(selected: on, child: ListTile(
        minTileHeight: 48, contentPadding: const EdgeInsets.symmetric(horizontal: 12),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        selected: on, selectedTileColor: t.selected, selectedColor: t.markerText, iconColor: t.graphite, textColor: t.ink,
        leading: const Icon(Icons.brush, size: 20),
        title: Text('Drawing', style: TextStyle(fontSize: 14, fontWeight: on ? FontWeight.w700 : FontWeight.w500)), onTap: nothing,
      )),
      (_) => KitRow.tab('Drawing', nothing, icon: Icons.brush, selected: on),
    ),
    for (final change in [ignore, null]) ...{
      'check row $on ${change != null}': (
        (_) => CheckboxListTile(contentPadding: EdgeInsets.zero, dense: true, title: const Text('Ads'), value: on, onChanged: change),
        (_) => KitCheckRow('Ads', value: on, change: change),
      ),
      'check $on ${change != null}': (
        (_) => Checkbox(semanticLabel: 'Include failure log', value: on, onChanged: change),
        (_) => KitCheck('Include failure log', value: on, change: change),
      ),
      'choice $on ${change != null}': (
        (_) => ChoiceChip(label: const Text('Codex'), selected: on, showCheckmark: false, onSelected: change),
        (_) => KitChoice('Codex', selected: on, choose: change == null ? null : nothing),
      ),
    },
  },
  'settings section': (
    (t) => ListTile(
      minTileHeight: 72, contentPadding: const EdgeInsets.symmetric(horizontal: 20), leading: Icon(Icons.brush, color: t.graphite),
      title: Text('Drawing', style: TextStyle(fontSize: 16, color: t.ink)),
      subtitle: Text('Pens and paper', style: TextStyle(fontSize: 13, color: t.graphite)), onTap: nothing,
    ),
    (_) => const KitRow.section('Drawing', nothing, icon: Icons.brush, detail: 'Pens and paper'),
  ),
  'size tag': ((_) => const Chip(label: Text('4 px')), (_) => const KitTag('4 px')),
  for (final count in [0, 3]) 'count $count': (
    (_) => Badge.count(count: count, isLabelVisible: count > 0, child: const Icon(Icons.layers_outlined)),
    (_) => KitCount(count, child: const Icon(Icons.layers_outlined)),
  ),
  'fold': (
    (t) => ExpansionTile(
      tilePadding: EdgeInsets.zero, minTileHeight: 40, shape: const Border(), collapsedShape: const Border(),
      title: Text('More', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: t.ink)), children: const [Text('Inside')],
    ),
    (_) => const KitFold('More', children: [Text('Inside')]),
  ),
  for (final always in [true, false]) 'scroll bar $always': (
    (_) => Scrollbar(controller: scroll, thumbVisibility: always ? true : null, child: list(scroll)),
    (_) => KitScroll(controller: scroll, always: always, child: list(scroll)),
  ),
};

Future<(List<int>, String)> capture(WidgetTester tester, Draw draw, BrandTokens tokens, {double scale = 1}) async {
  await tester.pumpWidget(const SizedBox());
  final theme = tokens == BrandTokens.dark ? CanvelisTheme.dark() : CanvelisTheme.light();
  await tester.pumpWidget(MaterialApp(
    theme: theme, debugShowCheckedModeBanner: false,
    home: MediaQuery(data: MediaQueryData(size: const Size(360, 300), textScaler: TextScaler.linear(scale)), child: RepaintBoundary(
      key: const ValueKey('shot'),
      child: Scaffold(body: Center(child: Builder(builder: (context) => draw(BrandTokens.of(context))))),
    )),
  ));
  await tester.pumpAndSettle();
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(const ValueKey('shot')));
  final pixels = (await tester.runAsync(() async {
    final image = await boundary.toImage();
    final bytes = (await image.toByteData())!.buffer.asUint8List().toList();
    image.dispose();
    return bytes;
  }))!;
  final spoken = tester.getSemantics(find.byType(Scaffold)).toStringDeep().replaceAll(RegExp(r'#\d+'), '#');
  return (pixels, spoken);
}

void main() {
  for (final MapEntry(key: name, value: (plain, shared)) in cases.entries) {
    testWidgets('$name looks and speaks exactly as the plain control', (tester) async {
      tester.view..physicalSize = const Size(360, 300)..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final semantics = tester.ensureSemantics();
      for (final tokens in [BrandTokens.light, BrandTokens.dark]) {
        for (final scale in [1.0, 2.0]) {
          final before = await capture(tester, plain, tokens, scale: scale);
          final after = await capture(tester, shared, tokens, scale: scale);
          expect(after.$2, before.$2);
          expect(listEquals(after.$1, before.$1), isTrue, reason: 'pixels at text size $scale');
        }
      }
      semantics.dispose();
    });
  }

  testWidgets('extra controls report one choice by touch and keyboard and nothing while disabled', (tester) async {
    final calls = <String>[];
    Widget page(bool on) => MaterialApp(theme: CanvelisTheme.light(), home: Scaffold(body: SingleChildScrollView(child: Column(children: [
      KitRow('Row', on ? () => calls.add('row') : null),
      KitRow.command('Command', on ? () => calls.add('command') : null, icon: Icons.undo),
      KitCheckRow('Check row', value: false, change: on ? (value) => calls.add('check row $value') : null),
      KitCheck('Check', value: true, change: on ? (value) => calls.add('check $value') : null),
      KitChoice('Choice', selected: true, choose: on ? () => calls.add('choice') : null),
    ]))));
    Future<void> touch() async {
      for (final target in [find.text('Row'), find.text('Command'), find.text('Check row'), find.byType(KitCheck), find.text('Choice')]) {
        await tester.tap(target, warnIfMissed: false);
        await tester.pump();
      }
    }
    await tester.pumpWidget(page(true));
    await touch();
    const all = ['row', 'command', 'check row true', 'check false', 'choice'];
    expect(calls, all);
    calls.clear();
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    for (var i = 0; i < all.length; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
    }
    expect(calls, all);
    calls.clear();
    await tester.pumpWidget(page(false));
    await touch();
    expect(calls, isEmpty);
  });

  testWidgets('a fold opens and closes its content', (tester) async {
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: const Scaffold(body: KitFold('More', children: [Text('Inside')]))));
    expect(find.text('Inside'), findsNothing);
    await tester.tap(find.text('More'));
    await tester.pumpAndSettle();
    expect(find.text('Inside'), findsOneWidget);
    await tester.tap(find.text('More'));
    await tester.pumpAndSettle();
    expect(find.text('Inside'), findsNothing);
  });
}
