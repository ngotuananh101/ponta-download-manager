import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:pdm/core/models/browser_extension_status.dart';
import 'package:pdm/shared/theme/app_tokens.dart';

import '../domain/browser_integration_snapshot.dart';
import '../providers/settings_runtime_dependencies.dart';
import 'providers/browser_integration_status.dart';

/// Settings → Browser integration: which browsers have the extension, which
/// still need a step, and what to do about it. The install is re-run by
/// "Check again" instead of only on the next app start.
class BrowserIntegrationSection extends ConsumerWidget {
  const BrowserIntegrationSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(browserIntegrationStatusProvider);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Text(
                'The extension sends downloads to PDM through the native host (com.ponta.pdm).',
                style: AppTextSize.xs.textStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.s3),
            TextButton(
              onPressed: () => ref.invalidate(browserIntegrationStatusProvider),
              child: const Text('Check again'),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.s2),
        async.when(
          loading: () => const Padding(
            padding: EdgeInsets.symmetric(vertical: AppSpacing.s5),
            child: Center(child: CircularProgressIndicator()),
          ),
          error: (error, _) => Text(
            'Could not read the browser profiles: $error',
            style: AppTextSize.xs.textStyle(),
          ),
          data: (snapshot) =>
              BrowserIntegrationSnapshotView(snapshot: snapshot),
        ),
      ],
    );
  }
}

/// The parent owns the changes so switching sections keeps the draft.
class ExcludedSitesEditor extends ConsumerStatefulWidget {
  const ExcludedSitesEditor({
    super.key,
    required this.sites,
    required this.onEdit,
  });

  final List<String> sites;
  final void Function(String, bool)? onEdit;

  @override
  ConsumerState<ExcludedSitesEditor> createState() =>
      _ExcludedSitesEditorState();
}

class _ExcludedSitesEditorState extends ConsumerState<ExcludedSitesEditor> {
  final _input = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _add() {
    final site = ref.read(normalizeExcludedSiteProvider)(_input.text);
    if (site == null) {
      setState(() => _error = 'Enter a valid hostname or HTTP(S) URL');
      return;
    }
    if (!widget.sites.contains(site)) widget.onEdit?.call(site, true);
    _input.clear();
    setState(() => _error = null);
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onEdit != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Excluded sites',
          style: AppTextSize.xs.textStyle(weight: AppFontWeight.medium),
        ),
        const SizedBox(height: AppSpacing.s1),
        Text(
          'Downloads from these sites and their subdomains stay in the browser.',
          style: AppTextSize.xs.textStyle(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: AppSpacing.s2),
        Row(
          children: [
            Expanded(
              child: TextField(
                key: const Key('excluded-site'),
                controller: _input,
                enabled: enabled,
                style: AppTextSize.xs.textStyle(),
                decoration: InputDecoration(
                  hintText: 'example.com',
                  errorText: _error,
                ),
                onSubmitted: (_) => _add(),
              ),
            ),
            const SizedBox(width: AppSpacing.s2),
            TextButton(
              onPressed: enabled ? _add : null,
              child: const Text('Add'),
            ),
          ],
        ),
        for (final site in widget.sites)
          Row(
            children: [
              Expanded(child: Text(site, style: AppTextSize.xs.textStyle())),
              IconButton(
                tooltip: 'Remove $site',
                icon: const Icon(Icons.close, size: 16),
                onPressed: enabled ? () => widget.onEdit!(site, false) : null,
              ),
            ],
          ),
      ],
    );
  }
}

/// The status list itself, separated from the section's header so a test can
/// render one snapshot directly.
class BrowserIntegrationSnapshotView extends StatelessWidget {
  const BrowserIntegrationSnapshotView({super.key, required this.snapshot});

  final BrowserIntegrationSnapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          snapshot.hostRegistration == null
              ? 'Native host registration has not been checked.'
              : snapshot.hostRegistration!.registered.isEmpty
              ? 'Native host is not registered: ${snapshot.hostRegistration!.reason ?? "no browser found"}'
              : 'Native host registered for ${snapshot.hostRegistration!.registered.map((b) => b.label).join(", ")}'
                    '${snapshot.hostRegistration!.reason == null ? "" : " — ${snapshot.hostRegistration!.reason}"}',
          style: AppTextSize.xs.textStyle(),
        ),
        if (snapshot.hostPath != null)
          Text(
            snapshot.hostPath!,
            style: AppTextSize.xs.textStyle(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        if (snapshot.setupReason != null)
          Text(
            snapshot.setupReason!,
            style: AppTextSize.xs.textStyle(color: colorScheme.error),
          ),
        const SizedBox(height: AppSpacing.s4),
        if (snapshot.statuses.isEmpty)
          Text(
            'No Chromium browser profile was found. Run Chrome, Chromium, '
            'Edge, Brave or Vivaldi once, then choose "Check again".',
            style: AppTextSize.xs.textStyle(),
          )
        else
          for (final status in snapshot.statuses)
            _StatusRow(
              key: ValueKey(status.profilePath + status.browserId),
              status: status,
            ),
        if (snapshot.manualSteps != null) ...[
          const SizedBox(height: AppSpacing.s4),
          Text(
            snapshot.manualSteps!,
            style: AppTextSize.xs.textStyle(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
  }
}

class _StatusRow extends StatelessWidget {
  const _StatusRow({super.key, required this.status});

  final BrowserExtensionStatus status;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final (icon, label, color) = switch (status.status) {
      ExtensionStatus.installed => (
        Icons.check_circle_outline,
        'Extension is listed as enabled',
        colorScheme.primary,
      ),
      ExtensionStatus.notInstalled => (
        Icons.download_outlined,
        'Not installed — use Load unpacked if automatic setup is unavailable',
        colorScheme.onSurfaceVariant,
      ),
      ExtensionStatus.needsRepair => (
        Icons.error_outline,
        'Needs repair',
        colorScheme.error,
      ),
      ExtensionStatus.browserRunning => (
        Icons.pause_circle_outline,
        'Close the browser, then choose "Check again"',
        colorScheme.onSurfaceVariant,
      ),
      ExtensionStatus.needsUserAction => (
        Icons.open_in_new,
        'Needs one step from you',
        colorScheme.error,
      ),
    };

    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.s2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 16, color: color),
          const SizedBox(width: AppSpacing.s2),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  status.browserLabel,
                  style: AppTextSize.xs.textStyle(
                    weight: AppFontWeight.semibold,
                  ),
                ),
                Text(
                  p.basename(status.profilePath.replaceAll('\\', '/')),
                  style: AppTextSize.xs.textStyle(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
                Text(
                  status.reason == null ||
                          status.status == ExtensionStatus.installed
                      ? label
                      : '$label — ${status.reason}',
                  style: AppTextSize.xs.textStyle(color: color),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
