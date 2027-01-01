import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/export/export_choice.dart';
import 'package:canvelis/export/export_runner.dart';
import 'package:canvelis/export/export_sheet.dart';
import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/screens/canvases.dart';
import 'package:canvelis/screens/command_bar.dart';
import 'package:canvelis/screens/depth_gauge.dart';
import 'package:canvelis/kit/instant_dropdown.dart';
import 'package:canvelis/screens/new_canvas_screen.dart';
import 'package:canvelis/screens/pages_panel.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:canvelis/trash_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump.dart';

void _expectImmediateFrame(WidgetTester tester, Finder item) {
  expect(item, findsOneWidget);
  expect(tester.getSize(item).height, greaterThan(0));
  for (final fade in tester.widgetList<FadeTransition>(
    find.ancestor(of: item, matching: find.byType(FadeTransition)),
  )) {
    expect(fade.opacity.value, 1.0);
  }
  for (final scale in tester.widgetList<ScaleTransition>(
    find.ancestor(of: item, matching: find.byType(ScaleTransition)),
  )) {
    expect(scale.scale.value, 1.0);
  }
  for (final align in tester.widgetList<Align>(
    find.ancestor(of: item, matching: find.byType(Align)),
  )) {
    if (align.widthFactor != null) expect(align.widthFactor, 1.0);
    if (align.heightFactor != null) expect(align.heightFactor, 1.0);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets('zoom gauge menu opens all items immediately on the first frame', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 700);
    addTearDown(tester.view.reset);

    GaugeAction? chosen;
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: Scaffold(
        body: Align(
          alignment: Alignment.centerRight,
          child: DepthGauge(
            height: 460,
            readout: '1×',
            gauge: core.ZoomGaugeOut(
              currentLog10: 0,
              minLog10: -1,
              maxLog10: 1.2,
              atMin: false,
              bookmarkLog10: Float64List(0),
            ),
            bookmarkNames: const [],
            pageCount: null,
            activePage: 0,
            canViewBack: true,
            minimapOpen: false,
            zoomLocked: false,
            onJumpBookmark: (_) {},
            onPage: (_) {},
            onPageMarker: () {},
            onToggleMinimap: () {},
            onAction: (action) => chosen = action,
          ),
        ),
      ),
    ));

    await tester.tap(find.byKey(const ValueKey('gauge-menu')));
    await tester.pump();

    expect(find.bySubtype<PopupMenuItem<GaugeAction>>(), findsNWidgets(2));
    for (final label in ['Fit everything', 'Previous view']) {
      _expectImmediateFrame(tester, find.text(label));
      final row = find.ancestor(of: find.text(label), matching: find.bySubtype<PopupMenuItem<GaugeAction>>());
      expect(tester.getSize(row).height, 32);
    }

    await tester.tap(find.text('Fit everything'));
    await tester.pump();
    expect(chosen, GaugeAction.fitAll);
  });

  testWidgets('pages row menu opens all items immediately on the first frame', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(400, 700);
    addTearDown(tester.view.reset);

    core.newConfiguredCanvas(
      config: const core.NewCanvasConfig(
        spaceKind: core.SpaceKind.pages,
        pageWidthMm: 210,
        pageHeightMm: 297,
        infiniteZoom: false,
        defaultPaper: core.PaperSpecOut(
          pattern: core.PaperPattern.blank,
          paperColor: 0xFFFFFFFF,
          basePattern: core.PaperPattern.blank,
          spacingMm: 8.0,
          marginEnabled: false,
          marginMm: 25.0,
          lineColor: 0xFFCBD5E1,
          imageCoverFit: false,
        ),
        cover: core.CoverSpecOut(hasCover: false, builtInDesign: 0, showTitle: false),
        assets: [],
      ),
    );
    core.addPage(afterActive: true);

    var mutated = 0;
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: Scaffold(
        body: pagesSection(
          controller: CanvasController(RustEngine()),
          engine: RustEngine(),
          canvasTitle: 'Notes',
          assetImages: const {},
          onMutated: () => mutated++,
          revision: 0,
        ),
      ),
    ));

    expect(find.byIcon(Icons.check), findsNothing);
    expect(tester.getTopLeft(find.text('Page 1')).dx, tester.getTopLeft(find.text('Page 2')).dx);
    await tester.tap(find.byKey(const ValueKey('page-menu-0')));
    await tester.pump();

    for (final label in ['Add page after', 'Duplicate', 'Delete']) {
      _expectImmediateFrame(tester, find.text(label));
    }

    await tester.tap(find.text('Duplicate'));
    await tester.pump();
    expect(mutated, greaterThan(0));
  });

  testWidgets('InstantDropdown opens immediately, supports nullable null selection, disabled items, dismiss, and keyboard',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(600, 600);
    addTearDown(tester.view.reset);

    ToolPosition? current = ToolPosition.top;
    var calls = 0;
    ToolPosition? picked;

    Widget buildHost(StateSetter setHostState) => MaterialApp(
          theme: CanvelisTheme.light(),
          home: Scaffold(
            body: Center(
              child: InstantDropdown<ToolPosition?>(
                key: const ValueKey('pos-dropdown'),
                value: current,
                items: const [
                  DropdownMenuItem(value: null, child: Text('Default')),
                  DropdownMenuItem(value: ToolPosition.top, child: Text('Top')),
                  DropdownMenuItem(value: ToolPosition.bottom, enabled: false, child: Text('Bottom')),
                  DropdownMenuItem(value: ToolPosition.right, child: Text('Right')),
                ],
                onChanged: (next) {
                  calls++;
                  picked = next;
                  setHostState(() => current = next);
                },
              ),
            ),
          ),
        );

    await tester.pumpWidget(StatefulBuilder(builder: (_, setHostState) => buildHost(setHostState)));

    await tester.tap(find.byKey(const ValueKey('pos-dropdown')));
    await tester.pump();

    _expectImmediateFrame(tester, find.text('Default'));
    _expectImmediateFrame(tester, find.text('Right'));
    _expectImmediateFrame(tester, find.text('Bottom'));

    await tester.tap(find.text('Bottom'));
    await tester.pump();
    expect(calls, 0);

    await tester.tap(find.text('Default'));
    await tester.pump();
    expect(calls, 1);
    expect(picked, isNull);
    expect(current, isNull);

    await tester.tap(find.byKey(const ValueKey('pos-dropdown')));
    await tester.pump();
    _expectImmediateFrame(tester, find.text('Right'));
    await tester.tapAt(const Offset(5, 5));
    await tester.pump();
    expect(calls, 1);
    expect(find.text('Right'), findsNothing);

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    _expectImmediateFrame(tester, find.text('Right'));
    await tester.tap(find.text('Right'));
    await tester.pump();
    expect(calls, 2);
    expect(picked, ToolPosition.right);

    for (final theme in [CanvelisTheme.light(), CanvelisTheme.dark()]) {
      await tester.pumpWidget(MaterialApp(
        theme: theme,
        home: Scaffold(
          body: Center(
            child: InstantDropdown<ToolPosition?>(
              key: const ValueKey('styled-dropdown'),
              value: ToolPosition.top,
              items: const [
                DropdownMenuItem(value: null, child: Text('Default')),
                DropdownMenuItem(value: ToolPosition.top, child: Text('Top')),
              ],
              onChanged: (_) {},
            ),
          ),
        ),
      ));
      final ctx = tester.element(find.byKey(const ValueKey('styled-dropdown')));
      final tokens = BrandTokens.of(ctx);
      final material = tester.widget<Material>(
        find.descendant(
          of: find.byKey(const ValueKey('styled-dropdown')),
          matching: find.byType(Material),
        ),
      );
      expect(material.color, tokens.desk);
      final closedShape = material.shape! as RoundedRectangleBorder;
      expect(closedShape.borderRadius, InstantDropdown.shapeRadius);
      expect(closedShape.side.color, tokens.edge);

      await tester.tap(find.byKey(const ValueKey('styled-dropdown')));
      await tester.pump();
      final openShape = tester
          .widget<Material>(
            find.descendant(
              of: find.byKey(const ValueKey('styled-dropdown')),
              matching: find.byType(Material),
            ),
          )
          .shape! as RoundedRectangleBorder;
      expect(openShape.side.color, tokens.accent);
      expect(find.byIcon(Icons.check), findsNothing);
      expect(find.ancestor(of: find.text('Top'), matching: find.byWidgetPredicate(
        (widget) => widget is Semantics && widget.properties.selected == true,
      )), findsWidgets);

      await tester.tapAt(const Offset(5, 5));
      await tester.pump();
    }
  });

  testWidgets('all standardized dropdown placements render cleanly at phone, tablet, and desktop sizes',
      (tester) async {
    addTearDown(tester.view.reset);
    for (final size in [const Size(375, 740), const Size(820, 1180), const Size(1440, 900)]) {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;

      await tester.pumpWidget(MaterialApp(
        theme: CanvelisTheme.dark(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: Column(
              children: [
                canvasViewSection(
                  toolPosition: ToolPosition.bottom,
                  toolPositionOverride: null,
                  minimapPosition: MinimapPosition.bottomRight,
                  zoomGaugePosition: ZoomGaugePosition.right,
                  layout: CanvasLayout.full,
                  lockZoom: false,
                  lockPan: false,
                  embedsOverTools: false,
                  onEmbedsOverToolsChanged: (_) {},
                  onSelectToolPosition: (_) {},
                  onMinimapPositionChanged: (_) {},
                  onZoomGaugePositionChanged: (_) {},
                  onLayoutChanged: (_) {},
                  onLockZoomChanged: (_) {},
                  onLockPanChanged: (_) {},
                  onExport: () {},
                ),
                ExportSheet(
                  canvasName: 'Sample',
                  pages: true,
                  pageCount: 2,
                  initialChoice: const ExportChoice(ExportFormat.pdf, ExportRange.allPages),
                  summary: (_) async => const ExportSummary(hasInk: true),
                  start: (choice) => ExportJob(
                    choice.format,
                    choice.suggestedName('Sample'),
                    Future.value(Uint8List(0)),
                  ),
                  pickLocation: (_, _, {String? initialDirectory}) async => null,
                  phone: size.width < 600,
                ),
              ],
            ),
          ),
        ),
      ));
      expect(find.byType(InstantDropdown<ToolPosition?>), findsOneWidget);
      expect(find.byType(InstantDropdown<ZoomGaugePosition>), findsOneWidget);
      expect(find.byType(InstantDropdown<MinimapPosition>), findsOneWidget);
      expect(find.byType(InstantDropdown<ExportFormat>), findsOneWidget);
      for (final field in [find.byType(InstantDropdown<ExportFormat>), find.byType(InstantDropdown<ExportRange>)]) {
        expect(tester.getSize(field).height, 28);
        expect(tester.getSize(field).width, lessThanOrEqualTo(156));
      }
      expect(tester.takeException(), isNull, reason: 'Dropdown layout at $size');
    }

    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1180, 820);
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.dark(),
      home: Scaffold(
        body: Builder(
          builder: (context) => ElevatedButton(
            onPressed: () => showNewCanvasScreen(
              context: context,
              settings: const DeviceSettings(
                setupDefaults: CanvasSetupDefaults(spaceKind: core.SpaceKind.pages),
              ),
              viewportWidth: 1180,
            ),
            child: const Text('Setup'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('Setup'));
    await tester.pumpAndSettle();
    expect(find.byType(InstantDropdown<PageSizePreset>), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('command bar opens its full list immediately without transitions', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(900, 700);
    addTearDown(tester.view.reset);

    var ran = false;
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () => showCommandBar(
              context: context,
              items: [
                CommandItem(kind: CommandKind.command, label: 'Fit everything', run: () => ran = true),
                CommandItem(kind: CommandKind.command, label: 'Home', run: () {}),
              ],
            ),
            child: const Text('Open bar'),
          ),
        ),
      ),
    ));

    await tester.tap(find.text('Open bar'));
    await tester.pump();

    _expectImmediateFrame(tester, find.byKey(const ValueKey('command-bar')));
    _expectImmediateFrame(tester, find.text('Fit everything'));
    _expectImmediateFrame(tester, find.text('Home'));

    await tester.tap(find.text('Fit everything'));
    await tester.pump();
    expect(ran, isTrue);
  });

  testWidgets('library sort dropdown and entry menus open immediately on the first frame', (tester) async {
    final root = (await tester.runAsync(() => Directory.systemTemp.createTemp('canvelis-menus-')))!;
    addTearDown(() => root.delete(recursive: true));
    final folder = Directory('${root.path}/Canvases')..createSync();
    await tester.runAsync(() async {
      core.loadScene(seed: BigInt.zero, strokes: 0);
      await File('${folder.path}/Notes.cnvl')
          .writeAsBytes(await core.saveDocument(canvasId: LocalStore.newCanvasId()));
    });

    Future<void> pumpLibrary(Size size) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      await tester.pumpWidget(MaterialApp(
        theme: CanvelisTheme.light(),
        home: CanvasesScreen(
          rootPath: folder.path,
          settings: const DeviceSettings(),
          previewCache: PreviewCache(cacheDirectory: '${root.path}/cache'),
          trashStore: TrashStore(),
          onOpenCanvas: (_, {origin}) async {},
          onNewCanvas: (_) async {},
          onOpenFile: () async {},
          onSettingsChanged: (s) async => s,
          onPickFolder: () async => folder.path,
          onRootMissing: () {},
        ),
      ));
      await pumpUntilFound(tester, find.text('Notes'));
    }

    addTearDown(tester.view.reset);

    await pumpLibrary(const Size(375, 740));
    expect(find.byTooltip('More options'), findsNothing);
    expect(find.text('New folder'), findsOneWidget);
    expect(find.byTooltip('Open file'), findsOneWidget);
    expect(find.byTooltip('Settings'), findsOneWidget);
    await tester.tap(find.text('Last edited'));
    await tester.pump();
    _expectImmediateFrame(tester, find.text('Name A–Z'));
    await tester.tapAt(const Offset(5, 5));
    await tester.pump();

    final phoneEntryMenu = find.byTooltip('More actions for Notes').first;
    await tester.ensureVisible(phoneEntryMenu);
    await tester.pump();
    await tester.tap(phoneEntryMenu);
    await tester.pump();
    for (final label in ['Open', 'Rename canvas', 'Move', 'Copy', 'Delete']) {
      _expectImmediateFrame(tester, find.text(label));
    }
    await tester.tapAt(const Offset(5, 5));
    await tester.pump();

    await pumpLibrary(const Size(1280, 800));
    await tester.tap(find.text('Last edited'));
    await tester.pump();
    _expectImmediateFrame(tester, find.text('Name A–Z'));
    await tester.tapAt(const Offset(5, 5));
    await tester.pump();

    final entryMenu = find.byTooltip('More actions for Notes').first;
    await tester.tap(entryMenu);
    await tester.pump();
    for (final label in ['Open', 'Rename canvas', 'Move', 'Copy', 'Delete']) {
      _expectImmediateFrame(tester, find.text(label));
    }
  });

  test('app/lib uses InstantDropdown cleanly and disables animation on every PopupMenuButton and showMenu', () {
    final hits = <String>[];
    String sliceCall(String text, int openParenIndex) {
      var depth = 0;
      for (var i = openParenIndex; i < text.length; i++) {
        final c = text.codeUnitAt(i);
        if (c == 0x28) {
          depth++;
        } else if (c == 0x29) {
          depth--;
          if (depth == 0) return text.substring(openParenIndex, i + 1);
        }
      }
      return text.substring(openParenIndex);
    }

    for (final entity in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (!entity.path.endsWith('.dart') || entity.path.contains('/src/rust/')) continue;
      final content = entity.readAsStringSync();
      if (RegExp(r'\bDropdownButton(?:HideUnderline)?\b').hasMatch(content)) {
        hits.add('${entity.path}: raw DropdownButton found');
      }
      for (final match in RegExp(r'\bInstantDropdown(?:<[^>]*>)?\(').allMatches(content)) {
        final call = sliceCall(content, match.end - 1);
        if (call.contains('underline:') || call.contains('borderRadius:')) {
          final line = '\n'.allMatches(content.substring(0, match.start)).length + 1;
          hits.add('${entity.path}:$line: InstantDropdown must use its built-in unified shape');
        }
      }
      if (entity.path.endsWith('new_canvas_screen.dart') &&
          content.contains('InputDecorator') &&
          content.contains('InstantDropdown')) {
        hits.add('${entity.path}: InstantDropdown should not be wrapped in InputDecorator');
      }
      for (final match in RegExp(r'\b(?:PopupMenuButton|showMenu)(?:<[^>]*>)?\(').allMatches(content)) {
        final call = sliceCall(content, match.end - 1);
        if (!call.contains('popUpAnimationStyle: AnimationStyle.noAnimation')) {
          final line = '\n'.allMatches(content.substring(0, match.start)).length + 1;
          hits.add('${entity.path}:$line: missing popUpAnimationStyle: AnimationStyle.noAnimation');
        }
      }
    }
    expect(hits, isEmpty);
  });
}
