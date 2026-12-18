import 'package:download_api/download_api.dart';
import 'package:material_ui/material_ui.dart';

import '../../../shared/theme/app_tokens.dart';
import '../../../shared/widgets/pdm_dialog.dart';

Future<void> showTorrentPublicationDialog({
  required BuildContext context,
  required String defaultDirectory,
  required String name,
  required Future<String?> Function() pickDirectory,
  required Future<void> Function(String directory, String name) retry,
}) => showDialog<void>(
  context: context,
  barrierDismissible: false,
  builder: (_) => _TorrentPublicationDialog(
    defaultDirectory: defaultDirectory,
    name: name,
    pickDirectory: pickDirectory,
    retry: retry,
  ),
);

class _TorrentPublicationDialog extends StatefulWidget {
  const _TorrentPublicationDialog({required this.defaultDirectory,
    required this.name, required this.pickDirectory, required this.retry});

  final String defaultDirectory;
  final String name;
  final Future<String?> Function() pickDirectory;
  final Future<void> Function(String, String) retry;

  @override
  State<_TorrentPublicationDialog> createState() => _TorrentPublicationDialogState();
}

class _TorrentPublicationDialogState extends State<_TorrentPublicationDialog> {
  late final _name = TextEditingController(text: widget.name);
  late String _directory = widget.defaultDirectory;
  bool _browsing = false;
  bool _submitting = false;
  String? _error;

  bool get _canSubmit => !_browsing && !_submitting &&
      _directory.trim().isNotEmpty && _name.text.trim().isNotEmpty;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _browse() async {
    if (_browsing || _submitting) return;
    setState(() => _browsing = true);
    try {
      final picked = await widget.pickDirectory();
      if (mounted && picked != null && picked.trim().isNotEmpty) {
        setState(() {
          _directory = picked;
          _error = null;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _error = 'Could not open the folder picker.');
    } finally {
      if (mounted) setState(() => _browsing = false);
    }
  }

  Future<void> _submit() async {
    if (!_canSubmit) return;
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await widget.retry(_directory, _name.text);
      if (mounted) Navigator.of(context).pop();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = switch (error) {
          DownloadError(code: 'torrent-destination-invalid') =>
            'Choose a valid folder and output name.',
          DownloadError(code: 'torrent-duplicate') =>
            'This torrent is already in the queue.',
          _ => 'Could not retry torrent publication.',
        };
      });
    }
  }

  @override
  Widget build(BuildContext context) => PopScope<void>(
    canPop: !_submitting,
    child: PdmDialog(
      title: 'Change torrent destination',
      closeEnabled: !_submitting,
      actions: [
        PdmDialogButton.secondary(label: 'Cancel',
          onPressed: _submitting ? null : () => Navigator.of(context).pop()),
        PdmDialogButton.primary(label: 'Retry publication',
          onPressed: _canSubmit ? _submit : null),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('Choose a location or name. Verified data will be reused; existing files will not be overwritten.'),
          const SizedBox(height: AppSpacing.s3),
          Row(children: [
            Expanded(child: Text('Save to: $_directory', maxLines: 2,
              overflow: TextOverflow.ellipsis)),
            TextButton(onPressed: _browsing || _submitting ? null : _browse,
              child: const Text('Browse')),
          ]),
          TextField(controller: _name, enabled: !_submitting,
            decoration: const InputDecoration(labelText: 'Output name'),
            onChanged: (_) => setState(() => _error = null)),
          if (_submitting) const LinearProgressIndicator(),
          if (_error != null) Padding(
            padding: const EdgeInsets.only(top: AppSpacing.s2),
            child: Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ),
        ],
      ),
    ),
  );
}
