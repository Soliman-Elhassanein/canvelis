import 'dart:io';

import 'package:canvelis/kit/panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

PanelButton button(String id, {String label = 'Copy'}) => PanelButton(id: id, label: label, icon: Icons.content_copy);

String? problem(List<PanelControl> controls, {int version = panelVersion, String id = 'menu'}) =>
    PanelDescription(version: version, id: id, controls: controls).problem;

void main() {
  test('a described panel is valid up to each limit and invalid past it', () {
    final full = [for (var i = 0; i < maxPanelControls; i++) button('$i')];
    expect(problem(const []), isNull);
    expect(problem(full), isNull);
    expect(problem([...full, const PanelDivider()]), contains('controls'));
    expect(problem([button('a', label: 'x' * maxPanelLabel)]), isNull);
    expect(problem([button('a', label: 'x' * (maxPanelLabel + 1))]), contains('label'));
    expect(problem([button('a', label: '  ')]), contains('label'));
    expect(problem([button('x' * (maxPanelLabel + 1))]), contains('id'));
    expect(problem([button('')]), contains('id'));
    for (final id in ['', 'x' * (maxPanelLabel + 1)]) {
      expect(problem(const [], id: id), contains('panel id'));
    }
  });

  test('only the current version is read', () {
    for (final version in [0, panelVersion + 1, -1]) {
      expect(problem([button('a')], version: version), contains('version'));
    }
  });

  test('ids are unique across rows and slots, and labels may repeat', () {
    expect(problem([button('a'), button('b')]), isNull);
    expect(problem([button('a'), button('a')]), contains('twice'));
    expect(problem([button('a'), const PanelSlot('a')]), contains('twice'));
    expect(problem([PanelRow(main: button('a'), side: button('a'))]), contains('twice'));
    expect(problem([PanelRow(main: button('a'), side: button('b', label: ''))]), contains('label'));
  });

  test('the kit imports only Flutter, the theme and itself', () {
    final allowed = RegExp(r"^import '(dart:\w+|package:flutter/[^']+|\.\./theme/[^']+|\w+\.dart)'");
    for (final file in Directory('lib/kit').listSync(recursive: true).whereType<File>()) {
      for (final line in file.readAsLinesSync().where((line) => line.startsWith(RegExp('import|export')))) {
        expect(line, matches(allowed), reason: file.path);
      }
    }
  });
}
