import 'dart:io';

import 'package:canvelis/screens/settings_sheet.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:canvelis/updates/app_updates.dart';
import 'package:canvelis/updates/install_kind.dart';
import 'package:canvelis/updates/update_installer.dart';
import 'package:canvelis/updates/update_service.dart';
import 'package:canvelis/updates/update_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump.dart';

void main() {
  testWidgets('update states fit Settings at four sizes in both themes', (tester) async {
    final temporary = Directory.systemTemp.createTempSync();
    addTearDown(() => temporary.deleteSync(recursive: true));
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    tester.view.devicePixelRatio = 1;
    final store = UpdateStateStore(temporary.path);
    final notes = Uri.parse('https://github.com/Soliman-Elhassanein/canvelis/releases/tag/v0.3.1');
    final states = <UpdateStatus, String>{
      const UpdateUpToDate(): 'Canvelis is up to date.',
      UpdateAvailable('0.3.1', notes): 'Version 0.3.1 is available.',
      UpdateAvailable('0.3.1', notes, skippedAfterFailure: true):
          'Version 0.3.1 was skipped because it couldn’t start.',
      UpdateReady('0.3.1', notes, '/example'): 'Version 0.3.1 is ready. It installs when Canvelis closes.',
      const UpdateDownloading('0.3.1', .42): 'Downloading 0.3.1… 42%',
      const UpdateFailed(UpdateProblem.offline): 'Couldn’t check for updates. You’re offline.',
      const UpdateFailed(UpdateProblem.unavailable): 'Couldn’t check for updates. Try again later.',
      const UpdateFailed(UpdateProblem.unverified): 'Couldn’t verify the update, so it wasn’t installed.',
      const UpdateFailed(UpdateProblem.noSpace, neededBytes: 120000000):
          'Not enough space for the update (needs 120 MB).',
    };
    AppUpdates updatesFor(InstallKind kind) => AppUpdates(
      UpdateService(kind: kind, stateStore: store, downloadFolder: temporary.path, runningVersion: '0.3.0'),
      UpdateInstaller(kind: kind, stateStore: store, paths: const InstallPaths(executable: '/example')),
    );

    Future<void> open(AppUpdates updates, ThemeData theme, Size size) async {
      tester.view.physicalSize = size;
      await tester.pumpWidget(MaterialApp(
        theme: theme,
        home: Builder(builder: (context) => Scaffold(body: TextButton(
          onPressed: () => showSettingsSheet(
            context: context,
            initialSettings: const DeviceSettings(),
            viewportWidth: size.width,
            onSettingsChanged: (settings) async => settings,
            onPickFolder: () async => null,
            updates: updates,
          ),
          child: const Text('Open Settings'),
        ))),
      ));
      await tester.tap(find.text('Open Settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('settings-tab-about')));
      await tester.pumpAndSettle();
      await tester.drag(find.byKey(const ValueKey('settings-page-about')), const Offset(0, -1800));
      await tester.pumpAndSettle();
    }

    for (final size in [const Size(375, 740), const Size(820, 1180), const Size(1180, 820), const Size(1440, 900)]) {
      for (final theme in [CanvelisTheme.light(), CanvelisTheme.dark()]) {
        final updates = updatesFor(InstallKind.linuxAppImage);
        await open(updates, theme, size);
        expect(find.byKey(const Key('settings-auto-update')), findsOneWidget);
        for (final MapEntry(key: status, value: message) in states.entries) {
          updates.service.status.value = status;
          await tester.pump();
          expect(find.text(message), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
        final check = find.byKey(const Key('settings-check-updates'));
        expect(tester.getSize(check).height, greaterThanOrEqualTo(48));
        updates.service.status.value = const UpdateChecking();
        await tester.pump();
        expect(widgetIn<OutlinedButton>(tester, check).onPressed, isNull);
        updates.service.status.value = const UpdateIdle();
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      }
    }

    for (final (kind, label) in [
      (InstallKind.linuxDeb, 'Download update'),
      (InstallKind.androidGithub, 'Update'),
      (InstallKind.store, 'Open store'),
    ]) {
      final updates = updatesFor(kind);
      updates.service.status.value = UpdateAvailable('0.3.1', notes);
      await open(updates, CanvelisTheme.dark(), const Size(375, 740));
      expect(find.byKey(const Key('settings-auto-update')), findsNothing);
      expect(find.widgetWithText(FilledButton, label), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    }
  });

  test('only successful updates produce a one-time Desk completion notice', () {
    final temporary = Directory.systemTemp.createTempSync();
    addTearDown(() => temporary.deleteSync(recursive: true));
    final store = UpdateStateStore(temporary.path);
    const kind = InstallKind.linuxAppImage;
    final updates = AppUpdates(
      UpdateService(kind: kind, stateStore: store, downloadFolder: temporary.path),
      UpdateInstaller(kind: kind, stateStore: store, paths: const InstallPaths(executable: '/example')),
    );
    store.saveSync(const UpdateState(rolledBackFrom: '0.3.1'));
    expect(updates.takeUpdatedVersion(), isNull);
    expect(store.loadSync().rolledBackFrom, '0.3.1');
    store.saveSync(const UpdateState(justUpdatedTo: '0.3.2'));
    final blocked = Directory('${temporary.path}/state.json.tmp')..createSync();
    expect(updates.takeUpdatedVersion(), isNull, reason: 'a note that cannot be marked as shown would come back');
    blocked.deleteSync();
    expect(updates.takeUpdatedVersion(), '0.3.2');
    expect(updates.takeUpdatedVersion(), isNull);
    updates.autoUpdate = false;
    final notes = Uri.https('example.com', '/notes');
    expect(updates.takeAvailabilityNotice(UpdateAvailable('0.3.3', notes, skippedAfterFailure: true)), isFalse);
    expect(updates.takeAvailabilityNotice(UpdateAvailable('0.3.3', notes)), isTrue);
    expect(updates.takeAvailabilityNotice(UpdateAvailable('0.3.3', notes)), isFalse);
  });
}
