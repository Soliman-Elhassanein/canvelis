import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_directories.dart';
import 'canvas_screen/canvas_screen.dart';
import 'canvas/adapters/rust_engine.dart';
import 'canvas/app/autosave.dart';
import 'canvas/render/vello_texture.dart';
import 'canvas_folder.dart';
import 'canvas/adapters/file_store.dart';
import 'canvas/adapters/local_store.dart';
import 'canvas/adapters/local_store_web.dart' if (dart.library.io) 'canvas/adapters/local_store_io.dart' as platform;
import 'previews.dart';
import 'screens/canvases.dart';
import 'screens/first_run.dart';
import 'screens/new_canvas_screen.dart';
import 'settings.dart';
import 'src/rust/api.dart' as core;
import 'src/rust/frb_generated.dart';
import 'storage_access.dart';
import 'theme/app_scale.dart';
import 'theme/brand.dart';
import 'theme/zoom_route.dart';
import 'trash_store.dart';
import 'updates/app_updates.dart';
import 'updates/update_installer.dart' show StartAction;
import 'updates/update_source.dart' show failUpdateTestStart;

export 'canvas_screen/canvas_screen.dart' show CanvasScreen;

String? launchCanvasPath(List<String> args) =>
    args.isNotEmpty && args.first.isNotEmpty ? args.first : null;

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  if (kIsWeb) {
    await RustLib.init();
    startCanvasSession();
    return;
  }
  await locateAppDirectories();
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

class CanvasStartup {
  const CanvasStartup._(this.autosave, {this.openFailed = false});

  final Autosave? autosave;
  final bool openFailed;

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

  Future<void> _requestStorageAccess() async {
    final navContext = _navigatorKey.currentContext;
    if (navContext != null) await requestStorageAccess(navContext);
  }

  Future<String?> _pickFolder() async {
    await _requestStorageAccess();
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
    if (!CanvasFolder.canSaveIn(picked)) {
      setState(() => _folderError = CanvasFolder.cannotSaveMessage);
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
      if (!CanvasFolder.canSaveIn(updated.canvasFolder!)) {
        throw const SettingsSaveException(CanvasFolder.cannotSaveMessage);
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
      await _activeCanvasFlush?.call();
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
      if (!CanvasFolder.canSaveIn(folderPath)) {
        await _requestStorageAccess();
        if (!mounted) return;
        if (!CanvasFolder.canSaveIn(folderPath)) {
          _showMessage(CanvasFolder.cannotSaveMessage);
          return;
        }
      }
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
        onRegisterQuitFlush: (flush) {
          if (flush != null || (_activeSession ?? activeSession) == activeSession) _activeCanvasFlush = flush;
        },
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
