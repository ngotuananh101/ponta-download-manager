import 'dart:async';
import 'dart:typed_data';

import 'package:download_api/download_api.dart';
import 'package:material_ui/material_ui.dart';

import '../../../shared/theme/app_tokens.dart';
import '../../../shared/widgets/pdm_dialog.dart';
import 'download_table.dart';

/// Returns only the chosen directory for preferences. Download rows are
/// populated by engine events, not the result of `createTorrent`.
Future<String?> showTorrentDialog({
  required BuildContext context,
  required TorrentEngine engine,
  required String defaultDirectory,
  required Future<String?> Function() pickDirectory,
  String? initialMagnet,
  String? initialFile,
  required Future<Uint8List> Function(String) readFile,
}) => showDialog<String>(
  context: context,
  barrierDismissible: false,
  builder: (_) => TorrentDialog(engine: engine, defaultDirectory: defaultDirectory,
    pickDirectory: pickDirectory, initialMagnet: initialMagnet, initialFile: initialFile,
    readFile: readFile),
);

class TorrentDialog extends StatefulWidget {
  const TorrentDialog({super.key, required this.engine, required this.defaultDirectory,
    required this.pickDirectory, this.initialMagnet, this.initialFile, required this.readFile});

  final TorrentEngine engine;
  final String defaultDirectory;
  final Future<String?> Function() pickDirectory;
  final String? initialMagnet;
  final String? initialFile;
  final Future<Uint8List> Function(String) readFile;

  @override
  State<TorrentDialog> createState() => _TorrentDialogState();
}

class _TorrentDialogState extends State<TorrentDialog> {
  late final TextEditingController _magnet;
  late final TorrentEngine _engine;
  late String _directory;
  final _cancelled = Completer<void>();
  final _selected = <int>{};
  TorrentDraft? _draft;
  String? _error;
  bool _loading = false;
  bool _creating = false;
  bool _choosingDirectory = false;

  @override
  void initState() {
    super.initState();
    _engine = widget.engine;
    _magnet = TextEditingController(text: widget.initialMagnet);
    _directory = widget.defaultDirectory;
    final file = widget.initialFile;
    if (file != null) {
      _loading = true;
      unawaited(_load(() async {
        final bytes = await widget.readFile(file);
        if (_cancelled.isCompleted) return null;
        return _engine.prepareTorrentFile(bytes);
      }));
    }
  }

  @override
  void dispose() {
    _abandon();
    _magnet.dispose();
    super.dispose();
  }

  void _abandon() {
    if (!_cancelled.isCompleted) _cancelled.complete();
    final draft = _draft;
    _draft = null;
    if (draft != null) unawaited(_discard(draft.id));
  }

  Future<void> _discard(String id) async {
    try {
      await _engine.discardTorrentDraft(id);
    } catch (_) {
      // The engine may have shut down and discarded its foreground draft.
    }
  }

  Future<void> _lookup() async {
    final magnet = _magnet.text.trim();
    if (_loading || _draft != null || magnet.isEmpty || _cancelled.isCompleted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    await _load(() => _engine.prepareMagnet(magnet, cancelled: _cancelled.future));
  }

  Future<void> _load(Future<TorrentDraft?> Function() load) async {
    try {
      final draft = await load();
      if (draft == null) return;
      if (_cancelled.isCompleted || !mounted) {
        await _discard(draft.id);
        return;
      }
      setState(() {
        _draft = draft;
        _selected.addAll(draft.files.map((file) => file.index));
        _magnet.clear();
        _loading = false;
      });
    } catch (error) {
      if (!mounted || _cancelled.isCompleted) return;
      setState(() {
        _loading = false;
        _error = _safeError(error, widget.initialFile == null
          ? 'Could not get torrent metadata.' : 'Could not read the .torrent file.');
      });
    }
  }

  Future<void> _browse() async {
    if (_choosingDirectory || _creating || _cancelled.isCompleted) return;
    setState(() => _choosingDirectory = true);
    try {
      final picked = await widget.pickDirectory();
      if (mounted && !_cancelled.isCompleted && picked != null && picked.trim().isNotEmpty) {
        setState(() => _directory = picked);
      }
    } catch (_) {
      if (mounted && !_cancelled.isCompleted) {
        setState(() => _error = 'Could not open the folder picker.');
      }
    } finally {
      if (mounted && !_cancelled.isCompleted) setState(() => _choosingDirectory = false);
    }
  }

  Future<void> _start() async {
    final draft = _draft;
    if (draft == null || _selected.isEmpty || _creating || _choosingDirectory ||
        _directory.trim().isEmpty || _cancelled.isCompleted) {
      return;
    }
    final directory = _directory;
    setState(() {
      _creating = true;
      _error = null;
    });
    try {
      await _engine.createTorrent(draftId: draft.id, selected: Set.of(_selected), directory: directory);
      _draft = null;
      if (mounted && !_cancelled.isCompleted) Navigator.of(context).pop(directory);
    } catch (error) {
      if (!mounted || _cancelled.isCompleted) return;
      setState(() {
        _creating = false;
        _error = _safeError(error, 'Could not start the torrent download.');
      });
    }
  }

  static String _safeError(Object error, String fallback) => switch (error) {
    DownloadError(code: 'torrent-lookup-timeout') => 'Torrent metadata lookup timed out.',
    DownloadError(code: 'torrent-private-file-required') => 'Open the original .torrent file for this private torrent.',
    DownloadError(code: 'torrent-invalid') => 'The torrent input is invalid.',
    DownloadError(code: 'torrent-unsupported') => 'This torrent format is not supported.',
    DownloadError(code: 'torrent-file-too-large') => 'The .torrent file is too large.',
    DownloadError(code: 'torrent-duplicate') => 'This torrent is already in the queue.',
    DownloadError(code: 'torrent-busy') => 'Another torrent is being prepared. Try again when it finishes.',
    _ => fallback,
  };

  @override
  Widget build(BuildContext context) {
    final draft = _draft;
    final theme = Theme.of(context);
    return PopScope<String>(
      canPop: !_creating,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _abandon();
      },
      child: PdmDialog(
        title: 'Add torrent',
        width: 520,
        closeEnabled: !_creating,
        actions: [
          PdmDialogButton.secondary(label: 'Cancel',
            onPressed: _creating ? null : () => Navigator.of(context).pop()),
          if (draft != null)
            PdmDialogButton.primary(label: 'Start download',
              onPressed: _selected.isEmpty || _creating || _choosingDirectory ||
                _directory.trim().isEmpty ? null : _start)
          else if (widget.initialFile == null)
            PdmDialogButton.primary(label: 'Get file list',
              onPressed: _loading || _magnet.text.trim().isEmpty ? null : _lookup),
        ],
        child: Flexible(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (draft != null) ..._fileList(draft)
                else if (widget.initialFile == null) ...[
                  TextField(controller: _magnet, enabled: !_loading,
                    keyboardType: TextInputType.url, autocorrect: false,
                    enableSuggestions: false, maxLength: 16384,
                    decoration: const InputDecoration(labelText: 'Magnet link',
                      hintText: 'magnet:…', counterText: ''),
                    onChanged: (_) => setState(() => _error = null)),
                  const SizedBox(height: AppSpacing.s3),
                  const Text('Getting the file list contacts trackers and peers, revealing your IP address. '
                    'Magnet links without trackers can use public DHT.'),
                ],
                if (_loading || _creating) ...[
                  const SizedBox(height: AppSpacing.s3),
                  const LinearProgressIndicator(),
                  const SizedBox(height: AppSpacing.s2),
                  Text(_creating ? 'Queuing download…' : 'Getting file list…'),
                ],
                if (_error != null) ...[
                  const SizedBox(height: AppSpacing.s2),
                  Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _fileList(TorrentDraft draft) {
    final selectedBytes = draft.files.fold(0,
      (sum, file) => _selected.contains(file.index) ? sum + file.length : sum);
    return [
      Text(draft.name, maxLines: 2, overflow: TextOverflow.ellipsis,
        style: AppTextSize.sm.textStyle(weight: AppFontWeight.semibold)),
      const SizedBox(height: AppSpacing.s2),
      SizedBox(
        height: (draft.files.length * 52.0).clamp(52.0, 208.0),
        child: ListView.builder(
          primary: false,
          itemExtent: 52,
          itemCount: draft.files.length,
          itemBuilder: (context, index) {
            final file = draft.files[index];
            return CheckboxListTile(
              dense: true, contentPadding: EdgeInsets.zero,
              title: Text(file.path, maxLines: 1, overflow: TextOverflow.ellipsis),
              secondary: Text(formatBytes(file.length)),
              value: _selected.contains(file.index),
              onChanged: _creating ? null : (checked) => setState(() {
                if (checked == true) {
                  _selected.add(file.index);
                } else {
                  _selected.remove(file.index);
                }
              }),
            );
          },
        ),
      ),
      const SizedBox(height: AppSpacing.s2),
      Text('Selected: ${formatBytes(selectedBytes)}'),
      Row(children: [
        Expanded(child: Text('Save to: $_directory', maxLines: 2, overflow: TextOverflow.ellipsis)),
        TextButton(onPressed: _creating || _choosingDirectory ? null : _browse,
          child: const Text('Browse')),
      ]),
      const Text('Starting connects to peers and reveals your IP address. '
        'Public torrents without trackers can use public DHT.'),
    ];
  }
}
