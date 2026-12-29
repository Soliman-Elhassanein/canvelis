import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';

import '../../../integration_test/heavy_visual.dart';

void main() {
  const rect = Rect.fromLTWH(0, 0, 30, 30);
  const ink = 0x202020ff;
  int blue(int x, int y) => x == 12 ? ink : visualBlue;
  int red(int x, int y) => x == 12 ? ink : visualRed;

  RRect box(Rect area) => RRect.fromRectAndRadius(area, Radius.zero);

  test('a fractional card edge cannot supply a witness or foreground ink', () {
    final above = [(19, box(const Rect.fromLTRB(0, 0, 30, 5.36)))];
    final checks = visualChecks(rect, (_, y) => y == 5 ? 0x1c48b5ff : visualBlue,
        (_, y) => y == 5 ? 0xb5481cff : visualRed, above: above);
    expect(checks.keys.any((point) => point.$2 == 5), isFalse);
    expect(needsInkControl(checks), isTrue);
    expect(checks.keys, containsAll([for (var x = 5; x <= 7; x++) for (var y = 6; y <= 8; y++) (x, y)]));
    expect(visualCardBounds(above), contains('19=[0.0,0.0,30.0,5.36]'));
  });

  test('the complete witness clears upper card shadows while all fixed points stay scored', () {
    final above = [(19, box(const Rect.fromLTRB(0, 0, 30, 5.36)))];
    final checks = visualChecks(rect, blue, red, above: above, shadowReach: 4);
    expect(checks.keys, containsAll([for (var x = 5; x <= 7; x++) for (var y = 10; y <= 12; y++) (x, y)]));
    expect(checks.keys, containsAll([for (final x in [9, 15, 21]) for (final y in [9, 15, 21]) (x, y)]));
    expect(visualMismatch(checks, (x, y) => x == 9 && y == 9 ? ink : blue(x, y), red: false), isNotNull);
    expect(() => visualChecks(rect, blue, red, above: above, shadowReach: 18), throwsStateError);
  });

  test('lower cards and an upper edge overlap leave all nine points and a clear patch', () {
    final edge = box(const Rect.fromLTWH(0, 0, 7, 30));
    final above = cardsAboveVisual([(1, box(rect)), (2, box(rect)), (3, edge)], 2);
    expect(above, [(3, edge)]);
    final checks = visualChecks(rect, (x, _) => x < 7 ? ink : visualBlue, (x, _) => x < 7 ? ink : visualRed, above: above);
    expect(checks.keys, containsAll([for (final x in [9, 15, 21]) for (final y in [9, 15, 21]) (x, y)]));
    expect(checks.keys.every((p) => p.$1 >= 7), isTrue);
    expect(checks.keys, containsAll([for (var x = 7; x <= 9; x++) for (var y = 5; y <= 7; y++) (x, y)]));
    expect(needsInkControl(checks), isTrue);
    expect(() => addInkControl(checks, edge.outerRect, (_, _) => ink, cards: above), throwsStateError);
  });

  test('a missing visual or an upper card at a fixed pixel fails with the card id', () {
    expect(() => cardsAboveVisual([(1, box(rect))], 2), throwsStateError);
    final above = [(42, box(const Rect.fromLTWH(9, 9, 1, 1)))];
    expect(() => visualChecks(rect, blue, red, above: above),
        throwsA(isA<StateError>().having((e) => e.message, 'message', contains('42'))));
  });

  test('a card covering only one pixel of the sole changing patch prevents proof', () {
    int before(int x, int y) => x >= 5 && x < 8 && y >= 5 && y < 8 ? visualBlue : ink;
    int after(int x, int y) => before(x, y) == ink ? ink : visualRed;
    final above = [(3, box(const Rect.fromLTWH(7, 7, 1, 1)))];
    expect(() => visualChecks(rect, before, after, above: above), throwsStateError);
  });

  test('rechecking a witness uses the drawn rounded corner and pixel center', () {
    final corner = RRect.fromRectAndRadius(const Rect.fromLTWH(5, 5, 10, 10), const Radius.circular(5));
    requireClearSample([(3, corner)], 5, 5);
    expect(() => requireClearSample([(3, corner)], 6, 6), throwsStateError);
  });

  test('the original nine points and foreground ink between them are required', () {
    final checks = visualChecks(rect, blue, red);
    expect(checks.keys, containsAll([for (final x in [9, 15, 21]) for (final y in [9, 15, 21]) (x, y)]));
    expect(checks.keys.any((p) => p.$1 == 12), isTrue);
    expect(visualMismatch(checks, blue, red: false), isNull);
    expect(visualMismatch(checks, red, red: true), isNull);
    expect(visualMismatch(checks, (_, _) => visualBlue, red: false), isNotNull);
    expect(visualMismatch(checks, (_, _) => visualRed, red: true), isNotNull);
    expect(visualMismatch(checks, blue, red: true), isNotNull);
  });

  test('fully covered fixed points stay checked alongside an independently visible area', () {
    int before(int x, int y) => x < 22 ? ink : visualBlue;
    int after(int x, int y) => x < 22 ? ink : visualRed;
    final checks = visualChecks(rect, before, after);
    expect(visualMismatch(checks, after, red: true), isNull);
    expect(visualMismatch(checks, before, red: true), isNotNull);
    expect(visualMismatch(checks, (x, y) => x == 15 && y == 15 ? visualRed : after(x, y), red: true), isNotNull);
  });

  test('entirely hidden visuals cannot establish a visible transition', () {
    expect(() => visualChecks(rect, (_, _) => ink, (_, _) => ink), throwsStateError);
  });

  test('translucent ink must match both predicted blends', () {
    int before(int x, int y) => x == 9 ? 0x1c3477ff : visualBlue;
    int after(int x, int y) => x == 9 ? 0x77341cff : visualRed;
    final checks = visualChecks(rect, before, after);
    expect(needsInkControl(checks), isFalse);
    expect(visualMismatch(checks, before, red: false), isNull);
    expect(visualMismatch(checks, after, red: true), isNull);
    expect(visualMismatch(checks, (_, _) => visualBlue, red: false), isNotNull);
    expect(visualMismatch(checks, (_, _) => visualRed, red: true), isNotNull);
  });

  test('a clear visual needs a separate visible ink control in both captures', () {
    final checks = visualChecks(rect, (_, _) => visualBlue, (_, _) => visualRed);
    expect(needsInkControl(checks), isTrue);
    expect(() => addInkControl(checks, rect, (_, _) => 0), throwsStateError);
    const area = Rect.fromLTWH(0, 40, 30, 30);
    addInkControl(checks, area, (x, y) => x == 12 && y == 45 ? ink : 0);
    expect(visualMismatch(checks, (_, _) => visualBlue, red: false), isNotNull);
    expect(visualMismatch(checks, (_, _) => visualRed, red: true), isNotNull);
    expect(visualMismatch(checks, (_, y) => y == 45 ? ink : visualRed, red: true), isNull);
  });

  test('RGBA tolerance applies at every fixed point', () {
    final checks = visualChecks(rect, (_, _) => visualBlue, (_, _) => visualRed);
    String? check(int rgba) => visualMismatch(checks, (x, y) => x == 21 && y == 21 ? rgba : visualRed, red: true);
    expect(check(0xce5418ff), isNull);
    expect(check(0xce5518ff), isNotNull);
    expect(check(0xce4818fe), isNotNull);
  });
}
