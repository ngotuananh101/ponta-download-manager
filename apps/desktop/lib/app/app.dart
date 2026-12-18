import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdm/core/providers/file_dialog_providers.dart';
import 'package:pdm/core/services/window_api.dart';
import 'package:pdm/features/downloads/presentation/providers/download_state.dart';
import 'package:pdm/features/downloads/presentation/providers/download_workflows.dart';
import 'package:pdm/features/downloads/presentation/screens/downloads_screen.dart';
import 'package:pdm/features/downloads/presentation/torrent_dialog.dart';
import 'package:pdm/features/downloads/providers/download_providers.dart';
import 'package:pdm/features/settings/presentation/providers/external_tools_controller.dart';
import 'package:pdm/shared/theme/app_theme.dart';
import 'package:window_manager/window_manager.dart';

import 'torrent_prompt_coordinator.dart';
import 'window_service.dart';

class PdmApp extends ConsumerStatefulWidget {
  const PdmApp({super.key});

  @override
  ConsumerState<PdmApp> createState() => _PdmAppState();
}

class _PdmAppState extends ConsumerState<PdmApp> {
  final _navigator = GlobalKey<NavigatorState>();
  void Function()? _unregisterTorrent;
  bool _isMaximized = false;
  ListenerId? _windowListenerId;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || ref.read(torrentEngineProvider) == null) return;
      _unregisterTorrent = ref.read(torrentPromptCoordinatorProvider).register(
        _presentTorrent,
        restore: () {
          if (adoptedWindow() != null) ref.read(windowServiceProvider.notifier).restoreOwnedWindow();
        },
      );
    });
    // Same pattern as AppHeader: the window may not be discoverable
    // yet when this builds, so the listener is attached once it
    // exists. In a widget test there is no window, so the callback
    // simply never runs and the frame stays rounded.
    whenCurrentWindow((window) {
      if (_disposed) return;
      final isMaximized = window.isMaximized;
      _windowListenerId = window.addListener(_onWindowEvent);
      if (mounted && isMaximized != _isMaximized) {
        setState(() => _isMaximized = isMaximized);
      } else {
        _isMaximized = isMaximized;
      }
    });
  }

  // Push synchronously so IPC can acknowledge acceptance without waiting for
  // either the dialog to close or the user to start metadata discovery.
  Future<void> _presentTorrent(String magnet) {
    final context = _navigator.currentState?.overlay?.context;
    final engine = ref.read(torrentEngineProvider);
    if (context == null || engine == null) throw StateError('Torrent presenter not ready');
    final defaultDirectory = ref.read(downloadDirectoryProvider);
    return showTorrentDialog(
      context: context,
      engine: engine,
      defaultDirectory: defaultDirectory,
      pickDirectory: ref.read(directoryPickerProvider),
      initialMagnet: magnet,
      readFile: ref.read(readTorrentFileProvider),
    ).then((directory) {
      if (mounted && directory != null) {
        ref.read(rememberDownloadDirectoryProvider)(directory, defaultDirectory: defaultDirectory);
      }
    });
  }

  @override
  void dispose() {
    _unregisterTorrent?.call();
    _disposed = true;
    final listenerId = _windowListenerId;
    if (listenerId != null) {
      currentWindow()?.removeListener(listenerId);
    }
    super.dispose();
  }

  // nativeapi reports a restore for both "no longer maximized" and
  // "no longer minimized", so the new state is read back from the
  // window rather than inferred from the event alone.
  void _onWindowEvent(WindowEvent event) {
    switch (event) {
      case WindowMaximizedEvent():
      case WindowRestoredEvent():
        final isMaximized = currentWindow()?.isMaximized ?? false;
        if (mounted && isMaximized != _isMaximized) {
          setState(() => _isMaximized = isMaximized);
        }
      default:
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: _navigator,
      title: 'Ponta Download Manager',
      theme: AppTheme.light,
      darkTheme: AppTheme.dark,
      // FDM is a dark-only app: always use the dark (FDM) theme so the
      // UI matches the Free Download Manager screenshot, whatever the
      // OS theme is. AppTheme.light is kept in code if a light theme is
      // ever wanted back.
      themeMode: ThemeMode.dark,
      // Clip the Navigator, not just its home route, so Settings, dialogs,
      // and route transitions share the undecorated window's rounded frame.
      // Maximized windows remain square.
      builder: (context, child) => ClipRRect(
        borderRadius: _isMaximized
            ? BorderRadius.zero
            : BorderRadius.circular(10),
        child: child,
      ),
      home: Consumer(
        builder: (context, ref, _) {
          ref.watch(externalToolsStartupCheckProvider);
          return const DownloadsScreen();
        },
      ),
    );
  }
}
