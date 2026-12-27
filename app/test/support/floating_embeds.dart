import 'dart:io';

import 'package:canvelis/main.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/theme/app_scale.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'pills.dart';
import 'pump.dart';

const settings = DeviceSettings(
  penPopupShown: true,
  defaultToolPosition: ToolPosition.left,
  seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'},
);
const desktop = Size(1440, 900);

Future<void> onLinux(Future<void> Function() body) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.linux;
  try {
    await body();
  } finally {
    debugDefaultTargetPlatformOverride = null;
  }
}

Future<void> openCanvas(WidgetTester tester, {Size size = desktop, DeviceSettings deviceSettings = settings, double uiScale = 1}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(const SizedBox.shrink());
  core.loadScene(seed: BigInt.zero, strokes: 0);
  await tester.pumpWidget(MaterialApp(
    theme: CanvelisTheme.light(),
    builder: (_, child) => AppScaleWrapper(scale: uiScale, child: child!),
    home: CanvasScreen(inkLayer: false, settings: deviceSettings, onUpdateSettings: (next) async => next),
  ));
  await tester.pump();
}

Future<int> addImage(WidgetTester tester, {double zoom = 3, Offset? at}) async {
  final png = await tester.runAsync(() => File('test/fixtures/embeds/clean/opaque.png').readAsBytes());
  final ticket = core.beginAddImages(at: at == null ? null : (at.dx, at.dy));
  final intake = await tester.runAsync(() => core.intakeBytes(bytes: png!, budgetLeft: core.addBudget(ticket: ticket)));
  final id = core.addImages(ticket: ticket, items: [intake!.item!]).added.single;
  if (zoom != 1) {
    final c = tester.getSize(find.byType(CanvasScreen)).center(Offset.zero);
    core.zoomAt(x: c.dx, y: c.dy, factor: zoom);
  }
  coreChanged(tester);
  await tester.pump();
  return id;
}

Future<int> floatImage(WidgetTester tester, {double zoom = 3, Offset? at}) async {
  final id = await addImage(tester, zoom: zoom, at: at);
  core.selectEmbeds(ids: [id]);
  coreChanged(tester);
  await settlePill(tester);
  await pillAction(tester, id, 'Float on screen');
  await tester.pump();
  return id;
}

Rect pictureRect(WidgetTester tester, int id) => tester.getRect(find.byKey(ValueKey('floating-picture-$id')));

Future<int> floatAt(WidgetTester tester, double x, double y) async {
  final id = await addImage(tester, zoom: 1);
  expect(core.floatEmbed(id: id), isTrue);
  expect(
    core.moveFloatingEmbed(id: id, rect: [x, y, 128, 96], commit: true),
    isTrue,
  );
  await tester.pump();
  return id;
}
