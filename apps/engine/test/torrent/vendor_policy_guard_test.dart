import 'dart:io';

import 'package:test/test.dart';

void main() {
  final vendorRoot = Directory('../../third_party/dtorrent_task_v2');
  final metadataSource = File(
      '../../third_party/dtorrent_task_v2/lib/src/metadata/metadata_downloader.dart');

  test('vendored package has no public IP discovery dependency', () {
    final pubspec = File('../../third_party/dtorrent_task_v2/pubspec.yaml')
        .readAsStringSync();
    expect(pubspec.contains('dart_ipify'), isFalse);
    for (final file in vendorRoot.listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart')) continue;
      expect(file.readAsStringSync().contains('Ipify.ipv4'), isFalse,
          reason: file.path);
    }
  });

  test('one-shot metadata lookup cannot reach automatic discovery paths', () {
    final source = metadataSource.readAsStringSync();
    for (final banned in [
      'dart_ipify',
      'Ipify',
      'src/task.dart',
      'lsd.dart',
      'web_seed',
      'peers_manager.dart',
      'magnet_parser.dart',
      'UPnP',
      'NAT-PMP',
      'stdout.writeln',
      'stderr.writeln',
    ]) {
      expect(source.contains(banned), isFalse, reason: banned);
    }
  });
}
