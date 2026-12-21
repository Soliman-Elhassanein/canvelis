import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb, kReleaseMode;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import 'canvas/adapters/rust_engine.dart';
import 'canvas/app/autosave.dart';
import 'canvas/app/canvas_controller.dart';
import 'canvas/app/ports.dart';
import 'canvas/app/values.dart';
import 'canvas/render/embed_images.dart';
import 'canvas/render/flutter_presenter.dart';
import 'canvas/render/frame_presenter.dart';
import 'canvas/render/renderer_policy.dart';
import 'canvas/render/vello_texture.dart';
import 'canvas_feed.dart';
import 'canvas_prefs.dart';
import 'canvas_folder.dart';
import 'canvas/adapters/file_store.dart';
import 'embeds/embed_clipboard.dart';
import 'embeds/embed_drop.dart';
import 'embeds/embeds_list.dart';
import 'embeds/floating_layer.dart';
import 'embeds/image_actions.dart';
import 'embeds/image_intake.dart';
import 'embeds/minimized_button.dart';
import 'export/export_runner.dart';
import 'export/open_export.dart';
import 'input.dart';
import 'ink_layer.dart';
import 'canvas/adapters/local_store.dart';
import 'canvas/adapters/local_store_web.dart' if (dart.library.io) 'canvas/adapters/local_store_io.dart' as platform;
import 'previews.dart';
import 'records.dart';
import 'screens/bookmarks_sheet.dart';
import 'screens/brush_cursor.dart';
import 'keyboard_shortcuts.dart';
import 'screens/canvas_commands.dart';
import 'screens/canvas_controls.dart';
import 'screens/canvas_layout.dart';
import 'screens/canvas_overlays.dart';
import 'screens/canvas_pointers.dart';
import 'screens/canvas_pulls.dart';
import 'screens/canvas_shortcuts.dart';
import 'screens/canvas_toast.dart';
import 'screens/floating_palette.dart';
import 'screens/canvas_dock.dart';
import 'screens/depth_gauge.dart';
import 'screens/canvas_options_sheet.dart';
import 'screens/canvases.dart';
import 'screens/command_bar.dart';
import 'screens/first_run.dart';
import 'screens/hold_to_paste.dart';
import 'screens/live_announcer.dart';
import 'screens/inspector.dart';
import 'screens/minimap.dart';
import 'screens/new_canvas_screen.dart';
import 'screens/pages_panel.dart';
import 'screens/pen_setup.dart';
import 'screens/paper_images.dart';
import 'screens/tool_controls.dart';
import 'screens/unsaved_leave_dialog.dart';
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
  if (kIsWeb) {
    await RustLib.init();
    startCanvasSession();
    return;
  }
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

Future<FileStore> openCanvasAtPath(
  String path, {
  String? journalDirectory,
  void Function(core.SaveStatus status)? onSaveOutcome,
}) async {
  final messenger = GlobalKey<ScaffoldMessengerState>();
  late final FileStore session;
  session = FileStore(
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
      final session = FileStore(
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
      return CanvasStartup._(Autosave(store, supported: store.supported, onFailure: onSaveFailure));
    }
    try {
      await store.open(saved);
      return CanvasStartup._(Autosave(store, supported: store.supported, onFailure: onSaveFailure));
    } catch (error, stack) {
      developer.log('Opening the saved canvas failed; it is kept and this session stays in memory',
        error: error, stackTrace: stack);
      return const CanvasStartup._(null, openFailed: true);
    }
  }
}

void startCanvasSession() {
  const RustEngine().loadBlank();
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
  FileStore? _activeSession;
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

  FileStore _newSession() {
    late final FileStore session;
    session = FileStore(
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
      final status = await FileStore.inspect(bytes);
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
      await session.createAt(nextPath, config: config);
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
      builder: (context, child) => VelloGlCollector(
        child: AppScaleWrapper(
          scale: _settings.uiScale,
          child: child ?? const SizedBox.shrink(),
        ),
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
    builder: (context, child) => VelloGlCollector(child: child ?? const SizedBox.shrink()),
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
    this.presenter,
    this.engine,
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
  /// Makes the presenter that puts frames on screen. It draws pinned images from `images`, which
  /// the screen shares with its image panels.
  final FramePresenter Function(EmbedImages images)? presenter;

  /// Wraps the engine the screen edits through, such as with a recorder in tests.
  final CanvasEngine Function(CanvasEngine engine)? engine;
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

class _CanvasScreenState extends State<CanvasScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  /// A save on quit gets this long before the app closes without waiting for it.
  static const _quitSaveTimeout = Duration(seconds: 5);

  static const _rust = RustEngine();
  late final CanvasEngine _engine = widget.engine?.call(_rust) ?? _rust;
  late final _controller = CanvasController(_engine, autosave: widget.autosave);
  late final CanvasInput _input;
  late final CanvasFeed _feed;
  late final _images = EmbedImages((id) => _rust.imageAssetBytes(id));
  static final _rendererPolicy = RendererPolicy.fromEnvironment();
  late final FramePresenter _presenter = widget.presenter?.call(_images) ?? _rendererPolicy.createPresenter(
    onChange: () {
      if (mounted) setState(() {});
    },
    embeds: _images,
    onRetainedAcks: (acks) => core.acknowledgeRetainedTiles(acks: acks),
  );
  TilePictures? get _pictures => switch (_presenter) {
    final TilePictures pictures => pictures,
    _ => null,
  };
  DirectVelloTiles? get _direct => switch (_pictures?.vello) {
    final DirectVelloTiles direct => direct,
    _ => null,
  };
  late final RunRecords _records;
  late final InkLayer _ink;
  late final _prefs = CanvasPrefs(
    widget.settings ?? const DeviceSettings(),
    highlighting: () => _tool == core.Tool.highlight,
    writers: () => (enqueue: widget.onEnqueueSettings, update: widget.onUpdateSettings),
  );
  DeviceSettings get _settings => _prefs.settings;
  late final Ticker _ticker;
  bool _inkWanted = false;
  core.Tool get _tool => _controller.tool.bridge;
  bool get _handSelected => _controller.handSelected;
  late final _tools = ToolControls(
    controller: _controller,
    prefs: _prefs,
    tool: () => _tool,
    handSelected: () => _handSelected,
    inkSelected: () => _selectionHasInk && _controller.selectionCount > 0,
    activate: _activateTool,
    brushChanged: () {
      _applyBrushes();
      _syncInk();
    },
    feelChanged: ({required prediction}) {
      _applyStrokeFeel();
      if (prediction) unawaited(_ink.setPrediction(_prefs.prediction));
    },
    overlapChanged: (overlap) {
      _presenter.overlap = overlap;
      _rust.invalidateTiles();
      _feed.invalidatePresentation();
    },
  )..addListener(() {
      if (mounted) setState(() {});
    });
  late final _hold = HoldToPaste(
    canPaste: () async {
      final internal = _controller.canPaste;
      return internal || (_intake.external && await EmbedClipboard.system.canPaste(internal: internal));
    },
    stillWanted: () => mounted && !_handSelected && _tool == core.Tool.select &&
        ModalRoute.of(context)?.isCurrent != false,
    open: (at) async {
      _cancelInput();
      final canvas = _stackKey.currentContext!.findRenderObject()! as RenderBox;
      if (await showPasteMenu(context, canvas, at) && mounted) await _paste(at);
    },
  );
  final _stackKey = GlobalKey();
  final _screenFocus = FocusNode(debugLabel: 'canvas');
  final _announcer = LiveAnnouncer();
  final _pointers = CanvasPointers();
  final _toasts = CanvasToasts();
  late final _intake = ImageIntake(
    controller: _controller,
    imageCount: () => _rust.listEmbeds().length,
    alive: () => mounted,
    announce: _announce,
    toast: _toasts.show,
    hideProgress: _toasts.hideProgress,
    added: (ids) {
      _activateTool(core.Tool.select);
      _controller.selectImages(ids);
      _refreshSpace();
    },
    pastedHere: (
      prepare: () {
        if (_handSelected || _tool != core.Tool.select) _tools.select(core.Tool.select);
      },
      done: () {
        _imageUi.clearFocus();
        _screenFocus.requestFocus();
        _tools.close();
      },
    ),
  );

  late final _imageUi = CanvasImageActions(
    controller: _controller,
    list: _rust.listEmbeds,
    announce: _announce,
    toast: _toasts.show,
    navigate: _runNavigation,
    selectTool: () => _activateTool(core.Tool.select),
    focusCanvas: _screenFocus.requestFocus,
    closeInspector: _closeInspector,
    closeStyle: _tools.close,
    keyText: _keyText,
    viewport: () => _feed.viewport,
  )..addListener(() {
      if (mounted) setState(() {});
    });

  final _bookmarkNameFocus = FocusNode(debugLabel: 'bookmark name');

  /// The open inspector section, or null when it's closed.
  InspectorSection? _inspector;

  bool _backHidden = false;
  bool _settingsHidden = false;
  ui.Rect? _selectionBox;

  /// An image is selected: Pen and Highlighter switch tools instead of restyling, as they would
  /// change no ink.
  bool _selectionHasEmbed = false;
  bool _selectionHasInk = false;
  final _toolbar = GlobalKey();
  final _dockKey = GlobalKey();
  final _dockMoreAnchor = GlobalKey();
  final _paletteSurface = GlobalKey();
  bool _penPopupRequested = false;
  bool _leaving = false;
  ToolPosition? _localToolPosition;
  bool get _lockZoom => _input.lockZoom;
  bool get _lockPan => _input.lockPan;
  bool _minimapExpanded = false;
  final _minimapSnapshots = MinimapSnapshots();
  late final _paperImages = PaperImages(
    bytesOf: _rust.imageAssetBytes,
    coverId: () => _rust.canvasSpaceInfo().cover.imageAssetId,
    onLoaded: () {
      if (mounted) setState(() {});
    },
  );
  core.SpaceKind _spaceKind = core.SpaceKind.infinite;
  bool _infiniteZoom = false;
  int _activePageIndex = 0;
  int _pageCount = 0;
  double _uiScale = defaultUiScale;

  /// Bumps whenever pages, paper or the active page may have changed, so open inspector
  /// sections reread the core.
  int _spaceRevision = 0;
  final _pagePull = PagePull();
  final _pinchExit = PinchExit();

  void _claimKeyboardFocusAfterFirstFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _screenFocus.requestFocus();
    });
  }

  @override
  void initState() {
    super.initState();
    unawaited(EmbedClipboard.systemAvailable().then((available) {
      if (mounted && available) setState(() => _intake.external = true);
    }));
    _claimKeyboardFocusAfterFirstFrame();
    for (final shown in [_announcer, _toasts]) {
      shown.addListener(() {
        if (mounted) setState(() {});
      });
    }
    _rust.invalidateTiles();
    final spaceInfo = _rust.canvasSpaceInfo();
    _syncSpaceFields(spaceInfo);
    _records = widget.records ?? RunRecords(
      maxLines: const bool.fromEnvironment('CANVELIS_FULL_RUN_RECORDS')
          ? null
          : 4096,
    );
    _ink = InkLayer(_records.nativeSamples);
    _input = CanvasInput(
      _CanvasInputSink(
        _controller,
        _ink,
        pixelRatio: () => _feed.pixelRatio,
        onZoom: _pagePull.reset,
        onPan: (dx, dy) => _pagePull.step(dx, dy,
            active: _spaceKind == core.SpaceKind.pages && !_lockPan,
            viewportHeight: _feed.viewport?.height,
            handPanning: _input.handPanning),
      ),
      palmRejection: _settings.palmRejection,
      fingerToPan: _settings.fingerToPan,
      notifyFirstPen: widget.settings != null && !_settings.penPopupShown,
      onFirstPenLift: _onFirstPenLift,
      onPanEnd: _handlePanEnd,
      onPinch: _trackPinchExit,
      onPanCancel: _pagePull.reset,
    );
    _feed = CanvasFeed(
      controller: _controller,
      input: _input,
      records: _records,
      ink: _ink,
      presenter: _presenter,
      frameOf: _rust.frame,
      onStrokeStart: () {
        if (_settings.keepHeaderHidden) _backHidden = _settingsHidden = true;
      },
    );
    _controller.start(_settings.selectMode.app);
    _images.onChanged = () {
      if (mounted) setState(() {});
    };
    _presenter.overlap = _settings.highlighterOverlap;
    _applyBrushes();
    _applyStrokeFeel();
    if (widget.inkLayer && InkLayer.enabledByDefault) {
      _inkWanted = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _syncInk());
    }
    SchedulerBinding.instance.addTimingsCallback(_records.timings);
    SchedulerBinding.instance.addTimingsCallback(_feed.inkTimings);
    WidgetsBinding.instance.addObserver(this);
    widget.onRegisterQuitFlush?.call(_flushForQuit);
    _ticker = createTicker((elapsed) {
      _feed.tick(elapsed);
      setState(() {});
    })..start();
    _openDirect();
  }

  void _openDirect() {
    final texture = _direct?.texture;
    if (texture == null) return;
    unawaited(texture.open().catchError((Object error, StackTrace stack) {
      FlutterError.reportError(FlutterErrorDetails(exception: error, stack: stack, library: 'vello texture'));
    }));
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
    if (oldWidget.canvasPath != widget.canvasPath || oldWidget.autosave != widget.autosave) {
      _feed.invalidatePresentation();
      _rust.invalidateTiles();
    }
    if (oldWidget.onRegisterQuitFlush != widget.onRegisterQuitFlush) {
      oldWidget.onRegisterQuitFlush?.call(null);
      widget.onRegisterQuitFlush?.call(_flushForQuit);
    }
    if (widget.settings != null && widget.settings != oldWidget.settings) {
      _prefs.adopt(widget.settings!);
      _input.palmRejection = _settings.palmRejection;
      _input.fingerToPan = _settings.fingerToPan;
    }
  }

  void _applyStrokeFeel() {
    _controller.applyStrokeFeel(smoothing: _prefs.smoothing, prediction: _prefs.prediction, nativeInk: _ink.enabled);
  }

  void _applyBrushes() {
    _controller.applyBrushes(
      pen: (color: _settings.penColor, widthPx: _settings.penWidth),
      highlighter: (color: _settings.highlighterColor, widthPx: _settings.highlighterWidth),
    );
  }

  void _onFirstPenLift() {
    if (_penPopupRequested || !mounted) return;
    _penPopupRequested = true;
    unawaited(_prefs.keep(_settings.copyWith(penPopupShown: true)));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(askPenSetup(context, _prefs, _input));
    });
  }

  Future<void> _handleBack() async {
    final onBack = widget.onBack;
    if (onBack == null || _leaving) return;
    _leaving = true;
    try {
      _drainQueue();
      _ink.clear();
      final leave = await _controller.saveBeforeLeaving(
        () async => mounted ? askLeaveUnsaved(context) : null,
        failed: (error, stack, {required retry}) => developer.log(
            retry ? 'Retrying save before leaving canvas failed' : 'Saving before leaving canvas failed',
            error: error,
            stackTrace: stack),
      );
      if (!mounted || !leave) return;
      _prefs.saveWaitingBrushes();
      onBack();
    } finally {
      _leaving = false;
    }
  }

  void _endCanvasGesture() {
    _hold.cancel();
    _drainQueue();
    _ink.clear();
  }

  void _handlePanEnd() {
    if (!_pagePull.end(active: _spaceKind == core.SpaceKind.pages && !_lockPan)) return;
    _controller.appendPage();
    if (mounted &&
        SchedulerBinding.instance.schedulerPhase != SchedulerPhase.persistentCallbacks) {
      setState(() {});
    }
  }

  void _runNavigation(bool Function() action) {
    _endCanvasGesture();
    _pagePull.reset();
    if (action()) setState(() {});
  }

  void _handleHome() => _runNavigation(_controller.home);

  void _handleFitAll() => _runNavigation(_controller.fitAll);

  void _handleFitPage() => _runNavigation(() =>
      _controller.fitPage(pages: _spaceKind == core.SpaceKind.pages, activePage: _activePageIndex));

  void _handleFitWidth() => _runNavigation(() =>
      _controller.fitWidth(pages: _spaceKind == core.SpaceKind.pages, activePage: _activePageIndex));

  void _stepPage(int delta) => _runNavigation(() => _controller.stepPage(delta,
      pages: _spaceKind == core.SpaceKind.pages, activePage: _activePageIndex, pageCount: _pageCount));

  void _syncSpaceFields(core.CanvasSpaceInfo info) {
    _spaceKind = info.spaceKind;
    _infiniteZoom = info.infiniteZoom;
    _activePageIndex = info.activePageIndex;
    _pageCount = info.pageCount;
    if (_presenter case final ScreenStyle style) {
      style
        ..pageWidthMm = info.pageWidthMm
        ..pageHeightMm = info.pageHeightMm;
    }
  }

  /// Rereads pages, paper and bookmarks after they may have changed.
  void _refreshSpace() {
    _pagePull.reset();
    _bookmarkNames = _readBookmarkNames();
    if (mounted) {
      setState(() {
        _spaceRevision++;
        _syncSpaceFields(_rust.canvasSpaceInfo());
      });
    }
  }

  void _openInspector(InspectorSection section) {
    _tools.close();
    setState(() => _inspector = section);
  }

  void _closeInspector() {
    if (_inspector == null) return;
    _imageUi.layerMenu = null;
    setState(() => _inspector = null);
  }

  Widget _inspectorBody(InspectorSection section, ToolPosition toolPosition) {
    switch (section) {
      case InspectorSection.paper || InspectorSection.cover:
        return canvasOptionsSection(
          engine: _rust,
          canvasTitle: widget.title,
          assetImages: _paperImages.images,
          onMutated: () {
            _controller.edited();
            _refreshSpace();
          },
          revision: _spaceRevision,
          pickImagePath: widget.pickImageFile,
          cover: section == InspectorSection.cover,
        );
      case InspectorSection.pages:
        return pagesSection(
          controller: _controller,
          engine: _rust,
          canvasTitle: widget.title,
          assetImages: _paperImages.images,
          onMutated: _refreshSpace,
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
          items: _rust.listEmbeds(),
          images: _images,
          onGoTo: _imageUi.goTo,
          onState: (id, state) => _imageUi.setFloating(id, state.app),
          onSwitch: _imageUi.switchPlace,
          onLayer: (id, anchor) => _imageUi.toggleLayerMenu(id, _rectInStack(anchor)!),
          onDelete: _imageUi.delete,
        );
      case InspectorSection.bookmarks:
        return bookmarksSection(
          loadBookmarks: _rust.bookmarks,
          nameFocus: _bookmarkNameFocus,
          onSaveBookmark: (name) => _bookmarksChanged(_controller.saveBookmark(name)),
          onRenameBookmark: (index, newName) => _bookmarksChanged(_controller.renameBookmark(index, newName)),
          onDeleteBookmark: (index) {
            if (_controller.deleteBookmark(index)) _bookmarksChanged(null);
          },
          onJumpBookmark: _jumpBookmark,
        );
    }
  }

  /// Shows the bookmarks as they are after a change, unless [error] says it did not happen.
  String? _bookmarksChanged(String? error) {
    if (error == null && mounted) setState(() => _bookmarkNames = _readBookmarkNames());
    return error;
  }

  void _openExport() {
    final frame = _feed.lastFrame;
    final viewport = _feed.viewport;
    if (frame == null || viewport == null) return;
    openCanvasExport(context,
        engine: _rust,
        presenter: _presenter,
        frame: frame,
        viewport: viewport,
        pages: _spaceKind == core.SpaceKind.pages,
        prefs: _prefs,
        title: widget.title,
        canvasPath: widget.canvasPath,
        pickLocation: widget.pickExportLocation,
        onToast: _toasts.show,
        onPrefsChanged: () => setState(() {}));
  }

  /// Add image: picks PNG and JPEG files and adds them pinned at the center of the canvas area.
  Future<void> _addImages() async {
    if (_intake.busy) return;
    setState(_tools.clear);
    await _intake.pick();
  }

  void _announce(String text) {
    if (mounted) _announcer.announce(context, text);
  }

  void _deleteSelection() {
    final name = _imageUi.selected == null ? null : _imageUi.item(_imageUi.selected!)?.name;
    final before = _controller.deleteSelection();
    if (before > 0) _feed.invalidatePresentation();
    _selectionChanged(before > 0);
    if (_selectionHasEmbed && _controller.selectionCount < before) {
      _announce(name == null ? 'Selection deleted.' : '$name deleted.');
    }
  }

  String _keyText(KeyboardShortcut shortcut) {
    final keys = AppShortcuts.effective(shortcut, _settings.shortcutOverrides).keys;
    return keys.isEmpty ? '' : AppShortcuts.capNames(keys.first).join('+');
  }

  void _setPaperPattern(core.PaperPattern pattern) {
    final error = setPaperPattern(_rust, pattern, pages: _spaceKind == core.SpaceKind.pages);
    if (error == null) {
      _controller.edited();
      _refreshSpace();
    } else {
      _toasts.show(error);
    }
  }

  void _openCommandBar() {
    _tools.close();
    final pages = _spaceKind == core.SpaceKind.pages;
    final folder = _settings.canvasFolder;
    final open = widget.onOpenPath;
    unawaited(showCommandBar(
      context: context,
      items: canvasCommands(
        bookmarks: _rust.bookmarks(),
        pages: pages,
        images: _imageUi.commands(pages: pages),
        on: CanvasCommandActions(
          jumpBookmark: _jumpBookmark,
          paper: _setPaperPattern,
          embeds: () => _openInspector(InspectorSection.embeds),
          addImage: () => unawaited(_addImages()),
          fitAll: _handleFitAll,
          fitPage: _handleFitPage,
          fitWidth: _handleFitWidth,
          addPage: () {
            _controller.appendPage();
            _refreshSpace();
          },
          previousView: _handleViewBack,
          home: _handleHome,
          addBookmark: _addBookmark,
          toggleMinimap: () => unawaited(_setMinimapVisible(!_settings.minimapVisible)),
          toggleLockZoom: () => _setLockZoom(!_lockZoom),
          toggleLockPan: () => _setLockPan(!_lockPan),
          settings: () => _openInspector(InspectorSection.paper),
        ),
      ),
      search: folder == null || open == null
          ? null
          : canvasSearch(folder, (path) {
              _prefs.saveWaitingBrushes();
              unawaited(open(path));
            }),
    ));
  }

  void _openPagesPanel() => _openInspector(InspectorSection.pages);

  void _handleViewBack() => _runNavigation(_controller.viewBack);

  void _jumpBookmark(int index) => _runNavigation(() => _controller.jumpToBookmark(index));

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
    if (!_lockZoom) _runNavigation(() => _controller.zoomStep(factor));
  }

  void _zoomFromGauge(double log10, {required bool recordHistory}) {
    if (!_lockZoom) {
      _runNavigation(() => _controller.zoomTo(log10, keepHistory: recordHistory));
    }
  }

  ZoomGaugePosition _gaugePosition(ToolPosition toolbar) =>
      (_settings.zoomGaugePosition ?? (Directionality.of(context) == TextDirection.rtl
          ? ZoomGaugePosition.left : ZoomGaugePosition.right)).availableWith(toolbar);

  Future<void> _updateCanvasDisplay(DeviceSettings next) {
    final saved = _prefs.keep(next);
    setState(() {});
    return saved;
  }

  Future<void> _setMinimapVisible(bool visible, {MinimapPosition? corner}) async {
    final saved = _prefs.keep(_settings.copyWith(minimapVisible: visible, minimapCorner: corner));
    setState(() {
      if (!visible) {
        _minimapExpanded = false;
        _minimapSnapshots.clear();
      }
    });
    await saved;
  }

  void _setLockZoom(bool locked) => setState(() => _input.lockZoom = locked);

  void _setLockPan(bool locked) {
    if (locked) _pagePull.reset();
    setState(() => _input.lockPan = locked);
  }

  void _unlockView() => setState(() {
    _input
      ..lockZoom = false
      ..lockPan = false;
  });

  void _beginMinimap(double aspect) {
    _endCanvasGesture();
    _pagePull.reset();
    _tools.close();
    _controller.beginMinimap(aspect);
  }

  void _jumpMinimapNormalized(double nx, double ny) {
    _controller.jumpMinimap(nx, ny);
    setState(() {});
  }

  void _endMinimap() {
    _controller.endMinimap();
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
    final saved = _prefs.setCanvasToolPosition(idHex, pos);
    setState(() {});
    await saved;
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
      await _ink.setPrediction(_prefs.prediction);
    }
    _controller.applyPrediction(_prefs.prediction, nativeInk: _ink.enabled);
    if (mounted) setState(() {});
  }

  void _selectHand() {
    if (!_handSelected) _activateTool(null);
  }

  void _activateTool(core.Tool? tool) {
    _hold.cancel();
    _drainQueue(keepPenContact: true);
    _feed
      ..endQuiet()
      ..firstStrokePointer = null;
    _pinchExit.overscrollPx = 0;
    _pointers.quickSelect = null;
    _controller.activateTool(tool?.app);
    setState(() {
      _pointers
        ..handDragging = false
        ..quickSelectTool = null;
      _tools
        ..clear()
        ..restyleTool = null;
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

  ({Rect? button, Rect? dock}) _measureDockMore() => (button: _rectInStack(_dockMoreAnchor.currentContext), dock: _rectInStack(_dockKey.currentContext));

  Future<void> _setFloatingPaletteVisible(bool visible) async {
    if (visible == _settings.floatingPaletteVisible) return;
    final saved = _prefs.keep(_settings.copyWith(floatingPaletteVisible: visible));
    setState(() {});
    await saved;
  }

  void _undo() => _afterHistory(_controller.undo());

  void _redo() => _afterHistory(_controller.redo());

  void _afterHistory(bool stepped) {
    if (!stepped) return;
    _feed.invalidatePresentation();
    _pagePull.reset();
    setState(() {
      _spaceRevision++;
      _bookmarkNames = _readBookmarkNames();
    });
    _tools.close();
  }

  void _selectionChanged(bool changed) {
    if (!changed) return;
    setState(() {});
    _tools.close();
  }

  void _cloneSelection() {
    final before = _selectionHasEmbed ? _rust.listEmbeds().length : null;
    _selectionChanged(_controller.cloneSelection());
    if (before != null && _rust.listEmbeds().length > before) _announce('Selection cloned.');
  }

  void _copySelection() {
    if (!_controller.copySelection()) return;
    if (_intake.external) unawaited(EmbedClipboard.system.copied());
    if (_selectionHasEmbed) _announce('Selection copied.');
  }

  void _cutSelection() {
    final selected = _controller.cutSelection();
    if (selected > 0) _feed.invalidatePresentation();
    _selectionChanged(selected > 0);
    if (_controller.selectionCount < selected) {
      if (_intake.external) unawaited(EmbedClipboard.system.copied());
      if (_selectionHasEmbed) _announce('Selection cut.');
    }
  }

  Future<void> _paste([Offset? at]) {
    final pointer = _pointers.hover;
    return _intake.paste(at ?? (pointer != null && _imageUi.area.contains(pointer) ? pointer : null)
        ?? (_feed.viewport ?? Size.zero).center(Offset.zero));
  }

  void _pointerDown(PointerDownEvent event) {
    if (_imageUi.unfocus()) _screenFocus.requestFocus();
    final settingsOpen = switch (_inspector) {
      InspectorSection.view || InspectorSection.paper || InspectorSection.cover => true,
      _ => false,
    };
    if (settingsOpen && event.buttons & kPrimaryButton != 0) {
      _closeInspector();
      return;
    }
    final press = _pointers.down(event, hand: _handSelected, selectTool: _tool == core.Tool.select);
    if (press == CanvasPress.ignore) return;
    if (press == CanvasPress.quickSelect) {
      final previousTool = _tool;
      _activateTool(core.Tool.select);
      _pointers
        ..quickSelect = event.pointer
        ..quickSelectTool = previousTool;
    }
    if (_pointers.hold(event, hand: _handSelected)) setState(() {});
    _enqueue(event, InputKind.down, _records.nowUs());
    if (press != CanvasPress.quickSelect) _startLongPress(event);
  }

  void _pointerMove(PointerMoveEvent event) {
    final move = _pointers.move(event, lockPan: _lockPan, hand: _handSelected, selectTool: _tool == core.Tool.select);
    if (move.changed) setState(() {});
    if (!move.follow) return;
    _enqueue(event, InputKind.move, _records.nowUs());
    _hold.track(event);
  }

  void _pointerRelease(PointerEvent event) {
    final release = _pointers.release(event);
    if (release.changed) setState(() {});
    if (!release.held) return;
    _enqueue(event, event is PointerUpEvent ? InputKind.up : InputKind.cancel, _records.nowUs());
    if (release.quick) return;
    _hold.track(event);
    if (release.selectHand) _selectHand();
  }

  void _startLongPress(PointerDownEvent event) {
    _hold.cancel();
    final at = event.localPosition;
    final box = _selectionBox;
    final onSelection = box != null && (box.inflate(24).contains(at) || Rect.fromCenter(
      center: box.topCenter.translate(0, -selectionRotateHandle), width: 48, height: 48).contains(at));
    if (_handSelected || _tool != core.Tool.select || onSelection ||
        event.buttons & kMiddleMouseButton != 0 ||
        (!_intake.external && !_controller.canPaste)) {
      return;
    }
    if (event.kind == PointerDeviceKind.touch && _input.gestureFor(InputSample(
      id: 0, kind: InputKind.down, pointer: event.pointer, device: InputDevice.touch,
      x: at.dx, y: at.dy, timeUs: event.timeStamp.inMicroseconds)) != 'draw') {
      return;
    }
    _hold.start(at);
  }

  /// A right-press selection keeps the Select tool for as long as something is selected; when the
  /// selection goes away, the tool the right press interrupted returns on its own. Picking a tool
  /// yourself cancels that return.
  void _maybeRestoreQuickSelectTool() {
    final tool = _pointers.quickSelectTool;
    if (tool == null || _pointers.quickSelect != null || _controller.selectionCount > 0) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _pointers.quickSelectTool != tool || _pointers.quickSelect != null ||
          _pointers.anyHeld || _controller.selectionCount > 0) {
        return;
      }
      _activateTool(tool);
    });
  }

  Map<ShortcutActivator, VoidCallback> get _shortcuts => canvasShortcuts(
    _settings.shortcutOverrides,
    eraser: _settings.eraserMode.tool,
    on: CanvasKeyActions(
      delete: () {
        if (!_imageUi.onKeyboardTarget(_imageUi.delete)) _deleteSelection();
      },
      closeOrClear: _closeOrClear,
      previousView: _handleViewBack,
      fitAll: _handleFitAll,
      stepPage: _stepPage,
      undo: _undo,
      redo: _redo,
      tool: _shortcutTool,
      commandBar: _openCommandBar,
      copy: () {
        if (!_imageUi.onKeyboardTarget((id) => _imageUi.copy(id, cut: false, toSystem: _intake.external))) {
          _copySelection();
        }
      },
      cut: () {
        if (!_imageUi.onKeyboardTarget((id) => _imageUi.copy(id, cut: true, toSystem: _intake.external))) {
          _cutSelection();
        }
      },
      duplicate: () {
        if (!_imageUi.onKeyboardTarget(_imageUi.clone)) _selectionChanged(_controller.cloneSelection());
      },
      paste: () => unawaited(_paste()),
      layer: (step) {
        if ((_imageUi.keyboardTarget ?? _imageUi.selected) case final id?) _imageUi.reorder(id, step);
      },
      nudge: (step) {
        if (!_imageUi.onKeyboardTarget((id) => _imageUi.layerKey.currentState?.step(id, move: step))) {
          _selectionChanged(_controller.nudgeSelection(step.dx, step.dy));
        }
      },
      resize: (step) {
        if (!_imageUi.onKeyboardTarget((id) => _imageUi.layerKey.currentState?.step(id, resize: step))) {
          _selectionChanged(_controller.resizeSelection(step));
        }
      },
    ),
  );

  /// Escape closes the topmost thing open: the Layer menu, image actions or focus, the dock's
  /// controls, then the inspector and the large minimap; else it clears the selection.
  void _closeOrClear() {
    if (_imageUi.layerMenu != null) {
      _imageUi.dismissLayerMenu();
    } else if (_imageUi.actionsFor case final id?) {
      _imageUi.hideActions(id);
    } else if (_imageUi.keyboardTarget != null) {
      _imageUi.focus(null);
      _screenFocus.requestFocus();
    } else if (_tools.anyOpen) {
      _tools.close();
    } else if (_selectionHasEmbed && _controller.selectionCount > 0) {
      setState(() {
        _controller.clearSelection();
        _feed.invalidatePresentation();
      });
    } else if (_inspector != null) {
      _closeInspector();
    } else if (_minimapExpanded) {
      setState(() => _minimapExpanded = false);
    } else {
      setState(() {
        _controller.clearSelection();
        _feed.invalidatePresentation();
      });
    }
  }

  /// The dock and the open style controls; a press anywhere else closes the controls and still
  /// reaches whatever was pressed, so a stroke started on the canvas is drawn. Presses inside a
  /// menu or dialog opened on top, such as the overlap dropdown's list, do not close them.
  Widget _styleRegion(Widget child) =>
      TapRegion(groupId: #drawingStyle, onTapOutside: (_) {
        if (ModalRoute.of(context)?.isCurrent ?? true) _tools.close();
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
    _ink.followPalette(bounds);
  }

  Rect? _rectInStack(BuildContext? context) {
    final box = context?.findRenderObject() as RenderBox?;
    final stackBox = _stackKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || stackBox == null || !box.hasSize || !stackBox.hasSize) return null;
    return box.localToGlobal(Offset.zero, ancestor: stackBox) & box.size;
  }

  void _measureToolbar() {
    final box = _toolbar.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    _ink.followCanvasTop(box.localToGlobal(Offset(0, box.size.height)).dy);
  }

  void _enqueue(PointerEvent event, InputKind kind, int arrivalUs) => _feed.enqueue(event, kind, arrivalUs,
      refreshHz: View.of(context).display.refreshRate, prediction: _prefs.prediction, hand: _handSelected);

  /// Ends any live gesture and applies the queued edits now, instead of at the next frame.
  void _drainQueue({bool keepPenContact = false}) {
    _pointers.dropMiddle();
    _feed.drain(keepPenContact: keepPenContact);
  }

  @override
  void didHaveMemoryPressure() {
    if (_pictures case final pictures?) {
      pictures.vello?.relieve();
      pictures.composer?.relieve();
      pictures.relieve();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final away = state != AppLifecycleState.resumed;
    _feed.pause(away: away);
    if (away) {
      _drainQueue();
      unawaited(_controller.flush());
    }
  }

  /// The awaitable quit boundary: queued edits are applied and persisted before the app
  /// closes. A failed or stalled save never blocks closing.
  Future<void> _flushForQuit() async {
    _drainQueue();
    try {
      await _controller.flush().timeout(_quitSaveTimeout);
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
    valueListenable: _feed.quiet,
    builder: (context, quiet, child) => AnimatedOpacity(
      opacity: quiet ? opacity : 1,
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : Duration(milliseconds: quiet ? 120 : 200),
      child: IgnorePointer(ignoring: quiet, child: child),
    ),
    child: child,
  );

  /// Drops queued input and the stroke in progress, as if every pointer had lifted.
  void _cancelInput() {
    _pointers.dropMiddle();
    _feed.cancel();
  }

  /// Bookmark names for the gauge's flags, refreshed when bookmarks change rather than every frame.
  late List<String> _bookmarkNames = _readBookmarkNames();

  List<String> _readBookmarkNames() => [for (final b in _rust.bookmarks()) b.name];

  bool get _pinchExitAllowed => widget.onBack != null && !_lockZoom && !_infiniteZoom;

  void _trackPinchExit(double oldDistance, double newDistance) {
    if (_pinchExitAllowed) _pinchExit.track(oldDistance, newDistance, atMin: _rust.zoomGauge().atMin);
  }

  void _finishPinchExit(List<InputSample> samples) {
    if (!_pinchExit.finish(samples, touching: _input.touching)) return;
    _dismissHint('pinchExit');
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_handleBack());
    });
  }

  void _dismissHint(String id) {
    if (_prefs.dismissHint(id)) setState(() {});
  }

  double get _brushCursorDiameter => isEraserTool(_tool) ? eraserCursorDiameterPx : _prefs.brushWidth;

  bool get _brushTool => !_handSelected && (_tool == core.Tool.draw || _tool == core.Tool.highlight);

  @override
  void dispose() {
    widget.onRegisterQuitFlush?.call(null);
    _hold.cancel();
    _intake.cancel();
    _announcer.dispose();
    _toasts.dispose();
    _pointers.dispose();
    _screenFocus.dispose();
    _imageUi.dispose();
    _tools.dispose();
    _bookmarkNameFocus.dispose();
    _prefs.dispose();
    WidgetsBinding.instance.removeObserver(this);
    SchedulerBinding.instance.removeTimingsCallback(_records.timings);
    SchedulerBinding.instance.removeTimingsCallback(_feed.inkTimings);
    _ink.clear();
    _ink.followPalette(null);
    _ink.dispose();
    _ticker.dispose();
    _drainQueue();
    unawaited(_controller.flush());
    _presenter.dispose();
    _images.dispose();
    _feed.dispose();
    _paperImages.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _maybeRestoreQuickSelectTool();
    final screen = CallbackShortcuts(bindings: _shortcuts, child: Focus(focusNode: _screenFocus, autofocus: true, child: Scaffold(
      backgroundColor: BrandTokens.of(context).surface,
      body: LayoutBuilder(builder: (context, constraints) {
        final viewport = Size(constraints.maxWidth, constraints.maxHeight);
        final refreshRate = View.of(context).display.refreshRate;
        final taken = _feed.takeInput(viewport,
            refreshRate: refreshRate, pixelRatio: MediaQuery.devicePixelRatioOf(context));
        _feed.alignTo(_stackKey, View.of(context).devicePixelRatio);
        _finishPinchExit(taken.samples);
        final phone = _imageUi.phone = viewport.width < 600;
        final first = _feed.core(() => _rust.frame(viewport.width, viewport.height, taken.intervalUs));
        final open = first.floatingEmbeds.where((embed) => embed.state == core.FloatingState.open).toList();
        final keep = _imageUi.keptOnPhone(open);
        if (keep != null) _feed.ingest(first);
        final frame = keep == null ? first : _feed.core(() {
          _controller.keepOneFloatingOpen(keep, open.map((embed) => embed.id));
          return _rust.frame(viewport.width, viewport.height, 0);
        });
        if (frame.spaceKind != _spaceKind || frame.pageCount != _pageCount) {
          _feed.invalidatePresentation();
        }
        if (frame.activePageIndex != _activePageIndex || frame.pageCount != _pageCount) _spaceRevision++;
        _spaceKind = frame.spaceKind;
        _activePageIndex = frame.activePageIndex;
        _pageCount = frame.pageCount;
        _pagePull.track(frame);
        _paperImages.need(frame);
        _direct?.texture?.orderAllows = _feed.onDevicePixel && VelloTexture.keepsOrder(frame, liveAbove: true);
        _feed
          ..present(frame, viewport, assets: _paperImages.images, deskColor: BrandTokens.of(context).desk)
          ..record(frame, taken, refreshHz: refreshRate, prediction: _prefs.prediction);
        final visible = _feed.visibleFrame;
        final floatingEmbeds = frame.floatingEmbeds;
        final minimized = floatingEmbeds.where((embed) => embed.state == core.FloatingState.minimized).toList();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          _measureToolbar();
          _measureNativePalette();
          if (mounted) _tools.remeasure(_measureDockMore());
        });

        final toolPosition = _effectiveToolPosition(viewport.width);
        final layout = CanvasChromeLayout(
          viewport: viewport,
          padding: MediaQuery.paddingOf(context),
          toolPosition: toolPosition,
          gaugePosition: _gaugePosition(toolPosition),
          rtl: Directionality.of(context) == TextDirection.rtl,
          minimapVisible: _settings.minimapVisible,
          minimapPosition: _settings.minimapCorner,
          hasMinimized: minimized.isNotEmpty,
          inspectorOpen: _inspector != null,
        );
        final dock = _quietLayer(_styleRegion(CanvasDock(
          position: toolPosition,
          selectedTool: _tool,
          handSelected: _handSelected || _pointers.middlePan != null,
          onSelectHand: _selectHand,
          selectMode: _settings.selectMode,
          eraserMode: _settings.eraserMode,
          canUndo: _controller.canUndo,
          canRedo: _controller.canRedo,
          pen: (_settings.penColor, _settings.penWidth),
          highlighter: (_settings.highlighterColor, _settings.highlighterWidth),
          onSelectTool: _tools.select,
          onHoldTool: _tools.hold,
          onMoreOptions: () => _tools.toggleMore(_measureDockMore),
          moreOptionsOpen: _tools.moreOpen,
          moreOptionsAnchorKey: _dockMoreAnchor,
          dockKey: _dockKey,
          onUndo: _undo,
          onRedo: _redo,
        )));
        final minimapAspect = CanvasMinimapOverlay.aspectForViewport(
          viewport.width,
          viewport.height,
          expanded: _minimapExpanded,
        );
        final minimapSnapshot = _settings.minimapVisible
            ? _minimapSnapshots.takeUpdate((_controller.navigationRevision, minimapAspect, viewport.width, viewport.height),
                (knownInkRev) => _rust.minimapUpdate(minimapAspect, knownInkRev))
            : null;
        final gauge = _rust.zoomGauge();
        final selected = _controller.selectionCount;
        if (selected == 0) _tools.restyleTool = null;
        final popoverOpen = _tools.anyOpen;
        final cursor = canvasCursorFor(
          overlayOpen: _inspector != null || popoverOpen,
          grabbing: _pointers.middlePan != null || (_handSelected && _pointers.handDragging),
          hand: _handSelected,
          selecting: _pointers.quickSelect != null || _tool == core.Tool.select,
          selectMode: _settings.selectMode,
          brush: _tool == core.Tool.draw || _tool == core.Tool.highlight || isEraserTool(_tool),
          brushDiameter: _brushCursorDiameter * _uiScale,
          scale: View.of(context).devicePixelRatio.round().clamp(1, 4),
        );
        final toolHint = toolMenuHint(highlighter: _tool == core.Tool.highlight);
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
        final floatingArea = layout.floatingArea;
        _imageUi.showFrame(floatingEmbeds, area: floatingArea, withoutInspector: layout.areaWithoutInspector,
            selected: oneImage?.id,
            selectedRect: oneImage == null
                ? null
                : Rect.fromLTWH(oneImage.rect[0], oneImage.rect[1], oneImage.rect[2], oneImage.rect[3]));
        final layerItem = _imageUi.layerMenuItem;
        final layerMenu = _imageUi.layerMenu;
        final bar = selectionBox != null && !dragging && !popoverOpen
            ? layout.selectionBar(selectionBox, image: _selectionHasEmbed, oneImage: oneImage != null)
            : null;

        return Stack(key: _stackKey, children: [
          Positioned.fill(child: CanvasPointerSurface(
            pointers: _pointers,
            cursor: cursor.cursor,
            onDown: _pointerDown,
            onMove: _pointerMove,
            onRelease: _pointerRelease,
            onSignal: (event) {
              final arrival = _records.nowUs();
              if (event is PointerScrollEvent) {
                GestureBinding.instance.pointerSignalResolver.register(
                  event, (event) => _enqueue(event, InputKind.wheel, arrival));
              }
            },
            child: CustomPaint(painter: CanvasPainter(
              frame, _presenter, recording: _feed.recording, presentedFrame: visible,
              onGoToEmbed: _imageUi.goTo, textDirection: Directionality.of(context),
            )),
          )),
          if (_direct case final direct? when direct.usedInLastPaint) ...[
            if (direct.texture?.layer case final layer?) Positioned.fill(child: layer),
            if (direct.texture?.floatingLayer case final layer?) Positioned.fill(child: layer),
            if (_feed.recordingAbove case final above?)
              Positioned.fill(child: IgnorePointer(child: CustomPaint(painter: RecordingPainter(above)))),
          ],
          if (_intake.external)
            Positioned.fill(
              child: CanvasImageDropRegion(
                area: popoverOpen || _intake.busy ? Rect.zero : floatingArea,
                paletteBounds: () => _brushTool && _settings.floatingPaletteVisible
                    ? _rectInStack(_paletteSurface.currentContext)
                    : null,
                onDrop: _intake.drop,
              ),
            ),
          if (_spaceKind == core.SpaceKind.pages && _pagePull.overscrollPx > 2.0)
            PagePullSlot(
              layout: layout,
              overscrollPx: _pagePull.overscrollPx,
              lastPageBottomY: _pagePull.lastBottomY,
              lastPageCenterX: _pagePull.centerX,
            ),
          Positioned.fill(
            child: BrushCursorOverlay(
              key: const ValueKey('brush-cursor-overlay'),
              position: _pointers.position,
              kind: cursor.kind,
              diameter: _brushCursorDiameter,
              visible: cursor.kind != null,
            ),
          ),
          Positioned.fill(
            child: FloatingLayer(
              key: _imageUi.layerKey,
              embeds: floatingEmbeds,
              area: floatingArea,
              phone: phone,
              images: _images,
              pixelRatio: _feed.pixelRatio,
              actionsFor: _imageUi.actionsFor,
              focused: _imageUi.focused,
              accepts: (event) => _input.acceptsOffCanvas(InputSample(
                id: 0,
                kind: InputKind.down,
                pointer: event.pointer,
                device: inputDeviceOf(event.kind),
                timeUs: event.timeStamp.inMicroseconds,
              )),
              onMove: _imageUi.move,
              onActions: _imageUi.showActions,
              onFocus: _imageUi.focus,
              onPin: _imageUi.pin,
              onClone: _imageUi.clone,
              onMinimize: (id) => _imageUi.setFloating(id, FloatingImageState.minimized),
              onClose: (id) => _imageUi.setFloating(id, FloatingImageState.closed),
              controls: (child, opacity) => _quietLayer(child, opacity: opacity),
              paletteBounds: _brushTool && _settings.floatingPaletteVisible && _imageUi.actionsFor != null
                  ? _rectInStack(_paletteSurface.currentContext)
                  : null,
              onLayer: _imageUi.toggleLayerMenu,
              composer: _pictures?.composer,
            ),
          ),
          if (layout.showMinimized)
            Positioned(
              right: viewport.width - floatingArea.right,
              bottom: viewport.height - layout.minimizedBottom,
              child: _quietLayer(MinimizedButton(
                items: minimized,
                images: _images,
                onRestore: (id) => _imageUi.setFloating(id, FloatingImageState.open),
                onAllEmbeds: () => _openInspector(InspectorSection.embeds),
              )),
            ),
          Positioned(
            top: layout.topSafe,
            left: layout.leftSafe,
            right: layout.rightSafe,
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
          DockSlot(layout: layout, child: dock),
          if (selectionBox != null && !dragging)
            ...selectionHandleLabels(selectionBox, image: _selectionHasEmbed, selected: selected),
          if (bar != null)
            Positioned(
              left: bar.at.dx,
              top: bar.at.dy,
              child: SelectionActionBar(
                count: selected,
                twoRows: bar.twoRows,
                onClone: _cloneSelection,
                onCut: _cutSelection,
                onCopy: _copySelection,
                onDelete: _deleteSelection,
                hasEmbed: _selectionHasEmbed,
                onFloat: oneImage == null ? null : () => _imageUi.float(oneImage.id),
                onLayer: oneImage == null
                    ? null
                    : () => _imageUi.toggleLayerMenu(oneImage.id, SelectionActionBar.layerButton.shift(bar.at)),
              ),
            ),
          ViewLockSlot(
            layout: layout,
            child: _lockZoom || _lockPan
                ? ViewLockPill(lockZoom: _lockZoom, lockPan: _lockPan, onUnlock: _unlockView)
                : null,
          ),
          if (layout.gaugeVisible) GaugeSlot(
            layout: layout,
            child: _quietLayer(DepthGauge(
              height: layout.gaugeHeight,
              readout: _rust.zoomReadout(),
              gauge: gauge,
              bookmarkNames: _bookmarkNames,
              pageCount: _spaceKind == core.SpaceKind.pages && _pageCount > 0 ? _pageCount : null,
              activePage: _activePageIndex,
              canViewBack: _controller.canViewBack,
              minimapOpen: _settings.minimapVisible,
              zoomLocked: _lockZoom,
              labelsOnLeft: !layout.gaugeOnLeft,
              onJumpBookmark: _jumpBookmark,
              onPage: (page) => _runNavigation(() => _controller.jumpToPage(page)),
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
          if (_pinchExit.overscrollPx > 2.0)
            Positioned.fill(
              child: Center(
                child: PullToAddPageIndicator(
                  overscrollPx: _pinchExit.indicatorPx,
                  reducedMotion: MediaQuery.disableAnimationsOf(context),
                  pullLabel: 'Keep pinching to return to the Desk',
                  readyLabel: 'Let go to return to the Desk',
                  pullSemantics: 'Pinch out to return to the Desk',
                  icon: Icons.grid_view,
                  semanticsKey: const ValueKey('pinch-exit-indicator'),
                ),
              ),
            ),
          if (_prefs.hintOpen('pinchExit') && _pinchExitAllowed && gauge.atMin && _pinchExit.overscrollPx <= 2.0)
            HintSlot(layout: layout, child: _quietLayer(OneTimeHint(
              key: const ValueKey('pinch-exit-hint'),
              text: 'Pinch out to go back to the Desk',
              onDismiss: () => _dismissHint('pinchExit'),
            ))),
          if (minimapSnapshot case final snap?)
            CanvasMinimapOverlay(
              viewportWidth: viewport.width,
              viewportHeight: viewport.height,
              corner: layout.minimapCorner,
              insets: layout.minimapInsets,
              snapshot: snap,
              inkScale: _minimapSnapshots.inkScale,
              inkDx: _minimapSnapshots.inkDx,
              inkDy: _minimapSnapshots.inkDy,
              onRefineInk: () {
                _minimapSnapshots.invalidateInk();
                setState(() {});
              },
              infinitePaperColor: frame.infinitePaper?.paperColor,
              highlighterOverlap: _settings.highlighterOverlap,
              expanded: _minimapExpanded,
              onBeginNavigation: () => _beginMinimap(minimapAspect),
              onJumpNormalized: _jumpMinimapNormalized,
              onEndNavigation: _endMinimap,
              onExpand: () {
                _tools.close();
                setState(() => _minimapExpanded = true);
              },
              onCollapse: () => setState(() => _minimapExpanded = false),
              onFitAll: _handleFitAll,
              onHome: _handleHome,
              onJumpBookmark: _jumpBookmark,
            ),
          Positioned(
            key: const ValueKey('floating-palette-slot'),
            left: layout.paletteInsets.left,
            top: layout.paletteInsets.top,
            width: layout.paletteField.width,
            height: layout.paletteField.height,
            child: Stack(children: [
              FloatingPalette(
                field: layout.paletteField,
                initialPosition: layout.paletteInitialPosition,
                surfaceKey: _paletteSurface,
                visible: _brushTool && _settings.floatingPaletteVisible,
                presets: _prefs.brushPresets,
                color: _prefs.brushColor,
                width: _prefs.brushWidth,
                onChanged: _tools.setBrush,
              ),
            ]),
          ),
          // Above the minimap: on small screens the open controls reach down over it.
          if (_tools.moreOpen)
            DockMoreSlot(
              layout: layout,
              button: _tools.moreButton,
              dock: _tools.dock,
              child: _styleRegion(DockMoreOptionsPopover(
                onAddImage: () => unawaited(_addImages()),
                onEmbeds: () => _openInspector(InspectorSection.embeds),
                floatingPaletteVisible: _settings.floatingPaletteVisible,
                onFloatingPaletteChanged: (visible) => unawaited(_setFloatingPaletteVisible(visible)),
              )),
            )
          else if (popoverOpen)
            ToolControlsSlot(layout: layout, child: _styleRegion(ToolControlsPopover(controls: _tools, tool: _tool))),
          if (_brushTool && !popoverOpen && _prefs.hintOpen(toolHint.id))
            HintSlot.bottom(layout: layout, child: _quietLayer(OneTimeHint(
              key: toolHint.key,
              text: toolHint.text,
              onDismiss: () => _dismissHint(toolHint.id),
            ))),
          if (_inspector case final section?)
            Positioned(
              top: 0,
              bottom: 0,
              right: layout.rtl && layout.wide ? null : 0,
              left: !layout.rtl && layout.wide ? null : 0,
              child: DefaultTextEditingShortcuts(
                child: Inspector(
                  section: section,
                  isPages: _spaceKind == core.SpaceKind.pages,
                  wide: layout.wide,
                  onSection: (next) => setState(() => _inspector = next),
                  onClose: _closeInspector,
                  builder: (s) => _inspectorBody(s, toolPosition),
                ),
              ),
            ),
          if (layerMenu != null && layerItem != null)
            LayerMenuSlot(
              anchor: layerMenu.anchor,
              focus: _imageUi.layerMenuFocus,
              onDismiss: _imageUi.dismissLayerMenu,
              child: LayerMenu(
                key: const ValueKey('layer-menu'),
                name: layerItem.name,
                index: layerItem.layerIndex,
                count: layerItem.layerCount,
                note: _imageUi.layerNote(layerItem, pages: _spaceKind == core.SpaceKind.pages),
                keys: {
                  core.LayerStep.top: _keyText(AppShortcuts.layerTop),
                  core.LayerStep.up: _keyText(AppShortcuts.layerUp),
                  core.LayerStep.down: _keyText(AppShortcuts.layerDown),
                  core.LayerStep.bottom: _keyText(AppShortcuts.layerBottom),
                },
                onStep: (step) => _imageUi.reorder(layerItem.id, step.app),
              ),
            ),
          if (_announcer.text.isNotEmpty) LiveRegion(text: _announcer.text),
          if (_toasts.shown case final toast?) CanvasToastSlot(layout: layout, child: toast),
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
  _CanvasInputSink(this._controller, this._ink, {required this.pixelRatio, this.onZoom, this.onPan});

  final CanvasController _controller;
  final InkLayer _ink;
  final double Function() pixelRatio;
  final VoidCallback? onZoom;
  final void Function(double dx, double dy)? onPan;
  final _steps = DevicePixelPan();

  @override
  void cancel() {
    _controller.cancelStroke();
    _ink.clear();
  }

  @override
  void down(InputSample sample) => _controller.pointerDown(_point(sample));

  @override
  void move(InputSample sample) => _controller.pointerMove(_point(sample));

  @override
  void up(InputSample sample) => _controller.pointerUp(sample.pointer, sample.timeUs);

  @override
  void finish() => _controller.finishStroke();

  @override
  void pan(double dx, double dy) {
    final (x, y) = _steps.take(dx, dy, pixelRatio(), camera: _controller.navigationRevision);
    if (x != 0 || y != 0) _controller.pan(x, y);
    _steps.moved(_controller.navigationRevision);
    onPan?.call(dx, dy);
  }

  @override
  void zoom(double x, double y, double factor) {
    _controller.zoomAt(x, y, factor);
    onZoom?.call();
  }

  static PointerSample _point(InputSample sample) =>
      PointerSample(pointer: sample.pointer, x: sample.x, y: sample.y, pressure: sample.pressure, timeUs: sample.timeUs);
}
