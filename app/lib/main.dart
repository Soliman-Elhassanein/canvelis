import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show LicenseRegistry, TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:val_latex_flutter/val_latex_flutter.dart' show registerValLatexLicenses;

import 'app_directories.dart';
import 'canvas_screen/canvas_screen.dart';
import 'canvas/adapters/rust_engine.dart';
import 'canvas/adapters/web_blocking.dart';
import 'canvas/app/autosave.dart';
import 'canvas/render/vello_texture.dart';
import 'canvas_folder.dart';
import 'extensions/host.dart';
import 'extensions/runtime/runtime.dart';
import 'extensions/store.dart';
import 'kit/dialog.dart';
import 'library_paths.dart';
import 'licences.dart';
import 'canvas/adapters/failure_log.dart';
import 'canvas/adapters/canvas_save_exception.dart';
import 'canvas/adapters/file_store.dart';
import 'canvas/adapters/local_store_web.dart' if (dart.library.io) 'canvas/adapters/local_store_io.dart' as platform;
import 'previews.dart';
import 'screens/canvas_toast.dart';
import 'screens/canvases.dart';
import 'screens/first_run.dart';
import 'screens/desktop_window.dart';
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
  if (includesBlocking) {
    if (supportsBlocking) {
      final directory = Platform.isIOS
          ? await appDirectoriesChannel.invokeMethod<String>('websiteDirectory')
          : platform.dataDirectory();
      if (directory != null) await webBlocking.load(directory);
    }
  }
  LicenseRegistry.addLicense(bundledLicences);
  registerValLatexLicenses();
  startFailureLog();
  final (updates, startAction) = await AppUpdates.start();
  if (startAction == StartAction.exitNow) exit(0);
  if (failUpdateTestStart) exit(1);
  await RustLib.init();
  logRustPanics();
  final store = SettingsStore();
  final path = launchCanvasPath(args);
  if (path != null) {
    await openCanvasAtPath(File(path).absolute.path, settingsStore: store);
    return;
  }
  final settings = await store.load();
  updates?.autoUpdate = settings.autoUpdate;
  runApp(CanvelisApp(
    initialSettings: settings,
    settingsStore: store,
    updates: updates,
  ));
}

const _openUnreadableMessage =
    "Couldn't open your saved ink. The file was kept for recovery. "
    "New edits won't be saved in this session.";
const _openNotFoundMessage =
    "Couldn't find that canvas file. New edits won't be saved in this session.";

Future<FileStore> openCanvasAtPath(
  String path, {
  String? journalDirectory,
  SettingsStore? settingsStore,
  void Function(core.SaveStatus status)? onSaveOutcome,
}) async {
  final toasts = CanvasToasts();
  final selected = (await settingsStore?.load())?.canvasFolder;
  final pdfRoot = selected != null && LibraryPaths.isInsideOrSame(selected, path) ? selected : null;
  late final FileStore session;
  session = FileStore(
    journalDirectory: journalDirectory,
    onCopied: () => _runCanvasApp(
      settingsStore: settingsStore,
      autosave: session.autosave,
      toasts: toasts,
      title: CanvasFolder.titleFromPath(session.path!),
      canvasIdHex: canvasIdToHex(session.canvasId!),
      canvasPath: session.path,
      pdfRoot: pdfRoot,
    ),
    onSaveOutcome: (status) {
      if (status == core.SaveStatus.saved) toasts.clearSaveFailure();
      onSaveOutcome?.call(status);
    },
    onSaveFailure: (error, stack) {
      _showSaveFailure(toasts, error, stack, session);
    },
  );
  final result = await session.openPath(path);
  final opened = result == CanvasOpenResult.opened;
  final title = CanvasFolder.titleFromPath(path);
  final canvasIdHex = session.canvasId != null ? canvasIdToHex(session.canvasId!) : null;
  _runCanvasApp(
    settingsStore: settingsStore,
    autosave: opened ? session.autosave : null,
    toasts: toasts,
    openFailureMessage: switch (result) {
      CanvasOpenResult.opened => null,
      CanvasOpenResult.notFound => _openNotFoundMessage,
      CanvasOpenResult.unreadable => _openUnreadableMessage,
    },
    title: title,
    canvasIdHex: canvasIdHex,
    canvasPath: session.path ?? path,
    pdfRoot: pdfRoot,
  );
  return session;
}

void _showSaveFailure(
  CanvasToasts toasts,
  Object error,
  StackTrace stack,
  FileStore session,
) {
  logFailure('Saving the canvas failed', error, stack);
  final status = error is CanvasSaveException ? error.status : null;
  final copyMessage = switch (status) {
    _ when session.copyRequested => "Couldn't save the copy. Your ink is still here.",
    core.SaveStatus.replaced || core.SaveStatus.modified || core.SaveStatus.conflict =>
      'This canvas changed elsewhere.',
    core.SaveStatus.gone when File(session.path!).parent.existsSync() => 'This canvas was moved or deleted.',
    _ => null,
  };
  toasts.saveFailed(copyMessage == null ? session.flush : session.saveCopy, copyMessage: copyMessage);
}

void _runCanvasApp({
  required SettingsStore? settingsStore,
  required Autosave? autosave,
  required CanvasToasts toasts,
  String? openFailureMessage,
  String title = 'Canvas',
  String? canvasIdHex,
  String? canvasPath,
  String? pdfRoot,
}) {
  runApp(SpikeApp(
    settingsStore: settingsStore,
    autosave: autosave,
    toasts: toasts,
    title: title,
    canvasIdHex: canvasIdHex,
    canvasPath: canvasPath,
    pdfRoot: pdfRoot,
  ));
  if (openFailureMessage != null) toasts.show(openFailureMessage);
}

void startCanvasSession() {
  RustEngine().loadBlank();
  runApp(const SpikeApp());
}

class CanvelisApp extends StatefulWidget {
  const CanvelisApp({
    super.key,
    required this.initialSettings,
    required this.settingsStore,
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
  late final _extensions = ExtensionHost(
    runtime: platformExtensionRuntime(),
    store: ExtensionStore(directory: widget.settingsStore.directory),
  );
  final _toasts = CanvasToasts();
  final _canvasRoutes = CanvasRoutes();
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

  LibrarySearch? _index;

  void _watchLibrary(String? folder) {
    _index?.dispose();
    _index = folder == null || folder.isEmpty ? null : (LibrarySearch(folder)..start());
  }

  AppLifecycleListener? _exitListener;
  bool _confirmingExit = false;
  Future<void> Function()? _activeCanvasFlush;

  @override
  void initState() {
    super.initState();
    unawaited(_extensions.open());
    final folder = _settings.canvasFolder;
    if (folder != null && folder.isNotEmpty) {
      _rootMissing = !_isFolderReadable(folder);
    }
    _watchLibrary(folder);
    _exitListener = AppLifecycleListener(onResume: () => _index?.refresh(), onExitRequested: _handleExitRequest);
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
          final choice = askKit(
            navContext,
            key: const ValueKey('exit-confirm-dialog'),
            title: const Text('Close Canvelis?'),
            content: Text(
              _activeSession != null
                  ? 'Your canvas will be saved before closing.'
                  : 'Are you sure you want to close Canvelis?',
            ),
            yes: 'Close',
            yesKey: const ValueKey('exit-confirm-button'),
            noKey: const ValueKey('exit-cancel-button'),
          );
          if (await _exitChoice(choice) != true) return ui.AppExitResponse.cancel;
          return await _finishExit();
        } finally {
          _confirmingExit = false;
        }
      }
    }
    return _finishExit();
  }

  Future<bool?> _exitChoice(Future<bool?> choice) async {
    if (kIsWeb || !Platform.isLinux || _activeSession == null) return choice;
    final binding = WidgetsBinding.instance;
    final stalled = Completer<bool>();
    final timer = Timer(const Duration(seconds: 3), () {
      logFailure('No frame rendered for the close dialog. Saving the canvas and exiting.');
      stalled.complete(true);
    });
    int? dialogFrame;
    binding.addPostFrameCallback((_) {
      dialogFrame = binding.platformDispatcher.frameData.frameNumber;
    });
    void rendered(List<ui.FrameTiming> frames) {
      final first = dialogFrame;
      if (first != null && frames.any((frame) => frame.frameNumber >= first)) timer.cancel();
    }
    binding.addTimingsCallback(rendered);
    try {
      return await Future.any([choice, stalled.future]);
    } finally {
      timer.cancel();
      binding.removeTimingsCallback(rendered);
    }
  }

  Future<ui.AppExitResponse> _finishExit() async {
    try {
      await _saveBeforeExit().timeout(const Duration(seconds: 8));
    } on MapDraftPending {
      return ui.AppExitResponse.cancel;
    } catch (error, stack) {
      logFailure('Finishing a confirmed exit failed', error, stack);
    }
    return ui.AppExitResponse.exit;
  }

  Future<void> _saveBeforeExit() async {
    await _activeCanvasFlush?.call();
    if (!kIsWeb && Platform.isLinux) {
      await widget.settingsStore.pendingSaves.timeout(const Duration(seconds: 1), onTimeout: () {
        logFailure('Saving settings on quit timed out');
      });
      await failuresWritten();
    }
    await widget.updates?.onExit();
  }

  @override
  void dispose() {
    _extensions.dispose();
    _toasts.dispose();
    _index?.dispose();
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
    const typeGroup = XTypeGroup(
      label: 'Canvelis canvases',
      extensions: ['cnvl'],
      uniformTypeIdentifiers: ['com.canvelis.canvelis.canvas'],
    );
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
      _watchLibrary(next.canvasFolder);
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

  Future<DeviceSettings> _updateSettings(DeviceSettings updated) async {
    if (updated.canvasFolder != _settings.canvasFolder && updated.canvasFolder != null) {
      if (!_isFolderReadable(updated.canvasFolder!)) {
        throw const SettingsSaveException("Can't access that folder.");
      }
      if (!CanvasFolder.canSaveIn(updated.canvasFolder!)) {
        throw const SettingsSaveException(CanvasFolder.cannotSaveMessage);
      }
    }
    final seq = ++_settingsSeq;
    if (updated.canvasFolder == _settings.canvasFolder) _settings = updated;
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
            _watchLibrary(updated.canvasFolder);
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
      onCopied: () {
        if (!mounted || session != _activeSession) return;
        final path = session.path!;
        setState(() {
          _activeTitle = CanvasFolder.titleFromPath(path);
          _activeCanvasIdHex = canvasIdToHex(session.canvasId!);
        });
        _rememberRecent(path, _activeCanvasIdHex);
      },
      onSaveOutcome: (status) {
        if (status == core.SaveStatus.saved) _index?.refresh();
        if (session == _activeSession && status == core.SaveStatus.saved) _toasts.clearSaveFailure();
      },
      onSaveFailure: (error, stack) {
        if (session == _activeSession) {
          _showSaveFailure(_toasts, error, stack, session);
        } else {
          logFailure('Saving the canvas failed', error, stack);
        }
      },
    );
    return session;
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

  LibraryHit? _hit;

  void _openHit(LibraryHit hit) {
    if (hit.entry.isFolder) {
      setState(() => _currentFolder = hit.entry.path);
      _closeActiveCanvas();
    } else {
      unawaited(_openCanvasPath(hit.entry.path, hit: hit));
    }
  }

  Future<void> _openCanvasPath(String path, {Rect? origin, LibraryHit? hit}) async {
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
        _toasts.show(await _describeOpenFailure(path));
        return;
      }
      final parentDir = LibraryPaths.rawParent(path) ?? File(path).parent.path;
      final root = _settings.canvasFolder;
      setState(() {
        _activeSession = session;
        _hit = hit;
        _zoomOrigin = origin;
        _activeTitle = CanvasFolder.titleFromPath(path);
        _activeCanvasIdHex =
            session.canvasId != null ? canvasIdToHex(session.canvasId!) : null;
        if (root != null && CanvasFolder.isInsideRoot(root, parentDir)) {
          _currentFolder = parentDir;
        }
      });
      _rememberRecent(path, _activeCanvasIdHex);
    } on MapDraftPending {
      return;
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
      await _updateSettings(_settings.copyWith(setupDefaults: result.updatedDefaults, paperColors: result.paperColors));
    } catch (error, stack) {
      logFailure('Saving setup defaults failed', error, stack);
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
          _toasts.show(CanvasFolder.cannotSaveMessage);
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
        _toasts.show("Couldn't create a new canvas.");
        return;
      }
      setState(() {
        _activeSession = session;
        _activeTitle = CanvasFolder.titleFromPath(nextPath);
        _activeCanvasIdHex =
            session.canvasId != null ? canvasIdToHex(session.canvasId!) : null;
        _currentFolder = folderPath;
        _zoomOrigin = null;
      });
      _rememberRecent(nextPath, _activeCanvasIdHex);
    } on Exception catch (error) {
      if (mounted) _toasts.show("Couldn't create a new canvas: $error");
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
          final updatedTitle = CanvasFolder.titleFromPath(path);
          setState(() => _activeTitle = updatedTitle);
          _rememberRecent(path, _activeCanvasIdHex);
        }
        return result;
      },
    );
  }

  void _closeActiveCanvas() {
    _toasts.clearSaveFailure();
    setState(() {
      _hit = null;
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
        extensions: _extensions,
        routes: _canvasRoutes,
        skills: widget.settingsStore.skills,
        toasts: _toasts,
        autosave: activeSession.autosave,
        inkLayer: widget.inkLayer,
        title: _activeTitle ?? 'Canvas',
        canvasIdHex: _activeCanvasIdHex,
        canvasPath: activeSession.path,
        settings: _settings,
        onBack: _closeActiveCanvas,
        onRename: platform.isLinuxCanvasFileSupported ? _renameActiveCanvas : null,
        onEnqueueSettings: _updateSettings,
        onPickFolder: _pickFolder,
        updates: widget.updates,
        initialHit: _hit,
        onHit: _openHit,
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
      extensions: _extensions,
      toasts: _toasts,
      rootPath: folder,
      initialFolder: _currentFolder ?? folder,
      settings: _settings,
      updates: widget.updates,
      previewCache: widget.previewCache,
      trashStore: widget.trashStore,
      refreshToken: _refreshToken,
      onHit: _openHit,
      onOpenCanvas: _openCanvasPath,
      onNewCanvas: _createNewCanvas,
      onPaperShortcut: (folder, paper) => _createConfiguredCanvas(
        folder, title: null, config: paper.toNewCanvasConfig(),
      ),
      onSetupNewCanvas: _openNewCanvasSetup,
      onOpenFile: _openExternalFile,
      onSettingsChanged: _updateSettings,
      onPickFolder: _pickFolder,
      pickImagePath: widget.pickImageFile,
      onRootMissing: () {
        if (mounted) setState(() => _rootMissing = true);
      },
    );
  }

  void _rememberRecent(String path, String? idHex) {
    final root = _settings.canvasFolder;
    if (root == null || idHex == null) return;
    final relative = CanvasFolder.relativePathInRoot(root, path);
    if (relative.isEmpty) return;
    final next = _settings.withRecent(RecentCanvas(id: idHex, path: relative));
    unawaited(_updateSettings(next).then((_) {}, onError: (Object error, StackTrace stack) {
      logFailure('Saving the recent list failed', error, stack);
    }));
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: _navigatorKey,
      navigatorObservers: [_canvasRoutes],
      title: 'Canvelis',
      theme: CanvelisTheme.forPalette(_settings.themes.current, Brightness.light),
      darkTheme: CanvelisTheme.forPalette(_settings.themes.current, Brightness.dark),
      themeAnimationDuration: Duration.zero,
      themeMode: switch (_settings.themeChoice) {
        ThemeChoice.system => ThemeMode.system,
        ThemeChoice.light => ThemeMode.light,
        ThemeChoice.dark => ThemeMode.dark,
      },
      builder: (context, child) => VelloGlCollector(
        child: AppScaleWrapper(
          scale: _settings.uiScale,
          child: CallbackShortcuts(
            bindings: CanvelisTheme.recovery(() async {
              try {
                await _updateSettings(_settings.restoreTheme());
              } catch (error, stack) {
                logFailure('Restoring the theme failed', error, stack);
              }
            }),
            child: DesktopWindow.wrap(child ?? const SizedBox.shrink()),
          ),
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

class SpikeApp extends StatefulWidget {
  const SpikeApp({
    super.key,
    this.autosave,
    this.settingsStore,
    this.toasts,
    this.title = 'Canvas',
    this.canvasIdHex,
    this.canvasPath,
    this.pdfRoot,
  });

  final Autosave? autosave;
  final SettingsStore? settingsStore;
  final CanvasToasts? toasts;
  final String title;
  final String? canvasIdHex;
  final String? canvasPath;
  final String? pdfRoot;

  @override
  State<SpikeApp> createState() => _SpikeAppState();
}

class _SpikeAppState extends State<SpikeApp> {
  final routes = CanvasRoutes();
  ExtensionHost? _extensions;

  @override
  void initState() {
    super.initState();
    if (widget.settingsStore case final store?) {
      _extensions = ExtensionHost(runtime: platformExtensionRuntime(), store: ExtensionStore(directory: store.directory));
      unawaited(_extensions!.open());
    }
  }

  @override
  void dispose() {
    _extensions?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorObservers: [routes],
      theme: CanvelisTheme.light(),
      darkTheme: CanvelisTheme.dark(),
      builder: (context, child) => VelloGlCollector(child: DesktopWindow.wrap(child ?? const SizedBox.shrink())),
      home: CanvasScreen(
        routes: routes,
        extensions: _extensions,
        onPickFolder: () => getDirectoryPath(),
        skills: widget.settingsStore?.skills,
        settings: widget.settingsStore?.aiSettings,
        onSaveAi: widget.settingsStore?.saveAi,
        toasts: widget.toasts,
        autosave: widget.autosave,
        title: widget.title,
        canvasIdHex: widget.canvasIdHex,
        canvasPath: widget.canvasPath,
        pdfRoot: widget.pdfRoot,
      ),
    );
  }
}
