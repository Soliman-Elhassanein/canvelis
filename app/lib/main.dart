import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb, kReleaseMode;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/semantics.dart' show SemanticsService;
import 'package:flutter/services.dart';

import 'canvas.dart';
import 'canvas_folder.dart';
import 'canvas_session.dart';
import 'embeds/add_images.dart';
import 'embeds/embed_clipboard.dart';
import 'embeds/embed_drop.dart';
import 'embeds/embeds_list.dart';
import 'embeds/floating_layer.dart';
import 'embeds/minimized_button.dart';
import 'export/export_choice.dart';
import 'export/export_runner.dart';
import 'export/export_sheet.dart';
import 'input.dart';
import 'ink_layer.dart';
import 'local_store.dart';
import 'local_store_web.dart' if (dart.library.io) 'local_store_io.dart' as platform;
import 'previews.dart';
import 'records.dart';
import 'screens/bookmarks_sheet.dart';
import 'screens/brush_cursor.dart';
import 'keyboard_shortcuts.dart';
import 'screens/canvas_controls.dart';
import 'screens/canvas_toast.dart';
import 'screens/floating_palette.dart';
import 'screens/canvas_dock.dart';
import 'screens/depth_gauge.dart';
import 'screens/canvas_options_sheet.dart';
import 'screens/canvases.dart';
import 'screens/command_bar.dart';
import 'screens/first_run.dart';
import 'screens/image_import.dart';
import 'screens/inspector.dart';
import 'screens/minimap.dart';
import 'screens/new_canvas_screen.dart';
import 'screens/pages_panel.dart';
import 'screens/paper_cover_controls.dart';
import 'settings.dart';
import 'src/rust/api.dart' as core;
import 'src/rust/frb_generated.dart';
import 'theme/app_scale.dart';
import 'theme/brand.dart';
import 'theme/zoom_route.dart';
import 'trash_store.dart';
import 'updates/app_updates.dart';
import 'updates/update_installer.dart' show StartAction;
import 'updates/update_source.dart' show failUpdateTestStart;

String? launchCanvasPath(List<String> args) =>
    args.isNotEmpty && args.first.isNotEmpty ? args.first : null;

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  final (updates, startAction) = await AppUpdates.start();
  if (startAction == StartAction.exitNow) exit(0);
  if (failUpdateTestStart) exit(1);
  await RustLib.init();
  final path = launchCanvasPath(args);
  if (path != null) {
    await openCanvasAtPath(path);
    return;
  }
  final store = SettingsStore();
  final settings = await store.load();
  updates?.autoUpdate = settings.autoUpdate;
  final messenger = GlobalKey<ScaffoldMessengerState>();
  runApp(CanvelisApp(
    initialSettings: settings,
    settingsStore: store,
    messenger: messenger,
    updates: updates,
  ));
}

const _openUnreadableMessage =
    "Couldn't open your saved ink. The file was kept for recovery. "
    "New edits won't be saved in this session.";
const _openNotFoundMessage =
    "Couldn't find that canvas file. New edits won't be saved in this session.";

Future<void> openLocalCanvas(LocalStore store) async {
  final messenger = GlobalKey<ScaffoldMessengerState>();
  late final CanvasStartup startup;
  startup = await CanvasStartup.open(store, onSaveFailure: (error) {
    _showSaveFailure(messenger, error, () => startup.autosave?.flush());
  });
  _runCanvasApp(
    autosave: startup.autosave,
    messenger: messenger,
    openFailureMessage: startup.openFailed ? _openUnreadableMessage : null,
    canvasPath: store.path,
  );
}

Future<CanvasSession> openCanvasAtPath(
  String path, {
  String? journalDirectory,
  void Function(core.SaveStatus status)? onSaveOutcome,
}) async {
  final messenger = GlobalKey<ScaffoldMessengerState>();
  late final CanvasSession session;
  session = CanvasSession(
    journalDirectory: journalDirectory,
    onSaveOutcome: onSaveOutcome,
    onSaveFailure: (error) {
      _showSaveFailure(messenger, error, () => session.flush());
    },
  );
  final result = await session.openPath(path);
  final opened = result == CanvasOpenResult.opened;
  final title = CanvasFolder.stripCanvasExtension(
    path.split(Platform.pathSeparator).last,
  );
  final canvasIdHex = session.canvasId != null ? canvasIdToHex(session.canvasId!) : null;
  _runCanvasApp(
    autosave: opened ? session.autosave : null,
    messenger: messenger,
    openFailureMessage: switch (result) {
      CanvasOpenResult.opened => null,
      CanvasOpenResult.notFound => _openNotFoundMessage,
      CanvasOpenResult.unreadable => _openUnreadableMessage,
    },
    title: title,
    canvasIdHex: canvasIdHex,
    canvasPath: session.path ?? path,
  );
  return session;
}

void _showSaveFailure(
  GlobalKey<ScaffoldMessengerState> messenger,
  Object error,
  Future<void>? Function() retry,
) {
  developer.log('Saving the canvas failed', error: error);
  messenger.currentState
    ?..removeCurrentSnackBar()
    ..showSnackBar(SnackBar(
      content: const Text("Couldn't save your ink. We'll try again on your next edit."),
      action: SnackBarAction(label: 'Try again', onPressed: () {
        unawaited(retry());
      }),
    ));
}

void _runCanvasApp({
  required Autosave? autosave,
  required GlobalKey<ScaffoldMessengerState> messenger,
  String? openFailureMessage,
  String title = 'Canvas',
  String? canvasIdHex,
  String? canvasPath,
}) {
  runApp(SpikeApp(
    autosave: autosave,
    messenger: messenger,
    title: title,
    canvasIdHex: canvasIdHex,
    canvasPath: canvasPath,
  ));
  if (openFailureMessage != null) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      messenger.currentState?.showSnackBar(SnackBar(content: Text(openFailureMessage)));
    });
  }
}

/// What the app starts from: the saved canvas reopened, a fresh canvas that autosaves,
/// or a safe fallback. The fallback runs in memory only, because the file on disk could
/// not be read or parsed: that file is kept untouched, so the first edit can never
/// overwrite it, while the app itself stays usable.
class CanvasStartup {
  const CanvasStartup._(this.autosave, {this.openFailed = false});

  /// The autosave that persists edits, or null in the fallback session.
  final Autosave? autosave;
  final bool openFailed;

  /// Reads the saved canvas and decides what the app starts from. The app always opens:
  /// a read or parse failure is logged and becomes a fallback session.
  static Future<CanvasStartup> open(LocalStore store,
      {void Function(Object error)? onSaveFailure}) async {
    if (platform.isLinuxCanvasFileSupported && store.directory != null && store.path != null) {
      final session = CanvasSession(
        journalDirectory: '${store.directory}/journal',
        onSaveFailure: onSaveFailure,
      );
      switch (await session.openPath(store.path!)) {
        case CanvasOpenResult.opened:
          return CanvasStartup._(session.autosave);
        case CanvasOpenResult.notFound:
          await session.createAt(store.path!, createParentDirectory: true);
          return CanvasStartup._(session.autosave);
        case CanvasOpenResult.unreadable:
          return const CanvasStartup._(null, openFailed: true);
      }
    }
    Uint8List? saved;
    try {
      saved = await store.read();
    } catch (error, stack) {
      developer.log('Reading the saved canvas failed; it is kept and this session stays in memory',
        error: error, stackTrace: stack);
      return const CanvasStartup._(null, openFailed: true);
    }
    if (saved == null) {
      return CanvasStartup._(Autosave(store, onFailure: onSaveFailure));
    }
    try {
      final canvasId = await core.openDocument(bytes: saved);
      return CanvasStartup._(Autosave(store, canvasId: canvasId, onFailure: onSaveFailure));
    } catch (error, stack) {
      developer.log('Opening the saved canvas failed; it is kept and this session stays in memory',
        error: error, stackTrace: stack);
      return const CanvasStartup._(null, openFailed: true);
    }
  }
}

void startCanvasSession() {
  core.loadScene(seed: BigInt.zero, strokes: 0);
  runApp(const SpikeApp());
}

/// Main Canvelis shell routing first-run folder selection, canvases list, and drawing canvas.
class CanvelisApp extends StatefulWidget {
  const CanvelisApp({
    super.key,
    required this.initialSettings,
    required this.settingsStore,
    this.messenger,
    this.previewCache,
    this.pickDirectory,
    this.pickCanvasFile,
    this.pickImageFile,
    this.isFolderReadable,
    this.journalDirectory,
    this.trashStore,
    this.inkLayer = true,
    this.updates,
  });

  final DeviceSettings initialSettings;
  final SettingsStore settingsStore;
  final GlobalKey<ScaffoldMessengerState>? messenger;
  final PreviewCache? previewCache;
  final Future<String?> Function()? pickDirectory;
  final Future<String?> Function()? pickCanvasFile;
  final Future<String?> Function()? pickImageFile;
  final bool Function(String path)? isFolderReadable;
  final String? journalDirectory;
  final TrashStore? trashStore;
  final bool inkLayer;

  /// Checks for and installs updates; null in tests and builds that keep no app data.
  final AppUpdates? updates;

  @override
  State<CanvelisApp> createState() => _CanvelisAppState();
}

class _CanvelisAppState extends State<CanvelisApp> {
  late final GlobalKey<ScaffoldMessengerState> _messenger =
      widget.messenger ?? GlobalKey<ScaffoldMessengerState>();
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  late DeviceSettings _settings = widget.initialSettings;
  late DeviceSettings _lastSavedSettings = widget.initialSettings;
  int _settingsSeq = 0;
  late String? _currentFolder = widget.initialSettings.canvasFolder;
  String? _folderError;
  bool _rootMissing = false;
  bool _openingCanvas = false;
  CanvasSession? _activeSession;
  String? _activeTitle;
  String? _activeCanvasIdHex;
  int _refreshToken = 0;

  /// Where the open canvas came from on the Desk, so it can zoom out of and back into that sheet.
  Rect? _zoomOrigin;

  AppLifecycleListener? _exitListener;
  bool _confirmingExit = false;
  Future<void> Function()? _activeCanvasFlush;

  @override
  void initState() {
    super.initState();
    final folder = _settings.canvasFolder;
    if (folder != null && folder.isNotEmpty) {
      _rootMissing = !_isFolderReadable(folder);
    }
    _exitListener = AppLifecycleListener(onExitRequested: _handleExitRequest);
    final updates = widget.updates;
    if (updates != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => updates.onFirstFrame());
    }
  }

  Future<ui.AppExitResponse> _handleExitRequest() async {
    final isDesktop = !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.linux ||
            defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.macOS);
    if (isDesktop) {
      if (_confirmingExit) return ui.AppExitResponse.cancel;
      final navContext = _navigatorKey.currentContext;
      if (mounted && navContext != null) {
        _confirmingExit = true;
        try {
          final confirmed = await showDialog<bool>(
            context: navContext,
            builder: (context) => AlertDialog(
              key: const ValueKey('exit-confirm-dialog'),
              title: const Text('Close Canvelis?'),
              content: Text(
                _activeSession != null
                    ? 'Your canvas will be saved before closing.'
                    : 'Are you sure you want to close Canvelis?',
              ),
              actions: [
                TextButton(
                  key: const ValueKey('exit-cancel-button'),
                  onPressed: () => Navigator.of(context).pop(false),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  key: const ValueKey('exit-confirm-button'),
                  onPressed: () => Navigator.of(context).pop(true),
                  child: const Text('Close'),
                ),
              ],
            ),
          );
          if (confirmed != true) return ui.AppExitResponse.cancel;
          await _activeCanvasFlush?.call();
          await widget.updates?.onExit();
          return ui.AppExitResponse.exit;
        } finally {
          _confirmingExit = false;
        }
      }
    }
    await _activeCanvasFlush?.call();
    await widget.updates?.onExit();
    return ui.AppExitResponse.exit;
  }

  @override
  void dispose() {
    _exitListener?.dispose();
    super.dispose();
  }

  Future<String?> _pickFolder() {
    if (widget.pickDirectory != null) return widget.pickDirectory!();
    return getDirectoryPath();
  }

  Future<String?> _pickFile() async {
    if (widget.pickCanvasFile != null) return widget.pickCanvasFile!();
    const typeGroup = XTypeGroup(label: 'Canvelis canvases', extensions: ['cnvl']);
    final picked = await openFile(acceptedTypeGroups: [typeGroup]);
    return picked?.path;
  }

  bool _isFolderReadable(String path) =>
      (widget.isFolderReadable ?? CanvasFolder.isReadable)(path);

  Future<void> _chooseFolder() async {
    final picked = await _pickFolder();
    if (picked == null || picked.isEmpty || !mounted) return;
    if (!_isFolderReadable(picked)) {
      setState(() => _folderError = "Can't read that folder. Choose another folder.");
      return;
    }
    final next = _settings.copyWith(canvasFolder: picked);
    try {
      await widget.settingsStore.save(next);
    } catch (error) {
      if (mounted) setState(() => _folderError = "Couldn't save your folder choice: $error");
      return;
    }
    _lastSavedSettings = next;
    if (!mounted) return;
    setState(() {
      _settings = next;
      _currentFolder = picked;
      _folderError = null;
      _rootMissing = false;
      _refreshToken++;
    });
  }

  Future<void> _retryFolder() async {
    final folder = _settings.canvasFolder;
    if (folder == null) return;
    if (_isFolderReadable(folder)) {
      setState(() {
        _rootMissing = false;
        _folderError = null;
        _refreshToken++;
      });
    } else {
      setState(() => _folderError = 'Folder is still unavailable.');
    }
  }

  Future<DeviceSettings> _updateSettings(DeviceSettings updated, {bool optimistic = false}) async {
    if (updated.canvasFolder != _settings.canvasFolder && updated.canvasFolder != null) {
      if (!_isFolderReadable(updated.canvasFolder!)) {
        throw const SettingsSaveException("Can't access that folder.");
      }
    }
    final seq = ++_settingsSeq;
    if (optimistic && updated.canvasFolder == _settings.canvasFolder) _settings = updated;
    try {
      await widget.settingsStore.save(updated);
      _lastSavedSettings = updated;
      if (!mounted) return updated;
      if (seq == _settingsSeq) {
        setState(() {
          final rootChanged = updated.canvasFolder != _settings.canvasFolder;
          _settings = updated;
          widget.updates?.autoUpdate = updated.autoUpdate;
          if (rootChanged) {
            _currentFolder = updated.canvasFolder;
            _rootMissing = false;
            _refreshToken++;
          }
        });
      }
      return updated;
    } catch (_) {
      if (mounted && seq == _settingsSeq && _settings != _lastSavedSettings) {
        setState(() => _settings = _lastSavedSettings);
      }
      rethrow;
    }
  }

  CanvasSession _newSession() {
    late final CanvasSession session;
    session = CanvasSession(
      journalDirectory: widget.journalDirectory,
      onSaveFailure: (error) => _showSaveFailure(_messenger, error, () => session.flush()),
    );
    return session;
  }

  void _showMessage(String message) {
    _messenger.currentState
      ?..removeCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<String> _describeOpenFailure(String path) async {
    final file = File(path);
    if (!file.existsSync()) return "Couldn't find that canvas file.";
    try {
      final bytes = await file.readAsBytes();
      final status = await core.inspectCanvasBytes(bytes: bytes);
      return switch (status) {
        core.FileClass.newerVersion =>
          'This canvas was made with a newer version of Canvelis.',
        core.FileClass.corrupt =>
          'This canvas is corrupt and could not be opened. The file was left unchanged.',
        core.FileClass.readable => "Couldn't open that canvas.",
      };
    } on FileSystemException {
      return "Can't access that canvas file.";
    }
  }

  Future<void> _openCanvasPath(String path, {Rect? origin}) async {
    if (_openingCanvas) return;
    _openingCanvas = true;
    try {
      await _activeSession?.flush();
      if (_activeSession?.hasUnsavedChanges ?? false) return;
      final session = _newSession();
      final result = await session.openPath(path);
      if (!mounted) return;
      if (result != CanvasOpenResult.opened) {
        _showMessage(await _describeOpenFailure(path));
        return;
      }
      final parentDir = File(path).parent.path;
      final root = _settings.canvasFolder;
      setState(() {
        _activeSession = session;
        _zoomOrigin = origin;
        _activeTitle = CanvasFolder.stripCanvasExtension(
          path.split(Platform.pathSeparator).last,
        );
        _activeCanvasIdHex =
            session.canvasId != null ? canvasIdToHex(session.canvasId!) : null;
        if (root != null && CanvasFolder.isInsideRoot(root, parentDir)) {
          _currentFolder = parentDir;
        }
      });
      _rememberRecent(path, _activeCanvasIdHex);
    } finally {
      _openingCanvas = false;
    }
  }

  Future<void> _createNewCanvas(String folderPath) async {
    await _createConfiguredCanvas(
      folderPath,
      title: null,
      config: _settings.setupDefaults.toNewCanvasConfig(),
    );
  }

  Future<void> _openNewCanvasSetup(String folderPath) async {
    if (_openingCanvas) return;
    final navContext = _navigatorKey.currentContext ?? context;
    final width = MediaQuery.sizeOf(navContext).width;
    final result = await showNewCanvasScreen(
      context: navContext,
      settings: _settings,
      viewportWidth: width,
      pickImagePath: widget.pickImageFile,
    );
    if (result == null || !mounted) return;
    try {
      await _updateSettings(_settings.copyWith(setupDefaults: result.updatedDefaults));
    } catch (error, stack) {
      developer.log('Saving setup defaults failed', error: error, stackTrace: stack);
    }
    if (!mounted) return;
    await _createConfiguredCanvas(
      folderPath,
      title: result.title,
      config: result.config,
    );
  }

  Future<void> _createConfiguredCanvas(
    String folderPath, {
    required String? title,
    required core.NewCanvasConfig config,
  }) async {
    if (_openingCanvas) return;
    _openingCanvas = true;
    try {
      await _activeSession?.flush();
      if (_activeSession?.hasUnsavedChanges ?? false) return;
      final baseName =
          (title != null && CanvasFolder.isValidEntryName(title)) ? title.trim() : 'Untitled canvas';
      final nextPath = await CanvasFolder.nextCanvasPath(folderPath, base: baseName);
      final session = _newSession();
      await session.createAt(nextPath);
      core.newConfiguredCanvas(config: config);
      session.autosave?.edited();
      await session.flush();
      if (!mounted) return;
      if (!File(nextPath).existsSync()) {
        _showMessage("Couldn't create a new canvas.");
        return;
      }
      setState(() {
        _activeSession = session;
        _activeTitle = CanvasFolder.stripCanvasExtension(
          nextPath.split(Platform.pathSeparator).last,
        );
        _activeCanvasIdHex =
            session.canvasId != null ? canvasIdToHex(session.canvasId!) : null;
        _currentFolder = folderPath;
        _zoomOrigin = null;
      });
      _rememberRecent(nextPath, _activeCanvasIdHex);
    } on Exception catch (error) {
      if (mounted) _showMessage("Couldn't create a new canvas: $error");
    } finally {
      _openingCanvas = false;
    }
  }

  Future<void> _openExternalFile() async {
    final picked = await _pickFile();
    if (picked == null || picked.isEmpty) return;
    await _openCanvasPath(picked);
  }

  Future<void> _renameActiveCanvas() async {
    final session = _activeSession;
    final title = _activeTitle;
    final navContext = _navigatorKey.currentContext;
    if (session == null || title == null || navContext == null) return;

    await showRenameCanvasDialog(
      context: navContext,
      initialName: title,
      onRename: (name) async {
        final result = await session.rename(CanvasFolder.withCanvasExtension(name));
        final path = session.path;
        if (result.status == core.RenameStatus.ok && path != null &&
            mounted && identical(_activeSession, session)) {
          final updatedTitle = CanvasFolder.stripCanvasExtension(path.split(Platform.pathSeparator).last);
          setState(() => _activeTitle = updatedTitle);
          _rememberRecent(path, _activeCanvasIdHex);
        }
        return result;
      },
    );
  }

  void _closeActiveCanvas() {
    setState(() {
      _activeSession = null;
      _activeTitle = null;
      _activeCanvasIdHex = null;
      _refreshToken++;
    });
  }

  Widget _buildHome() {
    final folder = _settings.canvasFolder;
    if (folder == null || folder.isEmpty) {
      return FirstRunScreen(
        onChooseFolder: _chooseFolder,
        errorMessage: _folderError,
      );
    }
    final activeSession = _activeSession;
    if (activeSession != null) {
      return CanvasScreen(
        key: ValueKey(activeSession),
        autosave: activeSession.autosave,
        inkLayer: widget.inkLayer,
        title: _activeTitle ?? 'Canvas',
        canvasIdHex: _activeCanvasIdHex,
        canvasPath: activeSession.path,
        settings: _settings,
        onBack: _closeActiveCanvas,
        onRename: platform.isLinuxCanvasFileSupported ? _renameActiveCanvas : null,
        onEnqueueSettings: (next) => _updateSettings(next, optimistic: true),
        onOpenPath: _openCanvasPath,
        pickImageFile: widget.pickImageFile,
        onRegisterQuitFlush: (flush) => _activeCanvasFlush = flush,
      );
    }
    if (_rootMissing) {
      return FolderUnavailableScreen(
        folderPath: folder,
        onChooseFolder: _chooseFolder,
        onRetry: _retryFolder,
        errorMessage: _folderError,
      );
    }
    return CanvasesScreen(
      rootPath: folder,
      initialFolder: _currentFolder ?? folder,
      settings: _settings,
      updates: widget.updates,
      previewCache: widget.previewCache,
      trashStore: widget.trashStore,
      refreshToken: _refreshToken,
      onOpenCanvas: _openCanvasPath,
      onNewCanvas: _createNewCanvas,
      onSetupNewCanvas: _openNewCanvasSetup,
      onOpenFile: _openExternalFile,
      onSettingsChanged: _updateSettings,
      onPickFolder: _pickFolder,
      onRootMissing: () {
        if (mounted) setState(() => _rootMissing = true);
      },
    );
  }

  /// Puts an opened canvas at the front of the Desk's Recent row.
  void _rememberRecent(String path, String? idHex) {
    final root = _settings.canvasFolder;
    if (root == null || idHex == null) return;
    final prefix = root.endsWith(Platform.pathSeparator) ? root : '$root${Platform.pathSeparator}';
    final relative = path.startsWith(prefix)
        ? path.substring(prefix.length)
        : platform.isLinuxCanvasFileSupported
            ? CanvasFolder.relativePathFrom(CanvasFolder.resolveDir(root), path)
            : '';
    if (relative.isEmpty) return;
    final next = _settings.withRecent(RecentCanvas(id: idHex, path: relative));
    unawaited(_updateSettings(next).then((_) {}, onError: (Object error, StackTrace stack) {
      developer.log('Saving the recent list failed', error: error, stackTrace: stack);
    }));
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: _navigatorKey,
      title: 'Canvelis',
      scaffoldMessengerKey: _messenger,
      theme: CanvelisTheme.light(),
      darkTheme: CanvelisTheme.dark(),
      themeMode: switch (_settings.themeChoice) {
        ThemeChoice.system => ThemeMode.system,
        ThemeChoice.light => ThemeMode.light,
        ThemeChoice.dark => ThemeMode.dark,
      },
      builder: (context, child) => AppScaleWrapper(
        scale: _settings.uiScale,
        child: child ?? const SizedBox.shrink(),
      ),
      home: ZoomSwitcher(
        origin: _zoomOrigin,
        zooms: (screen) => screen is CanvasScreen,
        child: _buildHome(),
      ),
    );
  }
}

class SpikeApp extends StatelessWidget {
  const SpikeApp({
    super.key,
    this.autosave,
    this.messenger,
    this.title = 'Canvas',
    this.canvasIdHex,
    this.canvasPath,
  });

  final Autosave? autosave;
  final GlobalKey<ScaffoldMessengerState>? messenger;
  final String title;
  final String? canvasIdHex;
  final String? canvasPath;

  @override
  Widget build(BuildContext context) => MaterialApp(
    scaffoldMessengerKey: messenger,
    theme: CanvelisTheme.light(),
    darkTheme: CanvelisTheme.dark(),
    home: CanvasScreen(
      autosave: autosave,
      title: title,
      canvasIdHex: canvasIdHex,
      canvasPath: canvasPath,
    ),
  );
}

class CanvasScreen extends StatefulWidget {
  const CanvasScreen({
    super.key,
    this.records,
    this.inkLayer = true,
    this.pictures,
    this.autosave,
    this.title = 'Canvas',
    this.canvasIdHex,
    this.canvasPath,
    this.settings,
    this.onBack,
    this.onRename,
    this.onUpdateSettings,
    this.onEnqueueSettings,
    this.onOpenPath,
    this.pickImageFile,
    this.pickExportLocation = pickSaveLocation,
    this.onRegisterQuitFlush,
  });

  final RunRecords? records;
  final bool inkLayer;
  final TilePictures? pictures;
  final Autosave? autosave;
  final String title;
  final String? canvasIdHex;

  /// The open canvas file, which an export must never write over.
  final String? canvasPath;
  final DeviceSettings? settings;
  final VoidCallback? onBack;
  final VoidCallback? onRename;
  final Future<DeviceSettings> Function(DeviceSettings updated)? onUpdateSettings;

  /// Publishes settings immediately and queues disk writes across screens.
  final Future<DeviceSettings> Function(DeviceSettings updated)? onEnqueueSettings;

  /// Opens another canvas by path, from the command bar.
  final Future<void> Function(String path)? onOpenPath;
  final Future<String?> Function()? pickImageFile;
  final PickSaveLocation pickExportLocation;
  final ValueChanged<Future<void> Function()?>? onRegisterQuitFlush;

  @override
  State<CanvasScreen> createState() => _CanvasScreenState();
}

enum _UnsavedLeaveAction { retry, leave }

class _CanvasScreenState extends State<CanvasScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  /// A save on quit gets this long before the app closes without waiting for it.
  static const _quitSaveTimeout = Duration(seconds: 5);

  final _queue = InputQueue();
  late final CanvasInput _input;
  late final _pictures = widget.pictures ?? TilePictures();
  late final RunRecords _records;
  late final InkLayer _ink;
  late final Autosave? _autosave = widget.autosave;
  late DeviceSettings _settings = widget.settings ?? const DeviceSettings();
  final _finishedCutoffs = <int>[];
  ui.Picture? _recording;
  core.FrameOut? _lastFrame;
  bool _firstStroke = true;
  int? _firstStrokePointer;
  late final Ticker _ticker;
  int _nextId = 0;
  bool _inkWanted = false;
  core.Tool _tool = core.Tool.draw;
  bool _handSelected = false;
  bool _handDragging = false;
  bool _styleOpen = false;
  core.Tool? _restyleTool;
  (int?, double) _selectionStyle = (null, 0);
  bool _restyleMerge = false;
  bool _selectModeOpen = false;
  bool _eraserModeOpen = false;
  bool _dockMoreOpen = false;
  bool _addingColor = false;
  Timer? _longPress;
  Offset? _pressAt;
  final _stackKey = GlobalKey();
  final _screenFocus = FocusNode(debugLabel: 'canvas');
  final _floatingLayerKey = GlobalKey<FloatingLayerState>();
  final _layerMenuFocus = FocusScopeNode(debugLabel: 'Embed layer menu');
  FocusNode? _layerMenuAnchorFocus;
  String _embedAnnouncement = '';
  int _embedAnnouncementRevision = 0;
  final _heldPointers = <int>{};
  ({int pointer, Offset origin})? _middleClick;
  int? _middlePanPointer;
  ({int id, String message, String? actionLabel, VoidCallback? onAction, bool progress, Duration? duration})?
      _toast;
  int _nextToastId = 0;
  AddImages? _adding;

  /// The floating embed whose actions show, the one last pressed, and the open Layer menu.
  int? _floatActions;
  int? _floatFocus;
  Rect _areaWithoutInspector = Rect.zero;
  ({int id, Rect anchor})? _layerMenu;

  /// From the last build: the one pinned embed selected alone, and where floating embeds may lie.
  int? _selectedEmbed;
  Rect? _selectedEmbedRect;
  Rect _floatingArea = Rect.zero;
  List<core.FloatingEmbedOut> _lastFloating = const [];
  bool _phone = false;
  int? _quickSelectPointer;
  core.Tool? _quickSelectTool;

  static bool _isSecondaryButton(PointerEvent event) {
    final mask = switch (event.kind) {
      PointerDeviceKind.stylus || PointerDeviceKind.invertedStylus =>
        kSecondaryStylusButton,
      PointerDeviceKind.mouse => kSecondaryMouseButton,
      _ => 0,
    };
    return event.buttons & mask != 0;
  }
  final _bookmarkNameFocus = FocusNode(debugLabel: 'bookmark name');

  /// The open inspector section, or null when it's closed.
  InspectorSection? _inspector;

  /// Quiet mode: chrome fades 150 ms into a stroke and returns when the pen lifts.
  final _quiet = ValueNotifier<bool>(false);
  Timer? _quietTimer;
  int? _quietPointer;
  bool _backHidden = false;
  bool _settingsHidden = false;
  Offset? _lastPointer;
  bool _externalImageTransfer = false;
  final ValueNotifier<Offset?> _cursorPosition = ValueNotifier<Offset?>(null);
  ui.Rect? _selectionBox;

  /// An image is selected: Pen and Highlighter switch tools instead of restyling, as they would
  /// change no ink.
  bool _selectionHasEmbed = false;
  bool _selectionHasInk = false;
  Timer? _brushSaveTimer;
  Future<void> _settingsSaves = Future.value();
  final _toolbar = GlobalKey();
  final _dockKey = GlobalKey();
  final _dockMoreAnchor = GlobalKey();
  final _paletteSurface = GlobalKey();
  Rect? _dockMoreAnchorRect;
  Rect? _dockRect;
  Rect? _nativePaletteBounds;
  double? _canvasTop;
  Size? _viewport;
  Duration? _previousTick;
  int _tickIntervalUs = 0;
  bool _penPopupRequested = false;
  bool _leaving = false;
  ToolPosition? _localToolPosition;
  bool _lockZoom = false;
  bool _lockPan = false;
  bool _minimapExpanded = false;
  core.MinimapSnapshot? _minimapSnap;
  (BigInt, double, double, double)? _minimapSnapKey;
  final Map<int, ui.Image> _assetImages = {};
  final Set<int> _loadingAssets = {};
  core.SpaceKind _spaceKind = core.SpaceKind.infinite;
  bool _infiniteZoom = false;
  int _activePageIndex = 0;
  int _pageCount = 0;
  double _uiScale = defaultUiScale;

  /// Bumps whenever pages, paper or the active page may have changed, so open inspector
  /// sections reread the core.
  int _spaceRevision = 0;
  double? _trackedLastBottomY;
  double? _trackedLastCenterX;
  double _pullOverscrollPx = 0.0;

  void _claimKeyboardFocusAfterFirstFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _screenFocus.requestFocus();
    });
  }

  @override
  void initState() {
    super.initState();
    unawaited(EmbedClipboard.systemAvailable().then((available) {
      if (mounted && available) setState(() => _externalImageTransfer = true);
    }));
    _claimKeyboardFocusAfterFirstFrame();
    core.invalidateTiles();
    final spaceInfo = core.canvasSpaceInfo();
    _syncSpaceFields(spaceInfo);
    _records = widget.records ?? RunRecords();
    _ink = InkLayer(_records.nativeSamples);
    _input = CanvasInput(
      _CanvasInputSink(
        _ink,
        onZoom: () {
          _pullOverscrollPx = 0.0;
        },
        onPan: _handlePanStep,
      ),
      palmRejection: _settings.palmRejection,
      fingerToPan: _settings.fingerToPan,
      lockZoom: _lockZoom,
      lockPan: _lockPan,
      notifyFirstPen: widget.settings != null && !_settings.penPopupShown,
      onFirstPenLift: _onFirstPenLift,
      onPanEnd: _handlePanEnd,
      onPinch: _trackPinchExit,
      onPanCancel: () => _pullOverscrollPx = 0.0,
    );
    core.setTool(tool: _tool);
    core.setSelectMode(mode: _settings.selectMode);
    _pictures.embeds.onChanged = () {
      if (mounted) setState(() {});
    };
    _pictures.overlap = _settings.highlighterOverlap;
    _applyBrushes();
    _applyStrokeFeel();
    if (widget.inkLayer && InkLayer.enabledByDefault) {
      _inkWanted = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _syncInk());
    }
    SchedulerBinding.instance.addTimingsCallback(_records.timings);
    SchedulerBinding.instance.addTimingsCallback(_inkTimings);
    WidgetsBinding.instance.addObserver(this);
    widget.onRegisterQuitFlush?.call(_flushForQuit);
    _ticker = createTicker((elapsed) {
      final previous = _previousTick;
      if (previous != null) {
        _tickIntervalUs = (elapsed - previous).inMicroseconds;
      }
      _previousTick = elapsed;
      setState(() {});
    })..start();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextScale = AppScale.of(context);
    if ((nextScale - _uiScale).abs() >= 1e-4) {
      _uiScale = nextScale;
      _syncInk();
    }
  }

  @override
  void didUpdateWidget(CanvasScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.onRegisterQuitFlush != widget.onRegisterQuitFlush) {
      oldWidget.onRegisterQuitFlush?.call(null);
      widget.onRegisterQuitFlush?.call(_flushForQuit);
    }
    if (widget.settings != null && widget.settings != oldWidget.settings) {
      _settings = widget.settings!.copyWith(
        penColor: _settings.penColor,
        penWidth: _settings.penWidth,
        highlighterColor: _settings.highlighterColor,
        highlighterWidth: _settings.highlighterWidth,
        highlighterOverlap: _settings.highlighterOverlap,
        penSmoothing: _settings.penSmoothing,
        penPrediction: _settings.penPrediction,
        highlighterSmoothing: _settings.highlighterSmoothing,
        highlighterPrediction: _settings.highlighterPrediction,
        penPalette: _settings.penPalette,
        highlighterPalette: _settings.highlighterPalette,
        penSizes: _settings.penSizes,
        highlighterSizes: _settings.highlighterSizes,
        minimapVisible: _settings.minimapVisible,
        floatingPaletteVisible: _settings.floatingPaletteVisible,
        exportFormat: _settings.exportFormat,
        exportRange: _settings.exportRange,
        exportDirectory: _settings.exportDirectory,
      );
      _input.palmRejection = _settings.palmRejection;
      _input.fingerToPan = _settings.fingerToPan;
    }
  }

  double get _activeSmoothing =>
      _tool == core.Tool.highlight ? _settings.highlighterSmoothing : _settings.penSmoothing;

  bool get _activePrediction =>
      _tool == core.Tool.highlight ? _settings.highlighterPrediction : _settings.penPrediction;

  void _applyStrokeFeel() {
    core.setSmoothing(strength: _activeSmoothing);
    core.setPrediction(on_: _activePrediction && !_ink.enabled);
  }

  void _setSmoothing(double value) {
    final clamped = value.clamp(0.0, 1.0);
    final next = _tool == core.Tool.highlight
        ? _settings.copyWith(highlighterSmoothing: clamped)
        : _settings.copyWith(penSmoothing: clamped);
    setState(() => _settings = next);
    _applyStrokeFeel();
    _brushSaveTimer?.cancel();
    _brushSaveTimer = Timer(const Duration(milliseconds: 400), _saveBrushes);
  }

  void _setPrediction(bool value) {
    final next = _tool == core.Tool.highlight
        ? _settings.copyWith(highlighterPrediction: value)
        : _settings.copyWith(penPrediction: value);
    setState(() => _settings = next);
    _applyStrokeFeel();
    unawaited(_ink.setPrediction(_activePrediction));
    _saveBrushes();
  }

  void _applyBrushes() {
    core.setPenStyle(color: _settings.penColor, widthPx: _settings.penWidth);
    core.setHighlighterStyle(color: _settings.highlighterColor, widthPx: _settings.highlighterWidth);
  }

  BrushPresets get _brushPresets =>
      _tool == core.Tool.highlight ? _settings.highlighterPresets : _settings.penPresets;

  int get _brushColor => _tool == core.Tool.highlight ? _settings.highlighterColor : _settings.penColor;

  double get _brushWidth => _tool == core.Tool.highlight ? _settings.highlighterWidth : _settings.penWidth;

  void _setBrush(int color, double width) {
    final next = _tool == core.Tool.highlight
        ? _settings.copyWith(highlighterColor: color, highlighterWidth: width)
        : _settings.copyWith(penColor: color, penWidth: width);
    setState(() => _settings = next);
    _applyBrushes();
    _syncInk();
    _brushSaveTimer?.cancel();
    _brushSaveTimer = Timer(const Duration(milliseconds: 400), _saveBrushes);
  }

  List<int> _palette() =>
      [for (final (_, value) in _brushPresets.colors) value];

  DeviceSettings _withPalette(List<int> palette) => _tool == core.Tool.highlight
      ? _settings.copyWith(highlighterPalette: palette)
      : _settings.copyWith(penPalette: palette);

  void _addColor(int color) {
    final palette = _palette();
    if (!palette.contains(color)) {
      if (palette.length >= BrushPresets.savedColorLimit) return;
      palette.add(color);
    }
    _settings = _withPalette(palette);
    _addingColor = false;
    _setBrush(color, _brushWidth);
    _saveBrushes();
  }

  void _moveColor(int from, int? to) {
    final palette = _palette();
    if (from < 0 || from >= palette.length) return;
    if (to == null) {
      palette.removeAt(from);
    } else {
      if (to < 0 || to >= palette.length) return;
      final color = palette[from];
      palette[from] = palette[to];
      palette[to] = color;
    }
    setState(() => _settings = _withPalette(palette));
    _saveBrushes();
  }

  void _setSizes(List<double> sizes) {
    setState(() => _settings = _tool == core.Tool.highlight
        ? _settings.copyWith(highlighterSizes: sizes)
        : _settings.copyWith(penSizes: sizes));
    _saveBrushes();
  }

  void _moveSize(int from, int? to) {
    final sizes = [..._brushPresets.sizes];
    if (from < 0 || from >= sizes.length) return;
    if (to == null) {
      sizes.removeAt(from);
    } else {
      if (to < 0 || to >= sizes.length) return;
      final size = sizes[from];
      sizes[from] = sizes[to];
      sizes[to] = size;
    }
    _setSizes(sizes);
  }

  void _addSize() {
    final sizes = _brushPresets.sizes;
    if (sizes.length < BrushPresets.savedSizeLimit && !sizes.contains(_brushWidth)) {
      _setSizes([...sizes, _brushWidth]);
    }
  }

  void _setOverlap(HighlighterOverlap overlap) {
    setState(() => _settings = _settings.copyWith(highlighterOverlap: overlap));
    _pictures.overlap = overlap;
    core.invalidateTiles();
    _saveBrushes();
  }

  void _saveBrushes() {
    _brushSaveTimer?.cancel();
    unawaited(_persistSettings(_settings));
  }

  void _onFirstPenLift() {
    if (_penPopupRequested || !mounted) return;
    _penPopupRequested = true;
    final next = _settings.copyWith(penPopupShown: true);
    _settings = next;
    unawaited(_persistSettings(next));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(showPenDetectedDialog(
        context: context,
        initialPalmRejection: _settings.palmRejection,
        initialFingerToPan: _settings.fingerToPan,
        onChanged: ({required bool palmRejection, required bool fingerToPan}) async {
          _input.palmRejection = palmRejection;
          _input.fingerToPan = fingerToPan;
          final updated = _settings.copyWith(
            palmRejection: palmRejection,
            fingerToPan: fingerToPan,
            penPopupShown: true,
          );
          _settings = updated;
          await _persistSettings(updated);
        },
      ));
    });
  }

  Future<void> _persistSettings(DeviceSettings next) {
    final enqueue = widget.onEnqueueSettings;
    final updater = enqueue ?? widget.onUpdateSettings;
    if (updater == null) return Future.value();
    Future<void> write() async {
      try {
        await updater(next);
      } catch (error, stack) {
        developer.log('Persisting canvas settings failed', error: error, stackTrace: stack);
      }
    }
    if (enqueue != null) return write();
    return _settingsSaves = _settingsSaves.then((_) => write());
  }

  Future<void> _handleBack() async {
    final onBack = widget.onBack;
    if (onBack == null || _leaving) return;
    _leaving = true;
    try {
      _drainQueue();
      _ink.clear();
      try {
        await _autosave?.flush();
      } catch (error, stack) {
        developer.log('Saving before leaving canvas failed', error: error, stackTrace: stack);
      }
      if (!mounted) return;
      if (_autosave?.dirty ?? false) {
        final leave = await _confirmLeaveUnsaved();
        if (!mounted || !leave) return;
      }
      if (_brushSaveTimer?.isActive ?? false) _saveBrushes();
      onBack();
    } finally {
      _leaving = false;
    }
  }

  Future<bool> _confirmLeaveUnsaved() async {
    while (mounted && (_autosave?.dirty ?? false)) {
      if (!mounted) return false;
      final action = await showDialog<_UnsavedLeaveAction>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: BrandTokens.of(ctx).surface,
          surfaceTintColor: Colors.transparent,
          title: const Text('Unsaved ink'),
          content: const Text(
            "Your latest changes couldn't be saved. Leaving now will lose them.",
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(_UnsavedLeaveAction.leave),
              style: TextButton.styleFrom(minimumSize: const Size(80, 48)),
              child: const Text('Leave without saving'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(_UnsavedLeaveAction.retry),
              style: FilledButton.styleFrom(
                backgroundColor: BrandTokens.of(ctx).ink,
                minimumSize: const Size(80, 48),
              ),
              child: const Text('Try again'),
            ),
          ],
        ),
      );
      if (action == null) return false;
      if (action == _UnsavedLeaveAction.leave) return true;
      try {
        await _autosave?.flush();
      } catch (error, stack) {
        developer.log('Retrying save before leaving canvas failed', error: error, stackTrace: stack);
      }
    }
    return mounted;
  }

  void _endCanvasGesture() {
    _longPress?.cancel();
    _pressAt = null;
    _drainQueue();
    _ink.clear();
  }

  void _handlePanStep(double dx, double dy) {
    if (_spaceKind != core.SpaceKind.pages || _lockPan) {
      _pullOverscrollPx = 0.0;
      return;
    }
    final viewport = _viewport;
    final prevBottom = _trackedLastBottomY;
    if (viewport == null || prevBottom == null || !prevBottom.isFinite) {
      return;
    }
    final thresholdY = viewport.height - 24.0;
    final nextBottom = prevBottom + dy;
    _trackedLastBottomY = nextBottom;
    if (_trackedLastCenterX != null && _trackedLastCenterX!.isFinite) {
      _trackedLastCenterX = _trackedLastCenterX! + dx;
    }
    if (_input.handPanning) return;
    if (dy < 0 && nextBottom <= thresholdY) {
      final pastDelta = prevBottom > thresholdY ? (thresholdY - nextBottom) : -dy;
      _pullOverscrollPx = (_pullOverscrollPx + pastDelta).clamp(
        0.0,
        PullToAddPageIndicator.triggerThresholdPx * 1.35,
      );
    } else if (dy > 0 && _pullOverscrollPx > 0) {
      _pullOverscrollPx = math.max(0.0, _pullOverscrollPx - dy);
      if (nextBottom > thresholdY + 4.0) {
        _pullOverscrollPx = 0.0;
      }
    }
  }

  void _handlePanEnd() {
    final ready =
        _spaceKind == core.SpaceKind.pages &&
        !_lockPan &&
        _pullOverscrollPx >= PullToAddPageIndicator.triggerThresholdPx;
    _pullOverscrollPx = 0.0;
    if (!ready) return;
    final added = core.addPage(afterActive: false);
    core.jumpToPage(index: added, fitMode: 0);
    _autosave?.edited();
    if (mounted &&
        SchedulerBinding.instance.schedulerPhase != SchedulerPhase.persistentCallbacks) {
      setState(() {});
    }
  }

  void _ensureAssetsDecoded(core.FrameOut frame) {
    final needed = <int>{
      ?frame.infinitePaper?.imageAssetId,
      for (final page in frame.pages) ?page.paper.imageAssetId,
    };
    if (frame.spaceKind == core.SpaceKind.pages) {
      if (core.canvasSpaceInfo().cover.imageAssetId case final coverId?) {
        needed.add(coverId);
      }
    }
    for (final id in needed) {
      if (_assetImages.containsKey(id) || _loadingAssets.contains(id)) continue;
      _loadingAssets.add(id);
      final bytes = core.imageAssetBytes(assetId: id);
      if (bytes == null) {
        _loadingAssets.remove(id);
        continue;
      }
      unawaited(decodeUiImage(bytes).then((img) {
        _loadingAssets.remove(id);
        if (img == null) return;
        if (!mounted) {
          img.dispose();
          return;
        }
        setState(() {
          _assetImages[id]?.dispose();
          _assetImages[id] = img;
        });
      }));
    }
  }

  void _runNavigation(bool Function() action) {
    _endCanvasGesture();
    _pullOverscrollPx = 0.0;
    if (!action()) return;
    _autosave?.edited();
    setState(() {});
  }

  void _handleHome() => _runNavigation(() {
    core.home();
    return true;
  });

  void _handleFitAll() => _runNavigation(() {
    core.fitAll();
    return true;
  });

  void _handleFitPage() => _runNavigation(() {
    if (_spaceKind != core.SpaceKind.pages) return false;
    return core.jumpToPage(index: _activePageIndex, fitMode: 1);
  });

  void _handleFitWidth() => _runNavigation(() {
    if (_spaceKind != core.SpaceKind.pages) return false;
    return core.jumpToPage(index: _activePageIndex, fitMode: 2);
  });

  void _stepPage(int delta) => _runNavigation(() {
    if (_spaceKind != core.SpaceKind.pages || _pageCount <= 1) return false;
    final target = (_activePageIndex + delta).clamp(0, _pageCount - 1);
    if (target == _activePageIndex) return false;
    return core.jumpToPage(index: target, fitMode: 1);
  });

  void _syncSpaceFields(core.CanvasSpaceInfo info) {
    _spaceKind = info.spaceKind;
    _infiniteZoom = info.infiniteZoom;
    _activePageIndex = info.activePageIndex;
    _pageCount = info.pageCount;
    _pictures.pageWidthMm = info.pageWidthMm;
    _pictures.pageHeightMm = info.pageHeightMm;
  }

  void _onSpaceMutated() {
    _pullOverscrollPx = 0.0;
    _bookmarkNames = _readBookmarkNames();
    _autosave?.edited();
    if (mounted) {
      setState(() {
        _spaceRevision++;
        _syncSpaceFields(core.canvasSpaceInfo());
      });
    }
  }

  void _openInspector(InspectorSection section) {
    _closeStyle();
    setState(() => _inspector = section);
  }

  void _closeInspector() {
    if (_inspector == null) return;
    setState(() {
      _inspector = null;
      _layerMenu = null;
    });
  }

  Widget _inspectorBody(InspectorSection section, ToolPosition toolPosition) {
    switch (section) {
      case InspectorSection.paper || InspectorSection.cover:
        return canvasOptionsSection(
          canvasTitle: widget.title,
          assetImages: _assetImages,
          onMutated: _onSpaceMutated,
          revision: _spaceRevision,
          pickImagePath: widget.pickImageFile,
          cover: section == InspectorSection.cover,
        );
      case InspectorSection.pages:
        return pagesSection(
          canvasTitle: widget.title,
          assetImages: _assetImages,
          onMutated: _onSpaceMutated,
          revision: _spaceRevision,
          onOpenCanvasOptions: () => _openInspector(InspectorSection.paper),
        );
      case InspectorSection.view:
        return canvasViewSection(
          toolPosition: toolPosition,
          toolPositionOverride: _toolPositionOverride,
          showInkToggle: InkLayer.supported && !InkLayer.enabledByDefault,
          inkWanted: _inkWanted,
          minimapPosition: _settings.minimapVisible ? _settings.minimapCorner : MinimapPosition.off,
          zoomGaugePosition: _gaugePosition(toolPosition),
          keepHeaderHidden: _settings.keepHeaderHidden,
          lockZoom: _lockZoom,
          lockPan: _lockPan,
          onMinimapPositionChanged: (position) => unawaited(_setMinimapVisible(
            position != MinimapPosition.off,
            corner: position == MinimapPosition.off ? null : position,
          )),
          onZoomGaugePositionChanged: (position) => unawaited(
            _updateCanvasDisplay(_settings.copyWith(zoomGaugePosition: position)),
          ),
          onKeepHeaderHiddenChanged: (hidden) {
            _backHidden = _settingsHidden = false;
            unawaited(_updateCanvasDisplay(_settings.copyWith(keepHeaderHidden: hidden)));
          },
          onLockZoomChanged: _setLockZoom,
          onLockPanChanged: _setLockPan,
          onSelectToolPosition: _setCanvasToolPosition,
          onInkChanged: (value) {
            setState(() => _inkWanted = value);
            _syncInk();
          },
          onExport: _openExport,
          onExportRecords: kReleaseMode ? null : () async {
            try {
              await _records.export();
            } catch (error, stack) {
              developer.log('Record export failed', error: error, stackTrace: stack);
            }
          },
        );
      case InspectorSection.embeds:
        return EmbedsList(
          items: core.listEmbeds(),
          images: _pictures.embeds,
          onGoTo: _goToEmbed,
          onState: _setFloatingState,
          onSwitch: (item) {
            if (item.floating) {
              final shown = frameFloatingRect(item.id);
              if (shown != null) _pinEmbed(item.id, shown);
            } else {
              _floatEmbed(item.id);
            }
          },
          onLayer: (id, anchor) {
            final box = anchor.findRenderObject()! as RenderBox;
            final canvas = _stackKey.currentContext!.findRenderObject()! as RenderBox;
            _toggleLayerMenu(id, box.localToGlobal(Offset.zero, ancestor: canvas) & box.size);
          },
          onDelete: (id) {
            _deleteEmbed(id);
          },
        );
      case InspectorSection.bookmarks:
        return bookmarksSection(
          loadBookmarks: core.bookmarks,
          nameFocus: _bookmarkNameFocus,
          onSaveBookmark: (name) {
            final error = core.saveBookmark(name: name);
            if (error == null) {
              _autosave?.edited();
              if (mounted) setState(() => _bookmarkNames = _readBookmarkNames());
            }
            return error;
          },
          onRenameBookmark: (index, newName) {
            final error = core.renameBookmark(index: index, newName: newName);
            if (error == null) {
              _autosave?.edited();
              if (mounted) setState(() => _bookmarkNames = _readBookmarkNames());
            }
            return error;
          },
          onDeleteBookmark: (index) {
            if (core.deleteBookmark(index: index)) {
              _autosave?.edited();
              if (mounted) setState(() => _bookmarkNames = _readBookmarkNames());
            }
          },
          onJumpBookmark: _jumpBookmark,
        );
    }
  }

  void _openExport() {
    final frame = _lastFrame;
    final viewport = _viewport;
    if (frame == null || viewport == null) return;
    final pages = _spaceKind == core.SpaceKind.pages;
    final export = CanvasExport(
      snapshot: core.exportSnapshot(viewportW: viewport.width, viewportH: viewport.height),
      pages: pages,
      overlap: _settings.highlighterOverlap,
      screenPng: !pages && !core.listEmbeds().any((embed) => !embed.floating)
          ? () => screenPng(_pictures, frame, viewport)
          : null,
    );
    unawaited(showExportSheet(
      context: context,
      viewportWidth: MediaQuery.sizeOf(context).width,
      canvasName: widget.title,
      pages: pages,
      pageCount: pages ? math.max(1, core.canvasSpaceInfo().pageCount) : 1,
      initialChoice: ExportChoice.opening(
        pages: pages,
        remembered: _settings.exportFormat,
        rememberedRange: _settings.exportRange,
      ),
      summary: export.summary,
      start: (choice) => _startExport(export, choice),
      pickLocation: widget.pickExportLocation,
      initialDirectory: _settings.exportDirectory,
      onToast: _showCanvasToast,
      onSavedDirectory: _saveExportDirectory,
    ));
  }

  void _showCanvasToast(String message, {String? actionLabel, VoidCallback? onAction, bool progress = false,
      Duration? duration}) {
    if (!mounted) return;
    setState(() {
      _toast = (
        id: _nextToastId++,
        message: message,
        actionLabel: actionLabel,
        onAction: onAction,
        progress: progress,
        duration: duration,
      );
    });
  }

  /// Add image: picks PNG and JPEG files and adds them pinned at the center of the canvas area.
  Future<void> _addImages() async {
    if (_adding != null) return;
    setState(_clearPopoversState);
    const group = XTypeGroup(label: 'Images', extensions: ['png', 'jpg', 'jpeg']);
    try {
      final files = await openFiles(acceptedTypeGroups: [group]);
      if (files.isEmpty) return;
      await _runImageAdd((add) => add.run([for (final file in files) file.path]));
    } on PlatformException {
      const error = "Canvelis couldn't open the image picker.";
      _showCanvasToast(error);
      if (defaultTargetPlatform == TargetPlatform.linux) _announce(error);
    }
  }

  Future<void> _runImageAdd(
    Future<void> Function(AddImages) run, {
    Offset? at,
  }) async {
    if (!mounted || _adding != null) return;
    late final AddImages add;
    add = AddImages(
      at: at == null ? null : (at.dx, at.dy),
      onMessage: (message) {
        _showCanvasToast(message, duration: const Duration(seconds: 9));
        if (defaultTargetPlatform == TargetPlatform.linux) _announce(message);
      },
      onProgress: (text) {
        if (!identical(_adding, add)) return;
        if (text != null) {
          _showCanvasToast(text, actionLabel: 'Cancel', onAction: add.cancel, progress: true);
        } else if (mounted && (_toast?.progress ?? false)) {
          setState(() => _toast = null);
        }
      },
      onAnnounce: (text) {
        if (identical(_adding, add)) _announce(text);
      },
      onAdded: (ids) {
        if (!mounted) return;
        _activateTool(core.Tool.select);
        core.selectEmbeds(ids: ids);
        _onSpaceMutated();
      },
    );
    _adding = add;
    try {
      await run(add);
    } finally {
      _adding = null;
    }
  }

  void _announce(String text) {
    if (!mounted) return;
    if (defaultTargetPlatform == TargetPlatform.linux) {
      unawaited(_announceOnLinux(text));
    } else {
      _announceThroughFlutter(text);
    }
  }

  Future<void> _announceOnLinux(String text) async {
    if (!await _sendLinuxAnnouncement(text) && mounted) _announceThroughFlutter(text);
  }

  Future<bool> _sendLinuxAnnouncement(String text) async {
    try {
      const channel = MethodChannel('canvelis/accessibility');
      return await channel.invokeMethod<bool>('announce', text) == true;
    } on Exception {
      return false;
    }
  }

  void _announceThroughFlutter(String text) {
    if (defaultTargetPlatform != TargetPlatform.android && MediaQuery.supportsAnnounceOf(context)) {
      unawaited(SemanticsService.sendAnnouncement(View.of(context), text, Directionality.of(context)));
    } else if (_embedAnnouncement != text) {
      _embedAnnouncementRevision++;
      setState(() => _embedAnnouncement = text);
    } else {
      final revision = ++_embedAnnouncementRevision;
      setState(() => _embedAnnouncement = '');
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _embedAnnouncementRevision == revision) {
          setState(() => _embedAnnouncement = text);
        }
      });
    }
  }

  core.EmbedListItem? _embedItem(int id) => core.listEmbeds().where((e) => e.id == id).firstOrNull;

  int? get _keyboardFloatingEmbed {
    final id = _floatFocus;
    if (_floatingLayerKey.currentState?.hasKeyboardFocus == true ||
        (_layerMenuFocus.hasFocus && _layerMenu?.id == id)) {
      return id;
    }
    return null;
  }

  /// The focused floating embed while it is open, else the one pinned embed selected alone.
  int? get _layerTarget {
    final focus = _floatFocus;
    if (focus != null && _embedItem(focus)?.state == core.FloatingState.open) return focus;
    return _selectedEmbed;
  }

  void _goToEmbed(core.EmbedListItem item) {
    if (item.floating) {
      if (item.state != core.FloatingState.open) {
        _setFloatingState(item.id, core.FloatingState.open);
      } else {
        setState(() => _floatFocus = item.id);
        _focusFloatingPicture(item.id);
        _announce('Showing ${item.name}.');
      }
      if (_viewport case final viewport? when viewport.width < 720) _closeInspector();
      return;
    }
    final viewport = _viewport;
    if (viewport == null) return;
    final wide = viewport.width >= 720;
    final area = wide ? _floatingArea : _areaWithoutInspector;
    _runNavigation(() {
      _activateTool(core.Tool.select);
      final shift = area.center - viewport.center(Offset.zero);
      if (!core.goToEmbed(id: item.id, width: area.width, height: area.height, offset: (shift.dx, shift.dy))) {
        final error = "Canvelis couldn't go to ${item.name}.";
        _showCanvasToast(error);
        if (defaultTargetPlatform == TargetPlatform.linux) _announce(error);
        return false;
      }
      _floatFocus = null;
      _floatActions = null;
      _layerMenu = null;
      _screenFocus.requestFocus();
      if (!wide) _closeInspector();
      _showCanvasToast('Showing ${item.name}.', actionLabel: 'Previous view',
        onAction: () => _runNavigation(core.viewBack));
      return true;
    });
  }

  void _focusFloatingPicture(int id) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _floatFocus == id) _floatingLayerKey.currentState?.focusPicture(id);
    });
  }

  void _minimizeOtherPictures(int keep, Iterable<int> open) {
    for (final id in open) {
      if (id != keep) core.setFloatingEmbedState(id: id, state: core.FloatingState.minimized);
    }
  }

  void _setFloatingState(int id, core.FloatingState state) {
    final item = _embedItem(id);
    if (item == null || !core.setFloatingEmbedState(id: id, state: state)) return;
    final opening = state == core.FloatingState.open;
    if (opening && _phone) {
      _minimizeOtherPictures(id, _lastFloating.where((embed) => embed.state == core.FloatingState.open).map((embed) => embed.id));
    }
    setState(() {
      if (opening) {
        _floatFocus = id;
      } else if (_floatFocus == id) {
        _floatFocus = null;
      }
      _floatActions = null;
      _layerMenu = null;
    });
    _autosave?.edited();
    if (opening) _focusFloatingPicture(id);
    if (state == core.FloatingState.closed) {
      _showCanvasToast("Closed ${item.name}. It's still in Embeds.", actionLabel: 'Open',
        onAction: () => _setFloatingState(id, core.FloatingState.open));
    }
    final change = switch (state) {
      core.FloatingState.open => item.state == core.FloatingState.minimized ? 'restored' : 'opened',
      core.FloatingState.minimized => 'minimized',
      core.FloatingState.closed => 'closed',
    };
    _announce('${item.name} $change.');
  }

  void _floatEmbed(int id) {
    final item = _embedItem(id);
    if (item == null || !core.floatEmbed(id: id)) return;
    setState(() {
      _floatFocus = id;
      _floatActions = null;
      _layerMenu = null;
    });
    _closeStyle();
    _autosave?.edited();
    _focusFloatingPicture(id);
    final shown = _selectedEmbedRect;
    final fitted = shown != null && _selectedEmbed == id ? fitFloating(shown, _floatingArea, phone: _phone).rect : shown;
    final moved = shown != null && fitted != null &&
        [fitted.left - shown.left, fitted.top - shown.top, fitted.width - shown.width].any((d) => d.abs() > 0.5);
    _announce('${item.name} is floating on screen.${moved ? ' It was fitted to the screen.' : ''}');
  }

  void _pinEmbed(int id, Rect shown) {
    final item = _embedItem(id);
    if (item == null || !core.pinEmbed(id: id, shown: [shown.left, shown.top, shown.width, shown.height])) return;
    if (_tool == core.Tool.select) core.selectEmbeds(ids: [id]);
    setState(() {
      if (_floatFocus == id) _floatFocus = null;
      _floatActions = null;
      _layerMenu = null;
    });
    _autosave?.edited();
    final page = _embedItem(id)?.pageIndex;
    _announce('${item.name} is pinned to the canvas${page == null ? '' : ', page ${page + 1}'}.');
  }

  void _cloneFloating(int id) {
    final copy = core.cloneEmbed(id: id);
    if (copy == null) return;
    setState(() {
      _floatFocus = copy;
      _floatActions = null;
      _layerMenu = null;
    });
    _autosave?.edited();
    _focusFloatingPicture(copy);
    final item = _embedItem(copy);
    if (item != null) _announce('Cloned ${item.name}. The copy is floating.');
  }

  void _deleteEmbed(int id) {
    final item = _embedItem(id);
    if (item == null || !core.deleteEmbed(id: id)) return;
    setState(() {
      if (_floatFocus == id) _floatFocus = null;
      if (_floatActions == id) _floatActions = null;
      if (_layerMenu?.id == id) _layerMenu = null;
    });
    _autosave?.edited();
    _announce('${item.name} deleted.');
  }

  void _deleteSelection() {
    final name = _selectedEmbed == null ? null : _embedItem(_selectedEmbed!)?.name;
    final before = core.selectionCount();
    _selectionAction(core.deleteSelection);
    if (_selectionHasEmbed && core.selectionCount() < before) {
      _announce(name == null ? 'Selection deleted.' : '$name deleted.');
    }
  }

  void _copyFloating(int id, {required bool cut}) {
    final item = _embedItem(id);
    if (item == null || !core.copyFloatingEmbed(id: id, cut: cut)) return;
    if (_externalImageTransfer) unawaited(EmbedClipboard.system.copied());
    if (cut) {
      setState(() {
        _floatFocus = null;
        _floatActions = null;
        _layerMenu = null;
      });
      _screenFocus.requestFocus();
      _autosave?.edited();
    }
    _announce('${item.name} ${cut ? 'cut' : 'copied'}.');
  }

  void _moveFloating(int id, Rect rect, bool commit) {
    core.moveFloatingEmbed(id: id, rect: [rect.left, rect.top, rect.width, rect.height], commit: commit);
    setState(() {});
    if (commit) _autosave?.edited();
  }

  void _reorderEmbed(int id, core.LayerStep step) {
    if (!core.reorderEmbed(id: id, step: step)) return;
    setState(() {});
    _autosave?.edited();
    final item = _embedItem(id);
    if (item == null) return;
    final moved = switch (step) {
      core.LayerStep.up => 'moved up',
      core.LayerStep.down => 'moved down',
      core.LayerStep.top => 'moved to top',
      core.LayerStep.bottom => 'moved to bottom',
    };
    _announce('${item.name} $moved: ${layerPlace(item.layerIndex, item.layerCount)}.');
  }

  /// Why an embed has nothing to order against, or null when it has.
  String? _layerNote(core.EmbedListItem item) {
    if (!item.floating) {
      if (item.layerCount > 1) return null;
      return 'Add or clone another image on this ${_spaceKind == core.SpaceKind.pages ? 'page' : 'canvas'} '
          'to change the order.';
    }
    if (_phone) return 'Only one floating image can be open on a phone.';
    if (item.state != core.FloatingState.open) return 'Open this image to change its layer.';
    return item.layerCount > 1 ? null : 'Float or clone another image to change the order.';
  }

  String _keyText(KeyboardShortcut shortcut) {
    final keys = AppShortcuts.effective(shortcut, _settings.shortcutOverrides).keys;
    return keys.isEmpty ? '' : AppShortcuts.capNames(keys.first).join('+');
  }

  void _toggleLayerMenu(int id, Rect anchor) {
    if (_layerMenu?.id == id) {
      _dismissLayerMenu();
      return;
    }
    _layerMenuAnchorFocus = FocusManager.instance.primaryFocus;
    setState(() => _layerMenu = (id: id, anchor: anchor));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _layerMenu?.id == id) _layerMenuFocus.requestFocus();
    });
  }

  void _dismissLayerMenu() {
    setState(() => _layerMenu = null);
    final anchor = _layerMenuAnchorFocus;
    _layerMenuAnchorFocus = null;
    if (_layerMenuFocus.hasFocus && anchor?.context != null) anchor!.requestFocus();
  }

  void _saveExportDirectory(String directory) {
    if (!mounted || directory.isEmpty || _settings.exportDirectory == directory) return;
    final next = _settings.copyWith(exportDirectory: directory);
    setState(() => _settings = next);
    unawaited(_persistSettings(next));
  }

  /// Takes the canvas content for [choice] now and remembers the choice for next time.
  ExportJob _startExport(CanvasExport export, ExportChoice choice) {
    _settings = _settings.copyWith(exportFormat: choice.format, exportRange: choice.range);
    unawaited(_persistSettings(_settings));
    return ExportJob(choice.format, choice.suggestedName(widget.title), export.bytes(choice),
      openCanvasPath: widget.canvasPath);
  }

  void _setPaperPattern(core.PaperPattern pattern) {
    final pages = _spaceKind == core.SpaceKind.pages;
    final info = core.canvasSpaceInfo();
    final current = pages && info.pageCount > 0
        ? core.listPages()[info.activePageIndex.clamp(0, info.pageCount - 1)].paper
        : info.defaultPaper;
    final next = paperWithPattern(current, pattern);
    final error = core.setPaper(spec: next, allPages: !pages);
    if (error == null) {
      _onSpaceMutated();
    } else {
      _showCanvasToast(error);
    }
  }

  /// Float on screen for the one selected image, Pin to canvas for the focused floating one, and the
  /// layer steps that can move the image the Layer keys act on.
  List<CommandItem> _embedCommands() {
    final selected = _selectedEmbed;
    final focus = _floatFocus;
    final floating = focus == null ? null : _embedItem(focus);
    final target = _layerTarget;
    final item = target == null ? null : _embedItem(target);
    final shown = floating == null || floating.state != core.FloatingState.open
        ? null
        : frameFloatingRect(floating.id);
    return [
      if (selected != null)
        CommandItem(kind: CommandKind.command, label: 'Float on screen', detail: 'selected picture',
          keywords: const ['image', 'picture', 'embed'], run: () => _floatEmbed(selected)),
      if (floating != null && shown != null)
        CommandItem(kind: CommandKind.command, label: 'Pin to canvas', detail: floating.name,
          keywords: const ['image', 'picture', 'embed'], run: () => _pinEmbed(floating.id, shown)),
      if (item != null && _layerNote(item) == null)
        for (final (step, label, shortcut, enabled) in [
          (core.LayerStep.top, 'Move to top', AppShortcuts.layerTop, item.layerIndex > 0),
          (core.LayerStep.up, 'Move up', AppShortcuts.layerUp, item.layerIndex > 0),
          (core.LayerStep.down, 'Move down', AppShortcuts.layerDown, item.layerIndex < item.layerCount - 1),
          (core.LayerStep.bottom, 'Move to bottom', AppShortcuts.layerBottom, item.layerIndex < item.layerCount - 1),
        ])
          if (enabled)
            CommandItem(kind: CommandKind.command, label: label, detail: '${item.name} · ${_keyText(shortcut)}',
              keywords: const ['layer', 'order', 'image'], run: () => _reorderEmbed(item.id, step)),
    ];
  }

  /// The rectangle a floating embed shows now, fitted to the area of the last build.
  Rect? frameFloatingRect(int id) {
    final embed = _lastFloating.where((e) => e.id == id).firstOrNull;
    return embed == null ? null : fitFloating(floatingRectOf(embed), _floatingArea, phone: _phone).rect;
  }

  void _openCommandBar() {
    _closeStyle();
    final pages = _spaceKind == core.SpaceKind.pages;
    final folder = _settings.canvasFolder;
    final open = widget.onOpenPath;
    unawaited(showCommandBar(
      context: context,
      items: [
        for (final (i, b) in core.bookmarks().indexed)
          CommandItem(kind: CommandKind.bookmark, label: b.name, detail: b.zoomLabel, run: () => _jumpBookmark(i)),
        for (final (pattern, label) in const [
          (core.PaperPattern.blank, 'Blank'),
          (core.PaperPattern.lined, 'Lined'),
          (core.PaperPattern.grid, 'Grid'),
          (core.PaperPattern.dotted, 'Dotted'),
          (core.PaperPattern.cornell, 'Cornell'),
          (core.PaperPattern.music, 'Music'),
        ])
          CommandItem(kind: CommandKind.command, label: 'Paper: $label', keywords: [label, 'paper', 'style'],
            run: () => _setPaperPattern(pattern)),
        CommandItem(kind: CommandKind.command, label: 'Embeds', keywords: const ['images', 'pictures'],
          run: () => _openInspector(InspectorSection.embeds)),
        CommandItem(kind: CommandKind.command, label: 'Add image', keywords: const ['picture', 'photo', 'embed'],
          run: () => unawaited(_addImages())),
        ..._embedCommands(),
        CommandItem(kind: CommandKind.command, label: 'Fit everything', keywords: const ['fit', 'all'], run: _handleFitAll),
        if (pages) ...[
          CommandItem(kind: CommandKind.command, label: 'Fit page', keywords: const ['fit'], run: _handleFitPage),
          CommandItem(kind: CommandKind.command, label: 'Fit width', keywords: const ['fit'], run: _handleFitWidth),
          CommandItem(kind: CommandKind.command, label: 'Add page', keywords: const ['page', 'new'], run: () {
            final added = core.addPage(afterActive: false);
            core.jumpToPage(index: added, fitMode: 0);
            _onSpaceMutated();
          }),
        ],
        CommandItem(kind: CommandKind.command, label: 'Previous view', keywords: const ['back'], run: _handleViewBack),
        CommandItem(kind: CommandKind.command, label: 'Home', keywords: const ['reset'], run: _handleHome),
        CommandItem(kind: CommandKind.command, label: 'Add bookmark', keywords: const ['flag', 'bookmark'], run: _addBookmark),
        CommandItem(kind: CommandKind.command, label: 'Toggle minimap', keywords: const ['minimap', 'map'],
          run: () => unawaited(_setMinimapVisible(!_settings.minimapVisible))),
        CommandItem(kind: CommandKind.command, label: 'Lock zoom', keywords: const ['lock'], run: () => _setLockZoom(!_lockZoom)),
        CommandItem(kind: CommandKind.command, label: 'Lock pan', keywords: const ['lock'], run: () => _setLockPan(!_lockPan)),
        CommandItem(kind: CommandKind.command, label: 'Canvas settings', keywords: const ['inspector', 'options'],
          run: () => _openInspector(InspectorSection.paper)),
      ],
      search: folder == null || open == null
          ? null
          : (query) async {
              final matches = await CanvasFolder.search(folder, folder, query, searchAll: true);
              return [
                for (final m in matches.where((m) => !m.isFolder))
                  CommandItem(
                    kind: CommandKind.canvas,
                    label: CanvasFolder.stripCanvasExtension(m.name),
                    detail: m.relativeParent.isEmpty ? null : m.relativeParent,
                    run: () {
                      if (_brushSaveTimer?.isActive ?? false) _saveBrushes();
                      unawaited(open(m.path));
                    },
                  ),
              ];
            },
    ));
  }

  void _openPagesPanel() => _openInspector(InspectorSection.pages);

  void _handleViewBack() => _runNavigation(core.viewBack);

  void _jumpBookmark(int index) => _runNavigation(() => core.jumpToBookmark(index: index));

  void _addBookmark() => _showBookmarks(focusName: true);

  void _showBookmarks({bool focusName = false}) {
    _openInspector(InspectorSection.bookmarks);
    if (focusName) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _inspector == InspectorSection.bookmarks) {
          _bookmarkNameFocus.requestFocus();
        }
      });
    }
  }

  void _zoomFromMenu(double factor) {
    if (!_lockZoom) _runNavigation(() => core.zoomStep(factor: factor));
  }

  void _zoomFromGauge(double log10, {required bool recordHistory}) {
    if (!_lockZoom) {
      _runNavigation(() => core.setZoomLog10(targetLog10: log10, keepHistory: recordHistory));
    }
  }

  ZoomGaugePosition _gaugePosition(ToolPosition toolbar) =>
      (_settings.zoomGaugePosition ?? (Directionality.of(context) == TextDirection.rtl
          ? ZoomGaugePosition.left : ZoomGaugePosition.right)).availableWith(toolbar);

  Future<void> _updateCanvasDisplay(DeviceSettings next) async {
    setState(() => _settings = next);
    await _persistSettings(next);
  }

  Future<void> _setMinimapVisible(bool visible, {MinimapPosition? corner}) async {
    final next = _settings.copyWith(minimapVisible: visible, minimapCorner: corner);
    setState(() {
      _settings = next;
      if (!visible) {
        _minimapExpanded = false;
        _minimapSnap = null;
        _minimapSnapKey = null;
      }
    });
    await _persistSettings(next);
  }

  void _setLockZoom(bool locked) {
    _input.lockZoom = locked;
    setState(() => _lockZoom = locked);
  }

  void _setLockPan(bool locked) {
    _input.lockPan = locked;
    if (locked) _pullOverscrollPx = 0.0;
    setState(() => _lockPan = locked);
  }

  void _unlockView() {
    _input.lockZoom = false;
    _input.lockPan = false;
    setState(() {
      _lockZoom = false;
      _lockPan = false;
    });
  }

  void _beginMinimap(double aspect) {
    _endCanvasGesture();
    _pullOverscrollPx = 0.0;
    _closeStyle();
    core.minimapBeginNavigation(aspect: aspect);
  }

  void _jumpMinimapNormalized(double nx, double ny) {
    core.minimapJumpNormalized(nx: nx, ny: ny);
    _autosave?.edited();
    setState(() {});
  }

  void _endMinimap() {
    core.minimapEndNavigation();
    if (mounted) setState(() {});
  }

  ToolPosition _effectiveToolPosition(double viewportWidth) {
    if (_localToolPosition != null) return _localToolPosition!;
    return _settings.effectivePosition(
      canvasIdHex: widget.canvasIdHex,
      width: viewportWidth,
    );
  }

  ToolPosition? get _toolPositionOverride => widget.canvasIdHex == null
      ? _localToolPosition
      : _settings.perCanvasPositions[widget.canvasIdHex];

  Future<void> _setCanvasToolPosition(ToolPosition? pos) async {
    final idHex = widget.canvasIdHex;
    if (idHex == null) {
      setState(() => _localToolPosition = pos);
      return;
    }
    final nextMap = Map<String, ToolPosition>.from(_settings.perCanvasPositions);
    if (pos == null) {
      nextMap.remove(idHex);
    } else {
      nextMap[idHex] = pos;
    }
    final next = _settings.copyWith(perCanvasPositions: nextMap);
    setState(() => _settings = next);
    await _persistSettings(next);
  }

  bool get _nativeInkDrawsBrush => !_handSelected && _tool == core.Tool.draw &&
      (_uiScale - defaultUiScale).abs() < 1e-4 &&
      _settings.penColor == DrawingPresets.pen.defaultColor &&
      _settings.penWidth == DrawingPresets.pen.defaultWidth;

  Future<void> _syncInk() async {
    if (!mounted) return;
    final enabled = _inkWanted && _nativeInkDrawsBrush;
    if (enabled != _ink.enabled) {
      await _ink.setEnabled(enabled);
      await _ink.setPrediction(_activePrediction);
    }
    core.setPrediction(on_: _activePrediction && !_ink.enabled);
    if (mounted) setState(() {});
  }

  void _clearPopoversState() {
    _styleOpen = _selectModeOpen = _eraserModeOpen = _dockMoreOpen = _addingColor = false;
    _dockMoreAnchorRect = null;
    _dockRect = null;
  }

  /// A tap on the drawing tool already in use opens or closes its color and size controls.
  void _selectTool(core.Tool tool) {
    final brush = tool == core.Tool.draw || tool == core.Tool.highlight;
    if (brush && _selectionHasInk && core.selectionCount() > 0) {
      setState(() {
        _restyleTool = _restyleTool == tool ? null : tool;
        _restyleMerge = false;
        _selectionStyle = (null, tool == core.Tool.highlight ? _settings.highlighterWidth : _settings.penWidth);
        _clearPopoversState();
      });
      return;
    }
    if (!_handSelected && tool == _tool && (brush || tool == core.Tool.select || _isEraser(tool))) {
      setState(() {
        _dockMoreOpen = false;
        _dockMoreAnchorRect = null;
        _dockRect = null;
        if (brush) {
          _styleOpen = !_styleOpen;
          _addingColor = false;
        } else if (tool == core.Tool.select) {
          _selectModeOpen = !_selectModeOpen;
        } else {
          _eraserModeOpen = !_eraserModeOpen;
        }
      });
      return;
    }
    _activateTool(tool);
  }

  void _openToolMenu(core.Tool tool) {
    if (tool != core.Tool.draw && tool != core.Tool.highlight) return;
    if (_selectionHasInk && core.selectionCount() > 0) {
      setState(() {
        _restyleTool = tool;
        _restyleMerge = false;
        _selectionStyle = (null, tool == core.Tool.highlight ? _settings.highlighterWidth : _settings.penWidth);
        _clearPopoversState();
      });
      return;
    }
    if (_handSelected || _tool != tool) _activateTool(tool);
    setState(() {
      _clearPopoversState();
      _styleOpen = true;
    });
  }

  void _selectHand() {
    if (!_handSelected) _activateTool(null);
  }

  void _activateTool(core.Tool? tool) {
    _longPress?.cancel();
    _pressAt = null;
    _drainQueue(keepPenContact: true);
    _endQuiet();
    _exitOverscrollPx = 0;
    _firstStrokePointer = null;
    _quickSelectPointer = null;
    if (tool == null) {
      core.clearSelection();
    } else {
      core.setTool(tool: tool);
    }
    setState(() {
      _handSelected = tool == null;
      _handDragging = false;
      if (tool != null) _tool = tool;
      _clearPopoversState();
      _restyleTool = null;
      _quickSelectTool = null;
    });
    _applyStrokeFeel();
    _syncInk();
  }

  /// A tool key switches to that tool, but leaves a focused text field alone so typing keeps its
  /// letters, and never toggles the controls of the tool already in use.
  void _shortcutTool(core.Tool tool) {
    final typing = FocusManager.instance.primaryFocus?.context?.findAncestorStateOfType<EditableTextState>() != null;
    if (typing || (!_handSelected && _tool == tool)) return;
    _activateTool(tool);
  }

  void _toggleDockMore() {
    final open = !_dockMoreOpen;
    final button = open ? _rectInStack(_dockMoreAnchor) : null;
    final dock = open ? _rectInStack(_dockKey) : null;
    setState(() {
      _clearPopoversState();
      _dockMoreOpen = open;
      _dockMoreAnchorRect = button;
      _dockRect = dock;
      _restyleTool = null;
    });
  }

  Future<void> _setFloatingPaletteVisible(bool visible) async {
    if (visible == _settings.floatingPaletteVisible) return;
    final next = _settings.copyWith(floatingPaletteVisible: visible);
    setState(() => _settings = next);
    await _persistSettings(next);
  }

  void _closeStyle() {
    if (_styleOpen || _selectModeOpen || _eraserModeOpen || _dockMoreOpen || _restyleTool != null) {
      setState(() {
        _clearPopoversState();
        _restyleTool = null;
      });
    }
  }

  void _undo() {
    if (!core.canUndo()) return;
    _pullOverscrollPx = 0.0;
    setState(() {
      core.undo();
      _spaceRevision++;
      _bookmarkNames = _readBookmarkNames();
    });
    _closeStyle();
    _autosave?.edited();
  }

  void _redo() {
    if (!core.canRedo()) return;
    _pullOverscrollPx = 0.0;
    setState(() {
      core.redo();
      _spaceRevision++;
      _bookmarkNames = _readBookmarkNames();
    });
    _closeStyle();
    _autosave?.edited();
  }

  static bool _isEraser(core.Tool tool) => tool == core.Tool.erasePart || tool == core.Tool.eraseStroke;

  void _setEraserMode(EraserMode mode) {
    _activateTool(mode.tool);
    final next = _settings.copyWith(eraserMode: mode);
    setState(() => _settings = next);
    unawaited(_persistSettings(next));
  }

  void _setSelectMode(core.SelectMode mode) {
    core.setSelectMode(mode: mode);
    final next = _settings.copyWith(selectMode: mode);
    setState(() {
      _settings = next;
      _selectModeOpen = false;
    });
    unawaited(_persistSettings(next));
  }

  void _restyle({int? color, double? width}) {
    core.restyleSelection(highlighter: _restyleTool == core.Tool.highlight, color: color, widthPx: width,
      merge: _restyleMerge);
    _restyleMerge = true;
    setState(() => _selectionStyle = (color ?? _selectionStyle.$1, width ?? _selectionStyle.$2));
    _autosave?.edited();
  }

  void _selectionAction(void Function() action) {
    if (core.selectionCount() == 0) return;
    setState(action);
    _closeStyle();
    _autosave?.edited();
  }

  void _cloneSelection() {
    final before = _selectionHasEmbed ? core.listEmbeds().length : null;
    _selectionAction(core.cloneSelection);
    if (before != null && core.listEmbeds().length > before) _announce('Selection cloned.');
  }

  void _copySelection() {
    if (core.selectionCount() == 0) return;
    if (!core.copySelection()) return;
    if (_externalImageTransfer) unawaited(EmbedClipboard.system.copied());
    if (_selectionHasEmbed) _announce('Selection copied.');
  }

  void _cutSelection() {
    final selected = core.selectionCount();
    _selectionAction(core.cutSelection);
    if (core.selectionCount() < selected) {
      if (_externalImageTransfer) unawaited(EmbedClipboard.system.copied());
      if (_selectionHasEmbed) _announce('Selection cut.');
    }
  }

  Future<void> _paste([Offset? at]) async {
    final pointer = _lastPointer;
    final point = at ?? (pointer != null && _floatingArea.contains(pointer) ? pointer : null)
        ?? (_viewport ?? Size.zero).center(Offset.zero);
    if (!_externalImageTransfer) {
      _pasteInternal(point);
      return;
    }
    await _runImageAdd((add) => add.runTransfer(() async {
      final images = await EmbedClipboard.system.readPaste(internal: core.canPaste());
      if (images == null && mounted && !add.cancelled) _pasteInternal(point);
      return images ?? [];
    }), at: point);
  }

  Future<void> _dropImages(Offset point, Future<List<ImageInput>> Function() read) async {
    Future<List<ImageInput>>? reading;
    unawaited(_runImageAdd((add) => add.runTransfer(() => reading = read()), at: point));
    await reading;
  }

  void _pasteInternal(Offset point) {
    if (!core.canPaste()) return;
    if (_handSelected || _tool != core.Tool.select) _selectTool(core.Tool.select);
    final before = core.listEmbeds().length;
    setState(() {
      _floatFocus = null;
      _floatActions = null;
      _layerMenu = null;
      core.paste(x: point.dx, y: point.dy);
    });
    final pasted = core.listEmbeds().length - before;
    if (pasted > 0) _announce('Pasted $pasted ${pasted == 1 ? 'image' : 'images'}.');
    _screenFocus.requestFocus();
    _closeStyle();
    _autosave?.edited();
  }

  void _startLongPress(PointerDownEvent event) {
    _longPress?.cancel();
    _pressAt = null;
    final at = event.localPosition;
    final box = _selectionBox;
    final onSelection = box != null && (box.inflate(24).contains(at) || Rect.fromCenter(
      center: box.topCenter.translate(0, -selectionRotateHandle), width: 48, height: 48).contains(at));
    if (_handSelected || _tool != core.Tool.select || onSelection ||
        event.buttons & kMiddleMouseButton != 0 ||
        (!_externalImageTransfer && !core.canPaste())) {
      return;
    }
    if (event.kind == PointerDeviceKind.touch && _input.gestureFor(InputSample(
      id: 0, kind: InputKind.down, pointer: event.pointer, device: InputDevice.touch,
      x: at.dx, y: at.dy, timeUs: event.timeStamp.inMicroseconds)) != 'draw') {
      return;
    }
    _pressAt = at;
    late final Timer press;
    press = Timer(const Duration(milliseconds: 500), () async {
      final internal = core.canPaste();
      if (!internal && (!_externalImageTransfer ||
          !await EmbedClipboard.system.canPaste(internal: internal))) {
        return;
      }
      if (!mounted || _longPress != press || _pressAt == null ||
          _handSelected || _tool != core.Tool.select || ModalRoute.of(context)?.isCurrent == false) {
        return;
      }
      _cancelInput();
      final box = _stackKey.currentContext!.findRenderObject()! as RenderBox;
      final overlay = Navigator.of(context).overlay!.context.findRenderObject()! as RenderBox;
      final anchor = box.localToGlobal(at, ancestor: overlay);
      final paste = await showMenu<bool>(
        context: context,
        position: RelativeRect.fromSize(anchor & Size.zero, overlay.size),
        popUpAnimationStyle: AnimationStyle.noAnimation,
        items: const [
          PopupMenuItem(value: true, height: 48, child: Row(children: [
            Icon(Icons.content_paste), SizedBox(width: 12), Text('Paste'),
          ])),
        ],
      );
      if (paste == true && mounted) await _paste(at);
    });
    _longPress = press;
  }

  void _trackLongPress(PointerEvent event) {
    final at = _pressAt;
    if (at != null && (event is! PointerMoveEvent || (event.localPosition - at).distance >= 8)) {
      _longPress?.cancel();
      _pressAt = null;
    }
  }

  /// Ends the right press itself. The Select tool stays with the selection it made, and
  /// [_maybeRestoreQuickSelectTool] brings the interrupted tool back once nothing is selected.
  void _finishQuickSelect() {
    _quickSelectPointer = null;
  }

  /// A right-press selection keeps the Select tool for as long as something is selected; when the
  /// selection goes away, the tool the right press interrupted returns on its own. Picking a tool
  /// yourself cancels that return.
  void _maybeRestoreQuickSelectTool() {
    if (_quickSelectTool == null || _quickSelectPointer != null || core.selectionCount() > 0) return;
    final tool = _quickSelectTool!;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _quickSelectTool != tool || _quickSelectPointer != null ||
          _heldPointers.isNotEmpty || core.selectionCount() > 0) {
        return;
      }
      _activateTool(tool);
    });
  }

  /// Recomputed on every build, so a change on the Keyboard page reaches the canvas on the next
  /// rebuild; caching this map again would freeze the user's own keys in place.
  Map<ShortcutActivator, VoidCallback> get _shortcuts {
    Iterable<SingleActivator> keysOf(KeyboardShortcut shortcut) =>
      AppShortcuts.effective(shortcut, _settings.shortcutOverrides).keys;
    return {
      for (final key in keysOf(AppShortcuts.delete)) key: () {
        if (_keyboardFloatingEmbed case final id?) {
          _deleteEmbed(id);
        } else {
          _deleteSelection();
        }
      },
      for (final key in keysOf(AppShortcuts.closeOrClear)) key: () {
        if (_layerMenu != null) {
          _dismissLayerMenu();
        } else if (_floatActions case final id?) {
          setState(() => _floatActions = null);
          if (_keyboardFloatingEmbed == id) _floatingLayerKey.currentState?.focusPicture(id);
          _announce('Actions hidden.');
        } else if (_keyboardFloatingEmbed != null) {
          setState(() => _floatFocus = null);
          _screenFocus.requestFocus();
        } else if (_styleOpen || _selectModeOpen || _eraserModeOpen || _dockMoreOpen || _restyleTool != null) {
          _closeStyle();
        } else if (_selectionHasEmbed && core.selectionCount() > 0) {
          setState(core.clearSelection);
        } else if (_inspector != null) {
          _closeInspector();
        } else if (_minimapExpanded) {
          setState(() => _minimapExpanded = false);
        } else {
          setState(core.clearSelection);
        }
      },
      for (final key in keysOf(AppShortcuts.previousView)) key: _handleViewBack,
      for (final key in keysOf(AppShortcuts.fitAll)) key: _handleFitAll,
      for (final key in keysOf(AppShortcuts.previousPage)) key: () => _stepPage(-1),
      for (final key in keysOf(AppShortcuts.nextPage)) key: () => _stepPage(1),
      for (final key in keysOf(AppShortcuts.undo)) key: _undo,
      for (final key in keysOf(AppShortcuts.redo)) key: _redo,
      for (final key in keysOf(AppShortcuts.pen)) key: () => _shortcutTool(core.Tool.draw),
      for (final key in keysOf(AppShortcuts.eraser)) key: () => _shortcutTool(_settings.eraserMode.tool),
      for (final key in keysOf(AppShortcuts.select)) key: () => _shortcutTool(core.Tool.select),
      for (final key in keysOf(AppShortcuts.commandBar)) key: _openCommandBar,
      for (final key in keysOf(AppShortcuts.copy)) key: () {
        if (_keyboardFloatingEmbed case final id?) {
          _copyFloating(id, cut: false);
        } else {
          _copySelection();
        }
      },
      for (final key in keysOf(AppShortcuts.cut)) key: () {
        if (_keyboardFloatingEmbed case final id?) {
          _copyFloating(id, cut: true);
        } else {
          _cutSelection();
        }
      },
      for (final key in keysOf(AppShortcuts.duplicate)) key: () {
        if (_keyboardFloatingEmbed case final id?) {
          _cloneFloating(id);
        } else {
          _selectionAction(core.cloneSelection);
        }
      },
      for (final key in keysOf(AppShortcuts.paste)) key: () => unawaited(_paste()),
      for (final (shortcut, step) in [
        (AppShortcuts.layerUp, core.LayerStep.up),
        (AppShortcuts.layerDown, core.LayerStep.down),
        (AppShortcuts.layerTop, core.LayerStep.top),
        (AppShortcuts.layerBottom, core.LayerStep.bottom),
      ])
        for (final key in keysOf(shortcut))
          key: () {
            if ((_keyboardFloatingEmbed ?? _selectedEmbed) case final id?) _reorderEmbed(id, step);
          },
      for (final (shortcut, scale) in [(AppShortcuts.nudge, 1.0), (AppShortcuts.nudgeFar, 10.0)])
        for (final (i, key) in keysOf(shortcut).indexed)
          key: () {
            final step = AppShortcuts.stepFor(i) * scale;
            if (_keyboardFloatingEmbed case final id?) {
              _floatingLayerKey.currentState?.step(id, move: step);
            } else {
              _selectionAction(() => core.nudgeSelection(dx: step.dx, dy: step.dy));
            }
          },
      for (final (shortcut, scale) in [(AppShortcuts.resize, 1.0), (AppShortcuts.resizeFar, 10.0)])
        for (final (i, key) in keysOf(shortcut).indexed)
          key: () {
            final step = i.isEven ? -scale : scale;
            if (_keyboardFloatingEmbed case final id?) {
              _floatingLayerKey.currentState?.step(id, resize: step);
            } else {
              _selectionAction(() => core.resizeSelectionStep(px: step));
            }
          },
    };
  }

  /// The dock and the open style controls; a press anywhere else closes the controls and still
  /// reaches whatever was pressed, so a stroke started on the canvas is drawn. Presses inside a
  /// menu or dialog opened on top, such as the overlap dropdown's list, do not close them.
  Widget _styleRegion(Widget child) =>
      TapRegion(groupId: #drawingStyle, onTapOutside: (_) {
        if (ModalRoute.of(context)?.isCurrent ?? true) _closeStyle();
      }, child: child);

  void _measureNativePalette() {
    if (!mounted || !InkLayer.supported) return;
    final box = _paletteSurface.currentContext?.findRenderObject() as RenderBox?;
    final bounds = _ink.enabled && box != null && box.hasSize
        ? Rect.fromPoints(
            box.localToGlobal(Offset.zero),
            box.localToGlobal(box.size.bottomRight(Offset.zero)),
          )
        : null;
    if (bounds == _nativePaletteBounds) return;
    _nativePaletteBounds = bounds;
    unawaited(_ink.setPaletteBounds(bounds));
  }

  Rect? _rectInStack(GlobalKey key) {
    final box = key.currentContext?.findRenderObject() as RenderBox?;
    final stackBox = _stackKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || stackBox == null || !box.hasSize || !stackBox.hasSize) return null;
    return box.localToGlobal(Offset.zero, ancestor: stackBox) & box.size;
  }

  void _measureDockMoreAnchor() {
    if (!mounted || !_dockMoreOpen) return;
    final button = _rectInStack(_dockMoreAnchor);
    final dock = _rectInStack(_dockKey);
    if (button != _dockMoreAnchorRect || dock != _dockRect) {
      setState(() {
        _dockMoreAnchorRect = button;
        _dockRect = dock;
      });
    }
  }

  void _measureToolbar() {
    final box = _toolbar.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final top = box.localToGlobal(Offset(0, box.size.height)).dy;
    if (top == _canvasTop) return;
    _canvasTop = top;
    _ink.setCanvasTop(top);
  }

  void _enqueue(PointerEvent event, InputKind kind, int arrivalUs) {
    final device = switch (event.kind) {
      PointerDeviceKind.touch => InputDevice.touch,
      PointerDeviceKind.stylus || PointerDeviceKind.invertedStylus => InputDevice.pen,
      _ => InputDevice.mouse,
    };
    final id = _nextId++;
    final middleButton = device == InputDevice.mouse && event.buttons & kMiddleMouseButton != 0;
    _records.input(common: _records.metadata(
      refreshHz: View.of(context).display.refreshRate, prediction: _activePrediction,
      inkLayer: _ink.enabled),
      id: id, inputType: switch (device) {
        InputDevice.touch => 'finger', InputDevice.pen => 'pen',
        InputDevice.mouse => 'mouse',
      }, arrivalUs: arrivalUs, osEventUs: event.timeStamp.inMicroseconds,
      phase: kind.name, pointer: event.pointer,
      x: event.localPosition.dx, y: event.localPosition.dy);
    _queue.add(InputSample(
      id: id, kind: kind, pointer: event.pointer, device: device,
      x: event.localPosition.dx, y: event.localPosition.dy,
      pressure: penPressure(device, event.pressure, event.pressureMin, event.pressureMax),
      timeUs: event.timeStamp.inMicroseconds,
      middleButton: middleButton,
      handPan: _handSelected && !middleButton,
      scrollDy: event is PointerScrollEvent ? event.scrollDelta.dy : 0,
    ));
  }

  void _inkTimings(List<ui.FrameTiming> timings) {
    for (final timing in timings) {
      final start = timing.timestampInMicroseconds(ui.FramePhase.buildStart);
      final end = timing.timestampInMicroseconds(ui.FramePhase.buildFinish);
      final finished = _finishedCutoffs.any((cutoff) => start <= cutoff && cutoff <= end);
      _finishedCutoffs.removeWhere((cutoff) => start <= cutoff && cutoff <= end);
      if (finished) _ink.clear();
    }
  }

  void _consume(List<InputSample> samples) {
    for (final sample in samples) {
      _input.consume(sample);
    }
  }

  /// Ends any live gesture and applies the queued edits now, instead of at the next frame.
  /// Drained input marks the autosave dirty, so a following flush persists it.
  void _drainQueue({bool keepPenContact = false}) {
    _middleClick = null;
    _middlePanPointer = null;
    final samples = _queue.takeCutoff();
    _consume(samples);
    if (keepPenContact) {
      _input.finishGesture();
    } else {
      _input.consume(InputSample(id: _nextId++, kind: InputKind.finish));
    }
    if (samples.isNotEmpty) _autosave?.edited();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _previousTick = null;
    if (state != AppLifecycleState.resumed) {
      _ink.clear();
      _finishedCutoffs.clear();
      _firstStrokePointer = null;
      _drainQueue();
      unawaited(_autosave?.flush());
    }
  }

  /// The awaitable quit boundary: queued edits are applied and persisted before the app
  /// closes. A failed or stalled save never blocks closing.
  Future<void> _flushForQuit() async {
    _drainQueue();
    try {
      await _autosave?.flush().timeout(_quitSaveTimeout);
    } catch (error, stack) {
      developer.log('Saving the canvas on quit failed; closing anyway', error: error, stackTrace: stack);
    }
  }

  @override
  Future<ui.AppExitResponse> didRequestAppExit() async {
    if (widget.onRegisterQuitFlush != null) return ui.AppExitResponse.exit;
    await _flushForQuit();
    return ui.AppExitResponse.exit;
  }

  Widget _quietLayer(Widget child, {double opacity = 0}) => ValueListenableBuilder<bool>(
    valueListenable: _quiet,
    builder: (context, quiet, child) => AnimatedOpacity(
      opacity: quiet ? opacity : 1,
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : Duration(milliseconds: quiet ? 120 : 200),
      child: IgnorePointer(ignoring: quiet, child: child),
    ),
    child: child,
  );

  void _trackQuiet(List<InputSample> samples, Map<int, String> gestures) {
    for (final sample in samples) {
      if (sample.kind == InputKind.down && gestures[sample.id] == 'draw' && _quietPointer == null) {
        if (_settings.keepHeaderHidden) _backHidden = _settingsHidden = true;
        _quietPointer = sample.pointer;
        _quietTimer?.cancel();
        _quietTimer = Timer(const Duration(milliseconds: 150), () {
          if (mounted && _quietPointer != null) _quiet.value = true;
        });
      } else if ((sample.kind == InputKind.up || sample.kind == InputKind.cancel ||
          sample.kind == InputKind.finish) && sample.pointer == _quietPointer) {
        _endQuiet();
      }
    }
  }

  void _endQuiet() {
    _quietTimer?.cancel();
    _quietPointer = null;
    _quiet.value = false;
  }

  /// Drops queued input and the stroke in progress, as if every pointer had lifted.
  void _cancelInput() {
    _middleClick = null;
    _middlePanPointer = null;
    _queue.takeCutoff();
    _input.cancel();
    _endQuiet();
  }

  /// Extra pinch-out travel past the lowest zoom; at [_pinchExitTravelPx], letting go returns to the Desk.
  double _exitOverscrollPx = 0;
  static const _pinchExitTravelPx = 96.0;

  /// Bookmark names for the gauge's flags, refreshed when bookmarks change rather than every frame.
  late List<String> _bookmarkNames = _readBookmarkNames();

  List<String> _readBookmarkNames() => [for (final b in core.bookmarks()) b.name];

  bool _pinchExitAllowedFor(core.ZoomGaugeOut gauge) =>
      widget.onBack != null && !_lockZoom && !_infiniteZoom;

  void _trackPinchExit(double oldDistance, double newDistance) {
    final gauge = core.zoomGauge();
    if (!_pinchExitAllowedFor(gauge)) return;
    final shrink = oldDistance - newDistance;
    if (shrink > 0 && gauge.atMin) {
      _exitOverscrollPx += shrink;
    } else if (shrink < 0 && _exitOverscrollPx > 0) {
      _exitOverscrollPx = math.max(0, _exitOverscrollPx + shrink);
    }
  }

  void _finishPinchExit(List<InputSample> samples) {
    if (_exitOverscrollPx <= 0 || _input.touching) return;
    if (!samples.any((s) => s.device == InputDevice.touch &&
        (s.kind == InputKind.up || s.kind == InputKind.cancel))) {
      return;
    }
    final leave = _exitOverscrollPx >= _pinchExitTravelPx;
    _exitOverscrollPx = 0;
    if (leave) {
      _dismissHint('pinchExit');
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_handleBack());
      });
    }
  }

  /// A one-time hint shows until the user dismisses it or uses what it explains.
  bool _hintOpen(String id) =>
      (widget.onUpdateSettings != null || widget.onEnqueueSettings != null) &&
      !_settings.seenHints.contains(id);

  void _dismissHint(String id) {
    if (!_hintOpen(id)) return;
    final next = _settings.copyWith(seenHints: {..._settings.seenHints, id});
    setState(() => _settings = next);
    unawaited(_persistSettings(next));
  }

  bool get _brushTool => !_handSelected && (_tool == core.Tool.draw || _tool == core.Tool.highlight);

  @override
  void dispose() {
    widget.onRegisterQuitFlush?.call(null);
    _longPress?.cancel();
    final adding = _adding;
    _adding = null;
    adding?.cancel();
    _quietTimer?.cancel();
    _quiet.dispose();
    _cursorPosition.dispose();
    _screenFocus.dispose();
    _layerMenuFocus.dispose();
    _bookmarkNameFocus.dispose();
    if (_brushSaveTimer?.isActive ?? false) _saveBrushes();
    WidgetsBinding.instance.removeObserver(this);
    SchedulerBinding.instance.removeTimingsCallback(_records.timings);
    SchedulerBinding.instance.removeTimingsCallback(_inkTimings);
    _ink.clear();
    if (_nativePaletteBounds != null) unawaited(_ink.setPaletteBounds(null));
    _ink.dispose();
    _ticker.dispose();
    _drainQueue();
    unawaited(_autosave?.flush());
    _pictures.dispose();
    _recording?.dispose();
    for (final img in _assetImages.values) {
      img.dispose();
    }
    _assetImages.clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _maybeRestoreQuickSelectTool();
    final screen = CallbackShortcuts(bindings: _shortcuts, child: Focus(focusNode: _screenFocus, autofocus: true, child: Scaffold(
      backgroundColor: BrandTokens.of(context).surface,
      body: LayoutBuilder(builder: (context, constraints) {
        final cutoffUs = _records.nowUs();
        final vsyncUs = SchedulerBinding.instance.currentSystemFrameTimeStamp.inMicroseconds;
        final samples = _queue.takeCutoff();
        if (samples.isNotEmpty) _autosave?.edited();
        if (_ink.enabled && samples.any((sample) =>
            sample.kind == InputKind.up || sample.kind == InputKind.cancel)) {
          _finishedCutoffs.add(cutoffUs);
        }
        final refreshRate = View.of(context).display.refreshRate;
        final intervalUs = refreshRate > 0
            ? (Duration.microsecondsPerSecond / refreshRate).round()
            : _tickIntervalUs;
        final viewport = Size(constraints.maxWidth, constraints.maxHeight);
        final coreWatch = Stopwatch();
        final drawWatch = Stopwatch();
        if (_viewport != viewport) {
          coreWatch.start();
          final initial = core.frame(width: viewport.width, height: viewport.height,
            frameIntervalUs: BigInt.from(intervalUs));
          coreWatch.stop();
          drawWatch.start();
          _pictures.update(initial);
          drawWatch.stop();
          _viewport = viewport;
        }
        final inputWatch = Stopwatch()..start();
        final gestures = <int, String>{};
        for (final sample in samples) {
          if (sample.kind != InputKind.finish) gestures[sample.id] = _input.gestureFor(sample);
          _input.consume(sample);
        }
        inputWatch.stop();
        _trackQuiet(samples, gestures);
        _finishPinchExit(samples);
        coreWatch.start();
        var frame = core.frame(width: constraints.maxWidth, height: constraints.maxHeight,
          frameIntervalUs: BigInt.from(intervalUs));
        _phone = viewport.width < 600;
        if (_phone) {
          final open = frame.floatingEmbeds.where((embed) => embed.state == core.FloatingState.open).toList();
          if (open.length > 1) {
            final previouslyOpen = {for (final embed in _lastFloating)
              if (embed.state == core.FloatingState.open) embed.id};
            final keep = open.lastWhere((embed) => !previouslyOpen.contains(embed.id), orElse: () => open.last);
            _minimizeOtherPictures(keep.id, open.map((embed) => embed.id));
            _autosave?.edited();
            frame = core.frame(width: viewport.width, height: viewport.height, frameIntervalUs: BigInt.zero);
          }
        }
        final minimized = frame.floatingEmbeds.where((embed) => embed.state == core.FloatingState.minimized).toList();
        coreWatch.stop();
        if (frame.activePageIndex != _activePageIndex || frame.pageCount != _pageCount) _spaceRevision++;
        _spaceKind = frame.spaceKind;
        _activePageIndex = frame.activePageIndex;
        _pageCount = frame.pageCount;
        _trackedLastBottomY = frame.lastPageBottomY;
        core.PageFrameOut? lastPageFrame;
        if (frame.spaceKind == core.SpaceKind.pages) {
          for (final page in frame.pages) {
            if (page.pageNumber == frame.pageCount && page.rectScreen.length >= 4) {
              lastPageFrame = page;
              break;
            }
          }
          if (lastPageFrame != null) {
            final centerX = (lastPageFrame.rectScreen[0] + lastPageFrame.rectScreen[2]) / 2.0;
            if (centerX.isFinite) _trackedLastCenterX = centerX;
          }
        } else {
          _trackedLastCenterX = null;
        }
        _ensureAssetsDecoded(frame);
        drawWatch.start();
        _pictures.pixelRatio = MediaQuery.devicePixelRatioOf(context);
        _pictures.viewport = viewport;
        _pictures.assets = _assetImages;
        _pictures.deskColor = BrandTokens.of(context).desk;
        _pictures.update(frame);
        _recording?.dispose();
        final recorder = ui.PictureRecorder();
        _pictures.paint(ui.Canvas(recorder), frame);
        _recording = recorder.endRecording();
        _lastFrame = frame;
        drawWatch.stop();
        for (final sample in samples) {
          if (_firstStroke && sample.kind == InputKind.down &&
              gestures[sample.id] == 'draw') {
            _firstStroke = false;
            _firstStrokePointer = sample.pointer;
          }
        }
        final firstStroke = _firstStrokePointer != null;
        if (samples.any((s) => s.pointer == _firstStrokePointer &&
            (s.kind == InputKind.up || s.kind == InputKind.cancel)) ||
            samples.any((s) => s.device == InputDevice.touch &&
              gestures[s.id] == 'zoom')) { _firstStrokePointer = null; }
        _records.frame(common: _records.metadata(
          refreshHz: refreshRate, prediction: _activePrediction, inkLayer: _ink.enabled),
          vsyncUs: vsyncUs, cutoffUs: cutoffUs, inputs: gestures,
          inputUs: inputWatch.elapsedMicroseconds, coreUs: coreWatch.elapsedMicroseconds,
          drawUs: drawWatch.elapsedMicroseconds, memoryBytes: residentBytes(),
          firstUse: firstStroke ? 'first_stroke' : null,
          activeTip: _xy(frame.activeTip), activeLast: _xy(frame.activeLast));
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          _measureToolbar();
          _measureNativePalette();
          _measureDockMoreAnchor();
        });

        final pad = MediaQuery.paddingOf(context);
        final topSafe = pad.top + 8;
        final leftSafe = pad.left + 8;
        final rightSafe = pad.right + 8;
        final bottomSafe = pad.bottom + 8;
        final toolPosition = _effectiveToolPosition(viewport.width);
        final topDockTop = topSafe + CanvasTopBar.actionSize +
            (toolPosition == ToolPosition.top ? 8 : 14);
        final zoomTop = toolPosition == ToolPosition.top ? topDockTop + 64 : topDockTop;

        final dock = _quietLayer(_styleRegion(CanvasDock(
          position: toolPosition,
          selectedTool: _tool,
          handSelected: _handSelected || _middlePanPointer != null,
          onSelectHand: _selectHand,
          selectMode: _settings.selectMode,
          eraserMode: _settings.eraserMode,
          canUndo: core.canUndo(),
          canRedo: core.canRedo(),
          pen: (_settings.penColor, _settings.penWidth),
          highlighter: (_settings.highlighterColor, _settings.highlighterWidth),
          onSelectTool: _selectTool,
          onHoldTool: _openToolMenu,
          onMoreOptions: _toggleDockMore,
          moreOptionsOpen: _dockMoreOpen,
          moreOptionsAnchorKey: _dockMoreAnchor,
          dockKey: _dockKey,
          onUndo: _undo,
          onRedo: _redo,
        )));
        const dockReach = 64.0;
        final minimapAspect = CanvasMinimapOverlay.aspectForViewport(
          viewport.width,
          viewport.height,
          expanded: _minimapExpanded,
        );
        core.MinimapSnapshot? minimapSnapshot;
        if (_settings.minimapVisible) {
          final key = (core.navigationRevision(), minimapAspect, viewport.width, viewport.height);
          if (_minimapSnap == null || _minimapSnapKey != key) {
            _minimapSnap = core.minimapSnapshot(aspect: minimapAspect);
            _minimapSnapKey = key;
          }
          minimapSnapshot = _minimapSnap;
        }
        final gauge = core.zoomGauge();
        final gaugePosition = _gaugePosition(toolPosition);
        final gaugeOnLeft = gaugePosition == ZoomGaugePosition.left;
        final rtl = Directionality.of(context) == TextDirection.rtl;
        final minimapCorner = switch (_settings.minimapCorner) {
          MinimapPosition.topLeft => Alignment.topLeft,
          MinimapPosition.topRight => Alignment.topRight,
          MinimapPosition.bottomLeft => Alignment.bottomLeft,
          MinimapPosition.bottomRight || MinimapPosition.off => Alignment.bottomRight,
        };
        final minimapOnTop = minimapCorner.y < 0;
        final minimapOnLeft = minimapCorner.x < 0;
        final minimapTop = topDockTop + (toolPosition == ToolPosition.top ? dockReach : 0);
        final minimapBottom = bottomSafe + (toolPosition == ToolPosition.bottom ? dockReach : 0);
        final minimapInsets = EdgeInsets.fromLTRB(
          leftSafe + (toolPosition == ToolPosition.left ? dockReach : 0),
          minimapTop,
          rightSafe + (toolPosition == ToolPosition.right ? dockReach : 0),
          minimapBottom + (minimized.isNotEmpty && !minimapOnLeft ? MinimizedButton.height + 8 : 0),
        );
        final mapSharesGaugeEdge = _settings.minimapVisible && minimapOnLeft == gaugeOnLeft;
        final gaugeTopLimit = minimapTop + (mapSharesGaugeEdge && minimapOnTop
            ? CanvasMinimapOverlay.compactSizeForWidth(viewport.width).height + 12 : 0);
        final gaugeBottomLimit = viewport.height - minimapBottom -
            (mapSharesGaugeEdge && !minimapOnTop ? 200 : 8);
        final gaugeHeight = math.max(0.0, math.min(viewport.height * 0.6, math.min(460.0, gaugeBottomLimit - gaugeTopLimit)));
        final gaugeTop = (gaugeTopLimit + gaugeBottomLimit - gaugeHeight) / 2;
        final gaugeInset = gaugeOnLeft ? leftSafe : rightSafe;
        final gaugeVisible = gaugePosition != ZoomGaugePosition.off && gaugeHeight >= 4 * DepthGauge.width;
        final paletteInsets = EdgeInsets.fromLTRB(leftSafe, topSafe, rightSafe, bottomSafe);
        final paletteField = Size(
          math.max(0.0, viewport.width - paletteInsets.horizontal),
          math.max(0.0, viewport.height - paletteInsets.vertical),
        );
        const pullIndicatorGap = 14.0;
        const pullIndicatorSlotWidth = 220.0;
        final pullSafeLeft = minimapInsets.left;
        final pullSafeRight = viewport.width - minimapInsets.right;
        final pullMaxWidth = math.max(0.0, pullSafeRight - pullSafeLeft);
        final pullSlotWidth = math.min(pullIndicatorSlotWidth, pullMaxWidth);
        final pullHalfSlot = pullSlotWidth / 2.0;
        final pullFallbackCenterX = (pullSafeLeft + pullSafeRight) / 2.0;
        final pullRawCenterX = lastPageFrame != null
            ? (lastPageFrame.rectScreen[0] + lastPageFrame.rectScreen[2]) / 2.0
            : (_trackedLastCenterX ?? pullFallbackCenterX);
        final pullMinCenterX = math.min(pullFallbackCenterX, pullSafeLeft + pullHalfSlot);
        final pullMaxCenterX = math.max(pullFallbackCenterX, pullSafeRight - pullHalfSlot);
        final pullCenterX = (pullRawCenterX.isFinite ? pullRawCenterX : pullFallbackCenterX)
            .clamp(pullMinCenterX, pullMaxCenterX);
        final pullBottomY = frame.lastPageBottomY ?? _trackedLastBottomY;
        final paletteInitialPosition = Offset(
          (toolPosition == ToolPosition.left ? dockReach : 0) + math.min(64, paletteField.width * 0.055),
          math.max(toolPosition == ToolPosition.top ? topDockTop + dockReach - topSafe : 72.0, paletteField.height * 0.24),
        );
        final selected = core.selectionCount();
        if (selected == 0) _restyleTool = null;
        final restyling = _restyleTool;
        final highlighting = (restyling ?? _tool) == core.Tool.highlight;
        final Widget popover = _selectModeOpen
            ? SelectModePopover(mode: _settings.selectMode, onChanged: _setSelectMode)
            : _eraserModeOpen
            ? EraserModePopover(mode: _settings.eraserMode, onChanged: _setEraserMode)
            : DrawingStylePopover(
                key: ValueKey((highlighting, restyling != null)),
                presets: highlighting ? _settings.highlighterPresets : _settings.penPresets,
                color: restyling != null ? _selectionStyle.$1
                    : highlighting ? _settings.highlighterColor : _settings.penColor,
                width: restyling != null ? _selectionStyle.$2
                    : highlighting ? _settings.highlighterWidth : _settings.penWidth,
                onChanged: _setBrush,
                onColor: restyling != null ? (color) => _restyle(color: color) : null,
                onWidth: restyling != null ? (width) => _restyle(width: width) : null,
                overlap: _settings.highlighterOverlap,
                onOverlapChanged: _setOverlap,
                smoothing: highlighting ? _settings.highlighterSmoothing : _settings.penSmoothing,
                prediction: highlighting ? _settings.highlighterPrediction : _settings.penPrediction,
                onSmoothingChanged: restyling != null ? null : _setSmoothing,
                onPredictionChanged: restyling != null ? null : _setPrediction,
                forSelection: restyling != null,
                onAddColor: restyling != null || _brushPresets.colors.length >= BrushPresets.savedColorLimit
                    ? null : _addColor,
                onClose: restyling != null ? null : _closeStyle,
                onMoveColor: restyling != null ? null : _moveColor,
                onMoveSize: restyling != null ? null : _moveSize,
                onAddSize: restyling != null || _brushPresets.sizes.length >= BrushPresets.savedSizeLimit
                    ? null : _addSize,
                adding: _addingColor,
                onAdding: (adding) => setState(() => _addingColor = adding),
              );
        final popoverOpen = _styleOpen || _selectModeOpen || _eraserModeOpen || _dockMoreOpen || restyling != null;
        final overlayOpen = _inspector != null || popoverOpen;
        final cursorScale = View.of(context).devicePixelRatio.round().clamp(1, 4);
        final brushCursorDiameter = _isEraser(_tool) ? eraserCursorDiameterPx : _brushWidth;
        final CanvasCursorKind? customCursorKind;
        final MouseCursor canvasCursor;
        if (overlayOpen) {
          customCursorKind = null;
          canvasCursor = MouseCursor.defer;
        } else if (_middlePanPointer != null || (_handSelected && _handDragging)) {
          customCursorKind = null;
          canvasCursor = SystemMouseCursors.grabbing;
        } else if (_handSelected) {
          customCursorKind = null;
          canvasCursor = SystemMouseCursors.grab;
        } else if (_quickSelectPointer != null || _tool == core.Tool.select) {
          customCursorKind = _settings.selectMode == core.SelectMode.lasso
              ? CanvasCursorKind.selectLasso
              : CanvasCursorKind.selectRectangle;
          canvasCursor = CanvasImageCursor.select(_settings.selectMode, scale: cursorScale);
        } else if (_tool == core.Tool.draw || _tool == core.Tool.highlight || _isEraser(_tool)) {
          customCursorKind = CanvasCursorKind.brush;
          canvasCursor = CanvasImageCursor.brush(
            diameter: brushCursorDiameter * _uiScale,
            scale: cursorScale,
          );
        } else {
          customCursorKind = null;
          canvasCursor = MouseCursor.defer;
        }
        final (toolHintId, toolHintText, toolHintKey) = _tool == core.Tool.highlight
            ? ('highlighterMenuHint', 'Press or press and hold to open the highlighter menu',
                const ValueKey('highlighter-menu-hint'))
            : ('penMenuHint', 'Press or press and hold to open the pen menu',
                const ValueKey('pen-menu-hint'));
        final box = frame.selection?.bounds;
        _selectionBox = box != null && box.length == 4 ? ui.Rect.fromLTRB(box[0], box[1], box[2], box[3]) : null;
        _selectionHasEmbed = frame.selection?.hasEmbed ?? false;
        _selectionHasInk = frame.selection?.hasInk ?? false;
        final selectionBox = _selectionBox;
        final dragging = frame.selection?.pivot.isNotEmpty ?? false;
        final selectedEmbeds = [
          for (final e in [...frame.pinnedEmbeds, for (final p in frame.pages) ...p.pinnedEmbeds])
            if (e.selected) e,
        ];
        final oneImage = selected == 1 && selectedEmbeds.length == 1 ? selectedEmbeds.first : null;
        _selectedEmbed = oneImage?.id;
        _selectedEmbedRect = oneImage == null
            ? null
            : Rect.fromLTWH(oneImage.rect[0], oneImage.rect[1], oneImage.rect[2], oneImage.rect[3]);
        var floatingArea = Rect.fromLTRB(
          leftSafe + (toolPosition == ToolPosition.left ? dockReach : 0),
          topDockTop + (toolPosition == ToolPosition.top ? dockReach : 0),
          viewport.width - rightSafe - (toolPosition == ToolPosition.right ? dockReach : 0),
          viewport.height - bottomSafe - (toolPosition == ToolPosition.bottom ? dockReach : 0),
        );
        // The gauge and its zoom labels, which reach in from it.
        final gaugeReach = gaugeVisible ? gaugeInset + DepthGauge.width + 6 + 48 : 0.0;
        if (gaugeVisible) {
          floatingArea = gaugeOnLeft
              ? Rect.fromLTRB(math.max(floatingArea.left, gaugeReach), floatingArea.top, floatingArea.right,
                  floatingArea.bottom)
              : Rect.fromLTRB(floatingArea.left, floatingArea.top,
                  math.min(floatingArea.right, viewport.width - gaugeReach), floatingArea.bottom);
        }
        _areaWithoutInspector = floatingArea;
        if (minimized.isNotEmpty && floatingArea.height >= MinimizedButton.height + 8) {
          _areaWithoutInspector = Rect.fromLTRB(floatingArea.left, floatingArea.top, floatingArea.right,
            floatingArea.bottom - MinimizedButton.height - 8);
        }
        if (_inspector != null) {
          floatingArea = viewport.width < 720
              ? Rect.fromLTRB(floatingArea.left, floatingArea.top, floatingArea.right,
                  math.min(floatingArea.bottom, viewport.height * 0.4 - 8))
              : rtl
                  ? Rect.fromLTRB(math.max(floatingArea.left, Inspector.width + 8), floatingArea.top,
                      floatingArea.right, floatingArea.bottom)
                  : Rect.fromLTRB(floatingArea.left, floatingArea.top,
                      math.min(floatingArea.right, viewport.width - Inspector.width - 8), floatingArea.bottom);
        }
        final minimizedBottom = floatingArea.bottom;
        final showMinimized = minimized.isNotEmpty && floatingArea.height >= MinimizedButton.height + 8;
        if (showMinimized) {
          floatingArea = Rect.fromLTRB(floatingArea.left, floatingArea.top, floatingArea.right,
            floatingArea.bottom - MinimizedButton.height - 8);
        }
        _floatingArea = floatingArea;
        _lastFloating = frame.floatingEmbeds;
        // Undo, redo or a pin can take a picture off the screen; its actions and focus go with it.
        final openFloating = {for (final e in frame.floatingEmbeds) if (e.state == core.FloatingState.open) e.id};
        if (!openFloating.contains(_floatActions)) _floatActions = null;
        if (!openFloating.contains(_floatFocus)) _floatFocus = null;
        final layerItem = _layerMenu == null ? null : _embedItem(_layerMenu!.id);
        if (layerItem == null) _layerMenu = null;
        final layerMenu = _layerMenu;
        Offset? barAt;
        var barTwoRows = false;
        if (selectionBox != null && !dragging && !popoverOpen) {
          var minX = leftSafe + 8 + (toolPosition == ToolPosition.left ? dockReach : 0);
          var right = viewport.width - rightSafe - 8 - (toolPosition == ToolPosition.right ? dockReach : 0);
          if (_selectionHasEmbed) {
            // The image bar also keeps clear of the zoom gauge, in two rows when one does not fit.
            minX = math.max(minX, gaugeOnLeft ? gaugeReach + 8 : 0.0);
            right = math.min(right, gaugeOnLeft ? right : viewport.width - gaugeReach - 8);
            barTwoRows = right - minX < SelectionActionBar.sizeFor(image: oneImage != null).width;
          }
          final bar = SelectionActionBar.sizeFor(image: oneImage != null, twoRows: barTwoRows);
          var maxX = right - bar.width;
          // Too narrow to keep clear of a side dock: stay on screen.
          if (maxX < minX) (minX, maxX) = (leftSafe + 8, viewport.width - rightSafe - 8 - bar.width);
          final minY = topDockTop + (toolPosition == ToolPosition.top ? dockReach : 0);
          final bottom = _selectionHasEmbed && showMinimized ? floatingArea.bottom
              : viewport.height - bottomSafe - (toolPosition == ToolPosition.bottom ? dockReach : 0);
          final maxY = bottom - bar.height;
          final above = selectionBox.top - selectionRotateHandle - 16 - 8 - bar.height;
          final y = above >= minY ? above : selectionBox.bottom + 16;
          barAt = Offset((selectionBox.center.dx - bar.width / 2).clamp(minX, math.max(minX, maxX)),
            y.clamp(minY, math.max(minY, maxY)));
        }

        return Stack(key: _stackKey, children: [
          Positioned.fill(child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: (event) {
              _cursorPosition.value =
                  event.kind == PointerDeviceKind.touch ? null : event.localPosition;
              if (_floatFocus != null) {
                setState(() => _floatFocus = null);
                _screenFocus.requestFocus();
              }
              final settingsOpen = switch (_inspector) {
                InspectorSection.view || InspectorSection.paper || InspectorSection.cover => true,
                _ => false,
              };
              if (settingsOpen && event.buttons & kPrimaryButton != 0) {
                _closeInspector();
                return;
              }
              _middleClick = _heldPointers.isEmpty &&
                  event.kind == PointerDeviceKind.mouse &&
                  event.buttons == kMiddleMouseButton
                  ? (pointer: event.pointer, origin: event.position)
                  : null;
              final secondary = _isSecondaryButton(event);
              if (_handSelected && (secondary || (event.kind != PointerDeviceKind.touch &&
                  event.buttons & (kPrimaryButton | kMiddleMouseButton) == 0))) {
                return;
              }
              // A right press selects for one gesture while the Select tool is not in use. Other
              // right presses are swallowed, so they can never start a stray stroke.
              final quick = !_handSelected && secondary && _tool != core.Tool.select
                && _quickSelectPointer == null && _heldPointers.isEmpty;
              final swallowed = secondary && _tool != core.Tool.select && !quick;
              if (quick) {
                final previousTool = _tool;
                _activateTool(core.Tool.select);
                _quickSelectPointer = event.pointer;
                _quickSelectTool = previousTool;
              }
              if (swallowed) return;
              _heldPointers.add(event.pointer);
              if (_handSelected && event.kind != PointerDeviceKind.touch && !_handDragging) {
                setState(() => _handDragging = true);
              }
              final arrival = _records.nowUs();
              _enqueue(event, InputKind.down, arrival);
              if (!quick) {
                _startLongPress(event);
              }
            },
            onPointerMove: (event) {
              _cursorPosition.value =
                  event.kind == PointerDeviceKind.touch ? null : event.localPosition;
              final middleClick = _middleClick;
              if (middleClick != null && middleClick.pointer == event.pointer) {
                if (event.buttons == kMiddleMouseButton &&
                    (event.position - middleClick.origin).distance <= kPrecisePointerHitSlop) {
                  return;
                }
                _middleClick = null;
                if (!_lockPan &&
                    event.buttons & kMiddleMouseButton != 0 &&
                    _middlePanPointer != event.pointer) {
                  setState(() => _middlePanPointer = event.pointer);
                }
              }
              if (_middlePanPointer == event.pointer && event.buttons & kMiddleMouseButton == 0) {
                setState(() => _middlePanPointer = null);
              }
              if (!_heldPointers.contains(event.pointer)) return;
              final quick = event.pointer == _quickSelectPointer;
              if (!_handSelected && !quick && _isSecondaryButton(event) && _tool != core.Tool.select) return;
              final arrival = _records.nowUs();
              _enqueue(event, InputKind.move, arrival);
              _trackLongPress(event);
            },
            onPointerUp: (event) {
              final held = _heldPointers.remove(event.pointer);
              final middleClick = _middleClick;
              final selectHand = held &&
                  middleClick != null &&
                  middleClick.pointer == event.pointer &&
                  event.buttons == 0 &&
                  (event.position - middleClick.origin).distance <= kPrecisePointerHitSlop;
              if (middleClick?.pointer == event.pointer) _middleClick = null;
              final releaseMiddle = _middlePanPointer == event.pointer;
              final releaseHand = _handDragging && _heldPointers.isEmpty;
              if (releaseMiddle || releaseHand) {
                setState(() {
                  if (releaseMiddle) _middlePanPointer = null;
                  if (releaseHand) _handDragging = false;
                });
              }
              if (!held) return;
              if (event.pointer == _quickSelectPointer) {
                final arrival = _records.nowUs();
                _enqueue(event, InputKind.up, arrival);
                _finishQuickSelect();
                return;
              }
              final arrival = _records.nowUs();
              _enqueue(event, InputKind.up, arrival);
              _trackLongPress(event);
              if (selectHand) _selectHand();
            },
            onPointerCancel: (event) {
              final held = _heldPointers.remove(event.pointer);
              if (_middleClick?.pointer == event.pointer) _middleClick = null;
              final releaseMiddle = _middlePanPointer == event.pointer;
              final releaseHand = _handDragging && _heldPointers.isEmpty;
              if (releaseMiddle || releaseHand) {
                setState(() {
                  if (releaseMiddle) _middlePanPointer = null;
                  if (releaseHand) _handDragging = false;
                });
              }
              if (!held) return;
              if (event.pointer == _quickSelectPointer) {
                final arrival = _records.nowUs();
                _enqueue(event, InputKind.cancel, arrival);
                _finishQuickSelect();
                return;
              }
              final arrival = _records.nowUs();
              _enqueue(event, InputKind.cancel, arrival);
              _trackLongPress(event);
            },
            onPointerSignal: (event) {
              final arrival = _records.nowUs();
              if (event is PointerScrollEvent) {
                GestureBinding.instance.pointerSignalResolver.register(
                  event, (event) => _enqueue(event, InputKind.wheel, arrival));
              }
            },
            child: MouseRegion(
              cursor: canvasCursor,
              onEnter: (event) {
                if (event.kind != PointerDeviceKind.touch) {
                  _cursorPosition.value = _lastPointer = event.localPosition;
                }
              },
              onHover: (event) {
                if (event.kind != PointerDeviceKind.touch) {
                  _cursorPosition.value = _lastPointer = event.localPosition;
                }
              },
              onExit: (_) {
                _lastPointer = null;
                _cursorPosition.value = null;
              },
              child: RepaintBoundary(
                child: CustomPaint(painter: CanvasPainter(
                  frame, _pictures, recording: _recording,
                  onGoToEmbed: _goToEmbed, textDirection: Directionality.of(context),
                )),
              ),
            ),
          )),
          if (_externalImageTransfer)
            Positioned.fill(
              child: CanvasImageDropRegion(
                area: popoverOpen || _adding != null ? Rect.zero : floatingArea,
                paletteBounds: () => _brushTool && _settings.floatingPaletteVisible
                    ? _rectInStack(_paletteSurface)
                    : null,
                onDrop: _dropImages,
              ),
            ),
          if (_spaceKind == core.SpaceKind.pages && _pullOverscrollPx > 2.0 && pullBottomY != null && pullBottomY.isFinite)
            Positioned(
              left: pullCenterX - pullHalfSlot,
              width: pullSlotWidth,
              top: math.max(minimapTop, pullBottomY + pullIndicatorGap),
              child: Align(
                alignment: Alignment.topCenter,
                child: PullToAddPageIndicator(
                  overscrollPx: _pullOverscrollPx,
                  reducedMotion: MediaQuery.disableAnimationsOf(context),
                ),
              ),
            )
          else if (_spaceKind == core.SpaceKind.pages && _pullOverscrollPx > 2.0)
            Positioned(
              left: leftSafe + (toolPosition == ToolPosition.left ? dockReach : 0),
              right: rightSafe + (toolPosition == ToolPosition.right ? dockReach : 0),
              bottom: bottomSafe + (toolPosition == ToolPosition.bottom ? dockReach + 12 : 16),
              child: Align(
                alignment: Alignment.bottomCenter,
                child: PullToAddPageIndicator(
                  overscrollPx: _pullOverscrollPx,
                  reducedMotion: MediaQuery.disableAnimationsOf(context),
                ),
              ),
            ),
          Positioned.fill(
            child: BrushCursorOverlay(
              key: const ValueKey('brush-cursor-overlay'),
              position: _cursorPosition,
              kind: customCursorKind,
              diameter: brushCursorDiameter,
              visible: customCursorKind != null,
            ),
          ),
          Positioned.fill(
            child: FloatingLayer(
              key: _floatingLayerKey,
              embeds: frame.floatingEmbeds,
              area: floatingArea,
              phone: _phone,
              images: _pictures.embeds,
              pixelRatio: _pictures.pixelRatio,
              actionsFor: _floatActions,
              focused: _floatFocus,
              accepts: (event) => _input.acceptsOffCanvas(InputSample(
                id: 0,
                kind: InputKind.down,
                pointer: event.pointer,
                device: switch (event.kind) {
                  PointerDeviceKind.touch => InputDevice.touch,
                  PointerDeviceKind.stylus || PointerDeviceKind.invertedStylus => InputDevice.pen,
                  _ => InputDevice.mouse,
                },
                timeUs: event.timeStamp.inMicroseconds,
              )),
              onMove: _moveFloating,
              onActions: (id) => setState(() {
                _floatActions = id;
                if (id == null || _layerMenu?.id != id) _layerMenu = null;
                if (id != null) _floatFocus = id;
              }),
              onFocus: (id) {
                if (_floatFocus != id) setState(() => _floatFocus = id);
              },
              onPin: _pinEmbed,
              onClone: _cloneFloating,
              onMinimize: (id) => _setFloatingState(id, core.FloatingState.minimized),
              onClose: (id) => _setFloatingState(id, core.FloatingState.closed),
              controls: (child, opacity) => _quietLayer(child, opacity: opacity),
              paletteBounds: _brushTool && _settings.floatingPaletteVisible && _floatActions != null
                  ? _rectInStack(_paletteSurface)
                  : null,
              onLayer: _toggleLayerMenu,
            ),
          ),
          if (showMinimized)
            Positioned(
              right: viewport.width - floatingArea.right,
              bottom: viewport.height - minimizedBottom,
              child: _quietLayer(MinimizedButton(
                items: minimized,
                images: _pictures.embeds,
                onRestore: (id) => _setFloatingState(id, core.FloatingState.open),
                onAllEmbeds: () => _openInspector(InspectorSection.embeds),
              )),
            ),
          Positioned(
            top: topSafe,
            left: leftSafe,
            right: rightSafe,
            child: _quietLayer(CanvasTopBar(
              cardKey: _toolbar,
              title: widget.title,
              onBack: widget.onBack == null ? null : _handleBack,
              onRename: widget.onRename,
              onRevealBack: _settings.keepHeaderHidden && _backHidden
                  ? () => setState(() => _backHidden = false) : null,
              onRevealSettings: _settings.keepHeaderHidden && _settingsHidden
                  ? () => setState(() => _settingsHidden = false) : null,
              onMore: () => _openInspector(InspectorSection.view),
            )),
          ),
          if (toolPosition == ToolPosition.left)
            Positioned(
              left: leftSafe,
              top: topDockTop,
              bottom: bottomSafe,
              child: Align(alignment: Alignment.topLeft, child: dock),
            )
          else if (toolPosition == ToolPosition.right)
            Positioned(
              right: rightSafe,
              top: topDockTop,
              bottom: bottomSafe,
              child: Align(alignment: Alignment.topRight, child: dock),
            )
          else if (toolPosition == ToolPosition.top)
            Positioned(
              top: topDockTop,
              left: leftSafe,
              right: rightSafe,
              child: Align(alignment: Alignment.topCenter, child: dock),
            )
          else
            Positioned(
              bottom: bottomSafe,
              left: leftSafe,
              right: rightSafe,
              child: Align(alignment: Alignment.bottomCenter, child: dock),
            ),
          if (selectionBox != null && !dragging) ...[
            for (final (at, label) in [
              (selectionBox.topLeft, 'Resize from top left corner'),
              (selectionBox.topRight, 'Resize from top right corner'),
              (selectionBox.bottomRight, 'Resize from bottom right corner'),
              (selectionBox.bottomLeft, 'Resize from bottom left corner'),
              (selectionBox.center, _selectionHasEmbed
                  ? 'Move selection'
                  : 'Move selection, $selected ${selected == 1 ? 'stroke' : 'strokes'} selected'),
              if (!_selectionHasEmbed)
                (selectionBox.topCenter.translate(0, -selectionRotateHandle), 'Rotate selection'),
            ])
              Positioned(
                left: at.dx - 24,
                top: at.dy - 24,
                width: 48,
                height: 48,
                child: IgnorePointer(child: Semantics(container: true, label: label, child: const SizedBox.expand())),
              ),
          ],
          if (barAt case final at?)
            Positioned(
              left: at.dx,
              top: at.dy,
              child: SelectionActionBar(
                count: selected,
                twoRows: barTwoRows,
                onClone: _cloneSelection,
                onCut: _cutSelection,
                onCopy: _copySelection,
                onDelete: _deleteSelection,
                hasEmbed: _selectionHasEmbed,
                onFloat: oneImage == null ? null : () => _floatEmbed(oneImage.id),
                onLayer: oneImage == null
                    ? null
                    : () => _toggleLayerMenu(oneImage.id, SelectionActionBar.layerButton.shift(at)),
              ),
            ),
          Positioned(
            top: zoomTop,
            left: leftSafe + (toolPosition == ToolPosition.left ? dockReach : 0),
            right: rightSafe + (toolPosition == ToolPosition.right ? dockReach : 0),
            child: Align(
              alignment: Alignment.topCenter,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_lockZoom || _lockPan)
                    ViewLockPill(
                      lockZoom: _lockZoom,
                      lockPan: _lockPan,
                      onUnlock: _unlockView,
                    ),
                ],
              ),
            ),
          ),
          if (gaugeVisible) Positioned(
            top: gaugeTop,
            left: gaugeOnLeft ? gaugeInset : null,
            right: gaugeOnLeft ? null : gaugeInset,
            child: _quietLayer(DepthGauge(
              height: gaugeHeight,
              readout: core.zoomReadout(),
              gauge: gauge,
              bookmarkNames: _bookmarkNames,
              pageCount: _spaceKind == core.SpaceKind.pages && _pageCount > 0 ? _pageCount : null,
              activePage: _activePageIndex,
              canViewBack: core.canViewBack(),
              minimapOpen: _settings.minimapVisible,
              zoomLocked: _lockZoom,
              labelsOnLeft: !gaugeOnLeft,
              onJumpBookmark: _jumpBookmark,
              onPage: (page) => _runNavigation(() => core.jumpToPage(index: page, fitMode: 0)),
              onPageMarker: _openPagesPanel,
              onAddBookmark: _addBookmark,
              onToggleMinimap: () => _setMinimapVisible(!_settings.minimapVisible),
              onZoomToLog10: _zoomFromGauge,
              onAction: (action) => switch (action) {
                GaugeAction.zoomIn => _zoomFromMenu(1.5),
                GaugeAction.zoomOut => _zoomFromMenu(1 / 1.5),
                GaugeAction.home => _handleHome(),
                GaugeAction.fitAll => _handleFitAll(),
                GaugeAction.viewBack => _handleViewBack(),
                GaugeAction.fitPage => _handleFitPage(),
                GaugeAction.fitWidth => _handleFitWidth(),
                GaugeAction.bookmarks => _showBookmarks(),
              },
            )),
          ),
          if (_exitOverscrollPx > 2.0)
            Positioned.fill(
              child: Center(
                child: PullToAddPageIndicator(
                  overscrollPx: _exitOverscrollPx * PullToAddPageIndicator.triggerThresholdPx / _pinchExitTravelPx,
                  reducedMotion: MediaQuery.disableAnimationsOf(context),
                  pullLabel: 'Keep pinching to return to the Desk',
                  readyLabel: 'Let go to return to the Desk',
                  pullSemantics: 'Pinch out to return to the Desk',
                  icon: Icons.grid_view,
                  semanticsKey: const ValueKey('pinch-exit-indicator'),
                ),
              ),
            ),
          if (_hintOpen('pinchExit') && _pinchExitAllowedFor(gauge) && gauge.atMin && _exitOverscrollPx <= 2.0)
            Positioned(
              top: topDockTop + 8,
              left: 0,
              right: 0,
              child: Center(
                child: _quietLayer(OneTimeHint(
                  key: const ValueKey('pinch-exit-hint'),
                  text: 'Pinch out to go back to the Desk',
                  onDismiss: () => _dismissHint('pinchExit'),
                )),
              ),
            ),
          if (minimapSnapshot case final snap?)
            CanvasMinimapOverlay(
              viewportWidth: viewport.width,
              viewportHeight: viewport.height,
              corner: minimapCorner,
              insets: minimapInsets,
              snapshot: snap,
              infinitePaperColor: frame.infinitePaper?.paperColor,
              highlighterOverlap: _settings.highlighterOverlap,
              expanded: _minimapExpanded,
              onBeginNavigation: () => _beginMinimap(minimapAspect),
              onJumpNormalized: _jumpMinimapNormalized,
              onEndNavigation: _endMinimap,
              onExpand: () {
                _closeStyle();
                setState(() => _minimapExpanded = true);
              },
              onCollapse: () => setState(() => _minimapExpanded = false),
              onFitAll: _handleFitAll,
              onHome: _handleHome,
              onJumpBookmark: _jumpBookmark,
            ),
          Positioned(
            key: const ValueKey('floating-palette-slot'),
            left: paletteInsets.left,
            top: paletteInsets.top,
            width: paletteField.width,
            height: paletteField.height,
            child: Stack(children: [
              FloatingPalette(
                field: paletteField,
                initialPosition: paletteInitialPosition,
                surfaceKey: _paletteSurface,
                visible: _brushTool && _settings.floatingPaletteVisible,
                presets: _brushPresets,
                color: _brushColor,
                width: _brushWidth,
                onChanged: _setBrush,
              ),
            ]),
          ),
          // Above the minimap: on small screens the open controls reach down over it.
          if (_dockMoreOpen)
            Positioned.fill(
              child: CustomSingleChildLayout(
                delegate: _DockMoreMenuLayout(
                  button: _dockMoreAnchorRect,
                  dock: _dockRect,
                  position: toolPosition,
                  safePadding: EdgeInsets.fromLTRB(leftSafe, topSafe, rightSafe, bottomSafe),
                  textDirection: Directionality.of(context),
                ),
                child: _styleRegion(DockMoreOptionsPopover(
                  onAddImage: () => unawaited(_addImages()),
                  onEmbeds: () => _openInspector(InspectorSection.embeds),
                  floatingPaletteVisible: _settings.floatingPaletteVisible,
                  onFloatingPaletteChanged: (visible) => unawaited(_setFloatingPaletteVisible(visible)),
                )),
              ),
            )
          else if (popoverOpen)
            Positioned(
              left: leftSafe + (toolPosition == ToolPosition.left ? dockReach : 0),
              right: rightSafe + (toolPosition == ToolPosition.right ? dockReach : 0),
              top: topDockTop + (toolPosition == ToolPosition.top ? dockReach : 0),
              bottom: bottomSafe + (toolPosition == ToolPosition.bottom ? dockReach : 0),
              child: Align(
                alignment: switch (toolPosition) {
                  ToolPosition.left => Alignment.topLeft,
                  ToolPosition.right => Alignment.topRight,
                  ToolPosition.top => Alignment.topCenter,
                  ToolPosition.bottom => Alignment.bottomCenter,
                },
                child: _styleRegion(popover),
              ),
            ),
          if (_brushTool && !popoverOpen && _hintOpen(toolHintId))
            Positioned(
              left: leftSafe + (toolPosition == ToolPosition.left ? dockReach + 8 : 8),
              right: rightSafe + (toolPosition == ToolPosition.right ? dockReach + 8 : 8),
              bottom: bottomSafe + (toolPosition == ToolPosition.bottom ? dockReach + 18 : 16),
              child: Align(
                alignment: Alignment.bottomCenter,
                child: _quietLayer(OneTimeHint(
                  key: toolHintKey,
                  text: toolHintText,
                  onDismiss: () => _dismissHint(toolHintId),
                )),
              ),
            ),
          if (_inspector case final section?)
            Positioned(
              top: 0,
              bottom: 0,
              right: rtl && viewport.width >= 720 ? null : 0,
              left: !rtl && viewport.width >= 720 ? null : 0,
              child: DefaultTextEditingShortcuts(
                child: Inspector(
                  section: section,
                  isPages: _spaceKind == core.SpaceKind.pages,
                  wide: viewport.width >= 720,
                  onSection: (next) => setState(() => _inspector = next),
                  onClose: _closeInspector,
                  builder: (s) => _inspectorBody(s, toolPosition),
                ),
              ),
            ),
          if (layerMenu != null && layerItem != null)
            Positioned.fill(
              child: CustomSingleChildLayout(
                delegate: _AnchoredMenuLayout(layerMenu.anchor),
                child: TapRegion(
                  groupId: floatingActionsGroup,
                  onTapOutside: (_) => _dismissLayerMenu(),
                  child: FocusScope(
                    node: _layerMenuFocus,
                    child: LayerMenu(
                      key: const ValueKey('layer-menu'),
                      name: layerItem.name,
                      index: layerItem.layerIndex,
                      count: layerItem.layerCount,
                      note: _layerNote(layerItem),
                      keys: {
                        core.LayerStep.top: _keyText(AppShortcuts.layerTop),
                        core.LayerStep.up: _keyText(AppShortcuts.layerUp),
                        core.LayerStep.down: _keyText(AppShortcuts.layerDown),
                        core.LayerStep.bottom: _keyText(AppShortcuts.layerBottom),
                      },
                      onStep: (step) => _reorderEmbed(layerItem.id, step),
                    ),
                  ),
                ),
              ),
            ),
          if (_embedAnnouncement.isNotEmpty)
            Positioned(
              top: 0,
              left: 0,
              child: Semantics(
                container: true,
                liveRegion: true,
                label: _embedAnnouncement,
                child: const SizedBox(width: 1, height: 1),
              ),
            ),
          if (_toast case final toast?)
            PositionedDirectional(
              top: toolPosition == ToolPosition.top
                  ? zoomTop
                  : topSafe + CanvasTopBar.actionSize + 8,
              start: rtl
                  ? rightSafe + (toolPosition == ToolPosition.right ? dockReach : 0)
                  : leftSafe + (toolPosition == ToolPosition.left ? dockReach : 0),
              end: rtl
                  ? leftSafe + (toolPosition == ToolPosition.left ? dockReach : 0)
                  : rightSafe + (toolPosition == ToolPosition.right ? dockReach : 0),
              child: Align(
                alignment: AlignmentDirectional.topStart,
                child: CanvasToast(
                  key: const ValueKey('canvas-toast'),
                  token: toast.id,
                  message: toast.message,
                  actionLabel: toast.actionLabel,
                  onAction: toast.onAction,
                  progress: toast.progress,
                  duration: toast.duration,
                  onDismiss: () => setState(() => _toast = null),
                ),
              ),
            ),
        ]);
      }),
    )));

    if (widget.onBack == null) return screen;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_handleBack());
      },
      child: screen,
    );
  }
}

class _CanvasInputSink implements InputSink {
  _CanvasInputSink(this._ink, {this.onZoom, this.onPan});

  final InkLayer _ink;
  final VoidCallback? onZoom;
  final void Function(double dx, double dy)? onPan;

  @override
  void cancel() {
    core.cancelStroke();
    _ink.clear();
  }

  @override
  void down(InputSample sample) => core.pointerDown(
    id: BigInt.from(sample.pointer), x: sample.x, y: sample.y,
    pressure: sample.pressure, tUs: BigInt.from(sample.timeUs));

  @override
  void move(InputSample sample) => core.pointerMove(
    id: BigInt.from(sample.pointer), x: sample.x, y: sample.y,
    pressure: sample.pressure, tUs: BigInt.from(sample.timeUs));

  @override
  void up(InputSample sample) => core.pointerUp(
    id: BigInt.from(sample.pointer), tUs: BigInt.from(sample.timeUs));

  @override
  void finish() => core.finishStroke();

  @override
  void pan(double dx, double dy) {
    core.pan(dx: dx, dy: dy);
    onPan?.call(dx, dy);
  }

  @override
  void zoom(double x, double y, double factor) {
    core.zoomAt(x: x, y: y, factor: factor);
    onZoom?.call();
  }
}


class _DockMoreMenuLayout extends SingleChildLayoutDelegate {
  const _DockMoreMenuLayout({
    required this.button,
    required this.dock,
    required this.position,
    required this.safePadding,
    required this.textDirection,
  });

  final Rect? button;
  final Rect? dock;
  final ToolPosition position;
  final EdgeInsets safePadding;
  final TextDirection textDirection;

  static const double _gap = 8.0;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) => BoxConstraints.loose(
    Size(
      math.max(0.0, constraints.maxWidth - safePadding.horizontal),
      math.max(0.0, constraints.maxHeight - safePadding.vertical),
    ),
  );

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final minX = safePadding.left;
    final maxX = math.max(minX, size.width - safePadding.right - childSize.width);
    final minY = safePadding.top;
    final maxY = math.max(minY, size.height - safePadding.bottom - childSize.height);
    final rtl = textDirection == TextDirection.rtl;
    final button = this.button;
    final dock = this.dock;
    if (button == null || dock == null) {
      return switch (position) {
        ToolPosition.top => Offset(rtl ? minX : maxX, minY),
        ToolPosition.bottom => Offset(rtl ? minX : maxX, maxY),
        ToolPosition.left => Offset(minX, minY),
        ToolPosition.right => Offset(maxX, minY),
      };
    }

    final (double x, double y) = switch (position) {
      ToolPosition.top => (rtl ? button.left : button.right - childSize.width, dock.bottom + _gap),
      ToolPosition.bottom => (rtl ? button.left : button.right - childSize.width, dock.top - _gap - childSize.height),
      ToolPosition.left => dock.bottom + _gap + childSize.height <= size.height - safePadding.bottom
          ? (dock.left, dock.bottom + _gap)
          : (dock.right + _gap, button.bottom - childSize.height),
      ToolPosition.right => dock.bottom + _gap + childSize.height <= size.height - safePadding.bottom
          ? (dock.right - childSize.width, dock.bottom + _gap)
          : (dock.left - _gap - childSize.width, button.bottom - childSize.height),
    };
    return Offset(x.clamp(minX, maxX), y.clamp(minY, maxY));
  }

  @override
  bool shouldRelayout(_DockMoreMenuLayout oldDelegate) =>
      button != oldDelegate.button ||
      dock != oldDelegate.dock ||
      position != oldDelegate.position ||
      safePadding != oldDelegate.safePadding ||
      textDirection != oldDelegate.textDirection;
}

List<double>? _xy(core.ScreenPoint? point) => point == null ? null : [point.x, point.y];

/// Places a menu below [anchor], or above it when there is no room, kept 8 px inside the screen.
class _AnchoredMenuLayout extends SingleChildLayoutDelegate {
  const _AnchoredMenuLayout(this.anchor);

  final Rect anchor;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) => constraints.loosen();

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    var y = anchor.bottom + 6;
    if (y + childSize.height > size.height - 8) y = anchor.top - childSize.height - 6;
    return Offset(
      (anchor.center.dx - childSize.width / 2).clamp(8, math.max(8, size.width - childSize.width - 8)),
      y.clamp(8, math.max(8, size.height - childSize.height - 8)),
    );
  }

  @override
  bool shouldRelayout(_AnchoredMenuLayout old) => old.anchor != anchor;
}
