import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/canvas_session.dart';
import 'package:canvelis/canvas/app/map_requests.dart';
import 'package:canvelis/canvas/render/mind_map.dart';
import 'package:canvelis/embeds/native_map_preview.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _all = {MapGrant.read, MapGrant.edit, MapGrant.create};
const _trip = CreateMap(
  MapDraft('Trip', [
    MapDraft('Places', [MapDraft('Tokyo'), MapDraft('Kyoto')]),
    MapDraft('Food', [MapDraft('Ramen')]),
    MapDraft('Travel'),
  ]),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  final engine = RustEngine();
  late CanvasSession session;
  BigInt shown() => engine.frame(1440, 900, 0).assistantRevision!;

  setUp(() {
    core.newCanvas();
    shown();
    session = CanvasSession(engine, CanvasController(engine), shown: shown, changed: (_) {});
  });

  MapAccess branch(int map, [int topic = 1]) => session.grant(_all, branch: (map: map, topic: topic));
  int trip() => session.accept(session.grant(_all).preview(_trip).value!).value!.map;

  Future<void> show(WidgetTester tester, MapPreview preview, {double width = 343}) => tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: width,
            child: SingleChildScrollView(child: NativeMapPreview(preview)),
          ),
        ),
      ),
    ),
  );
  final drawing = find.descendant(of: find.byType(NativeMapPreview), matching: find.byType(CustomPaint));

  testWidgets('the preview draws the same pixels as the map it becomes', (tester) async {
    final preview = session.grant(_all).preview(_trip).value!;
    await show(tester, preview, width: 1000);
    final paint = tester.widget<CustomPaint>(drawing);
    final size = paint.size;
    final map = session.accept(preview).value!.map;
    final made = engine.mindMap(map, shown())!;
    Future<List<int>> picture(void Function(Canvas canvas) draw) async {
      final recorder = ui.PictureRecorder();
      draw(Canvas(recorder));
      final drawn = recorder.endRecording();
      final image = await drawn.toImage(size.width.ceil(), size.height.ceil());
      final bytes = (await image.toByteData())!.buffer.asUint8List();
      image.dispose();
      drawn.dispose();
      return bytes;
    }

    final topics = made.topics.map((topic) => mapRect(topic.rect)).reduce((all, one) => all.expandToInclude(one)).inflate(8);
    expect(topics.size, size);
    final same = core.MindMapOut(
      root: made.root,
      layout: made.layout,
      bounds: (topics.left, topics.top, topics.width, topics.height),
      topics: made.topics,
    );
    await tester.runAsync(() async {
      final before = await picture((canvas) => paint.painter!.paint(canvas, size));
      expect(before, await picture((canvas) => paintMindMap(canvas, Offset.zero & size, same, image: (_, _) => null)));
      expect(before.any((byte) => byte != 0), isTrue);
    });
  });

  testWidgets('a branch keeps the colour and depth it has in the whole map', (tester) async {
    final access = branch(trip(), 5);
    final preview = access.preview(AddTopic(access.read().value!, const MapDraft('Udon'))).value!;
    expect([for (final topic in preview.topics) (topic.heading, topic.depth, topic.primary)], [
      ('Food', 1, 1),
      ('Ramen', 2, 1),
      ('Udon', 2, 1),
    ]);
    expect(preview.topics.first.connector, isNull);
    await show(tester, preview);
    expect(drawing, findsOneWidget);
  });

  testWidgets('it fits each screen, never grows, and stays 240 high at most', (tester) async {
    final children = [for (var i = 0; i < 20; i++) MapDraft('Topic $i')];
    for (final draft in [const MapDraft('One'), MapDraft('Many', children)]) {
      final preview = session.grant(_all).preview(CreateMap(draft, at: (700, 400))).value!;
      for (final width in [343.0, 788.0, 1248.0]) {
        await show(tester, preview, width: width);
        final box = tester.getRect(drawing);
        final natural = tester.widget<CustomPaint>(drawing).size;
        expect(box.width, lessThanOrEqualTo(width));
        expect(box.height, lessThanOrEqualTo(240.001));
        expect(box.width, lessThanOrEqualTo(natural.width + .001));
        expect(box.width / box.height, closeTo(natural.width / natural.height, .01));
        expect(tester.takeException(), isNull);
      }
    }
  });

  testWidgets('it reads the headings in tree order and holds no buttons', (tester) async {
    final semantics = tester.ensureSemantics();
    await show(tester, session.grant(_all).preview(_trip).value!);
    expect(
      find.bySemanticsLabel(
        'Mind map preview. Trip. Places, under Trip. Tokyo, under Places. Kyoto, under Places. '
        'Food, under Trip. Ramen, under Food. Travel, under Trip.',
      ),
      findsOneWidget,
    );
    expect(find.byWidgetPredicate((widget) => widget is ButtonStyleButton || widget is IconButton), findsNothing);
    semantics.dispose();
  });

  testWidgets('it names a removed topic, folded topics and content it leaves out', (tester) async {
    final map = trip();
    final access = branch(map);
    final root = access.read().value!;
    await show(tester, access.preview(RemoveTopic(root.children.last)).value!);
    expect(find.text('Removes “Travel” from “Trip”.'), findsOneWidget);

    session.accept(access.preview(CollapseTopic(root.children.first)).value!);
    final folded = branch(map);
    await show(tester, folded.preview(ExpandTopic(folded.read().value!.children.first)).value!);
    expect(find.text('This also shows topics that are folded now.'), findsOneWidget);

    final turn = engine.beginMindMapEdit(map, shown())!;
    engine.editMindMap(turn, [
      const core.MapEditIn(
        kind: core.MapEditKind.add,
        topic: 1,
        content: core.MapContentData(text: core.MapTextData(text: 'Private', rect: (4, 30, 80, 24))),
      ),
    ], const []);
    final noted = branch(map);
    await show(tester, noted.preview(RenameTopic(noted.read().value!, 'Japan')).value!);
    expect(find.text('Notes and pictures stay but are not drawn here.'), findsOneWidget);
    expect(find.textContaining('Private'), findsNothing);
  });

  testWidgets('a revoked preview draws and reads nothing', (tester) async {
    final semantics = tester.ensureSemantics();
    final access = session.grant(_all);
    final preview = access.preview(_trip).value!;
    access.revoke();
    await show(tester, preview);
    expect(drawing, findsNothing);
    expect(find.bySemanticsLabel(RegExp('Trip')), findsNothing);
    semantics.dispose();
  });

  test('each refusal is a sentence', () {
    for (final status in MapStatus.values) {
      expect(mapRefusal(status), endsWith('.'));
    }
  });
}
