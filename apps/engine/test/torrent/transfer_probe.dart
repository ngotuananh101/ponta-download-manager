import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:download_storage/download_storage.dart';
import 'package:pdm_engine/src/torrent/dtorrent_backend.dart';
import 'package:pdm_engine/src/torrent/torrent_input.dart';
import 'package:pdm_engine/src/torrent/torrent_network_policy.dart';

const _firstSelectedBytes = 16384 - 10005;
final _expected = ascii.encode('middle' * 6201);

Future<void> verifyTransfer(TorrentNetworkPolicy policy) async {
  final backend = DTorrentBackend(policy: policy,
    dhtFactory: () => throw StateError('Unexpected DHT in tracker-only transfer'));
  final metadata = parseMetainfo(await _fetch('/transfer-metainfo'));
  final workspace = await Directory.systemTemp.createTemp('pdm-torrent-probe-');
  try {
    await _pauseAfterFirstPiece(backend, metadata, workspace);
    await _expectRequests('0');
    await File('${workspace.path}/metainfo.torrent').writeAsBytes(metadata.bytes, flush: true);
    final resumed = await Process.run(Platform.resolvedExecutable, ['resume-child', workspace.path])
        .timeout(const Duration(seconds: 40));
    if (resumed.exitCode != 0) {
      throw StateError('Checkpoint restart failed: ${resumed.stderr}');
    }
    await _expectRequests('1,2');
    await _verifyOutput(workspace);

    // Corrupt only the skipped bytes shared with piece 0 and remove selected
    // bytes from the last piece. Verified middle piece 1 must remain reusable.
    await File('${workspace.path}/boundary/0').writeAsBytes([1], flush: true);
    final file = await _selectedFile(workspace).open(mode: FileMode.append);
    try {
      await file.truncate(2 * 16384 - 10005);
    } finally {
      await file.close();
    }
    await _completeTransfer(backend, metadata, workspace, initial: 16384);
    await _expectRequests('0,2');
    await _verifyOutput(workspace);

    // Reopening a fully verified selection must not request anything.
    await _completeTransfer(backend, metadata, workspace, initial: _expected.length);
    await _expectRequests('');
    stdout.writeln('Verified selected v1 payload, request bounds and resume from independent seeder');
  } finally {
    await workspace.delete(recursive: true);
  }
  await _verifyEmptySwarm(backend);
  await _verifyPrivatePadding(backend);
  await _verifyStopDuringHandshake(backend);
  await _verifyHybrid(backend);
}

Future<void> resumeCheckpointProbe(TorrentNetworkPolicy policy, Directory workspace) async {
  final metadata = parseMetainfo(await readTorrentFile(File('${workspace.path}/metainfo.torrent')));
  final backend = DTorrentBackend(policy: policy,
    dhtFactory: () => throw StateError('Unexpected DHT in resumed tracker-only transfer'));
  await _completeTransfer(backend, metadata, workspace, initial: _firstSelectedBytes);
}

Future<void> _verifyPrivatePadding(DTorrentBackend backend) async {
  final metadata = parseMetainfo(await _fetch('/private-metainfo'));
  if (!metadata.isPrivate || !metadata.files[1].isPadding) {
    throw StateError('Missing private flag or padding in transfer fixture');
  }
  final workspace = await Directory.systemTemp.createTemp('pdm-torrent-private-');
  try {
    final transfer = backend.prepareTransfer(metadata, workspace: workspace,
      workspaceIdentity: publicationIdentity(workspace.path, directory: true)!, selected: {0});
    final progress = <int>[];
    final subscription = transfer.progress.listen((event) => progress.add(event.verifiedSelectedBytes));
    try {
      await transfer.start().timeout(const Duration(seconds: 10));
      await transfer.selectedComplete.timeout(const Duration(seconds: 20));
    } finally {
      await transfer.stop(checkpoint: true);
      await subscription.cancel();
    }
    final payload = Directory('${workspace.path}/payload/private-fixture');
    final boundary = Directory('${workspace.path}/boundary');
    if (progress.isEmpty || progress.last != 10005 ||
        !_sameBytes(await File('${payload.path}/first.bin').readAsBytes(), ascii.encode('first' * 2001)) ||
        (await payload.list().length) != 1 ||
        (await boundary.exists() && !(await boundary.list().isEmpty))) {
      throw StateError('Private transfer did not exclude padding and skipped files');
    }
    await _expectRequests('0');
    stdout.writeln('Verified private v1 tracker transfer with shared padding');
  } finally {
    await workspace.delete(recursive: true);
  }
}

Future<void> _verifyHybrid(DTorrentBackend backend) async {
  final metadata = parseMetainfo(await _fetch('/hybrid-metainfo'));
  if (!metadata.isHybrid || !metadata.files.any((file) => file.isPadding)) {
    throw StateError('Expected libtorrent hybrid with v1 padding');
  }
  final middle = metadata.files.singleWhere((file) => file.path.singleOrNull == 'middle.bin');
  final start = metadata.files.take(middle.index).fold(0, (sum, file) => sum + file.length);
  final firstPiece = start ~/ metadata.pieceLength;
  final endPiece = (start + middle.length - 1) ~/ metadata.pieceLength;
  final workspace = await Directory.systemTemp.createTemp('pdm-torrent-hybrid-');
  try {
    final transfer = backend.prepareTransfer(metadata, workspace: workspace,
      workspaceIdentity: publicationIdentity(workspace.path, directory: true)!, selected: {middle.index});
    try {
      await transfer.start().timeout(const Duration(seconds: 10));
      await transfer.selectedComplete.timeout(const Duration(seconds: 20));
    } on StateError catch (error) {
      final requests = ascii.decode(await _fetch('/piece-requests'));
      throw StateError('Hybrid transfer failed: ${error.message}; piece requests: $requests');
    } finally {
      await transfer.stop(checkpoint: true);
    }
    final payload = Directory('${workspace.path}/payload/hybrid-fixture');
    final file = File('${payload.path}/middle.bin');
    if (!_sameBytes(await file.readAsBytes(), _expected) || (await payload.list().length) != 1) {
      throw StateError('Hybrid v1 selection differs');
    }
    await _expectRequests([for (var index = firstPiece; index <= endPiece; index++) index].join(','));
    stdout.writeln('Verified hybrid selected payload over v1 with independent libtorrent');
  } finally {
    await workspace.delete(recursive: true);
  }
}

Future<void> _verifyStopDuringHandshake(DTorrentBackend backend) async {
  final metadata = parseMetainfo(await _fetch('/stalled-payload-metainfo'));
  final workspace = await Directory.systemTemp.createTemp('pdm-torrent-stalled-');
  try {
    final transfer = backend.prepareTransfer(metadata, workspace: workspace,
      workspaceIdentity: publicationIdentity(workspace.path, directory: true)!, selected: {1});
    final progress = <int>[];
    final subscription = transfer.progress.listen((event) => progress.add(event.verifiedSelectedBytes));
    try {
      await transfer.start().timeout(const Duration(seconds: 10));
      await _awaitPeerStatus('pending:0');
      await transfer.stop(checkpoint: false).timeout(const Duration(seconds: 2));
      await _awaitPeerStatus('closed:0');
      try {
        await transfer.selectedComplete.timeout(const Duration(seconds: 2));
        throw StateError('Stopped transfer completed');
      } on StateError catch (error) {
        if (error.message != 'Torrent transfer stopped') rethrow;
      }
      if (progress.length != 1 || progress.single != 0) {
        throw StateError('Unexpected progress from a stopped payload peer');
      }
    } finally {
      await transfer.stop(checkpoint: false);
      await subscription.cancel();
    }
    stdout.writeln('Verified payload stop closes a pending peer handshake');
  } finally {
    await workspace.delete(recursive: true);
  }
}

Future<void> _awaitPeerStatus(String expected) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < const Duration(seconds: 2)) {
    if (ascii.decode(await _fetch('/metadata-peer-state')) == expected) return;
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  throw StateError('Expected peer state: $expected');
}

Future<void> _pauseAfterFirstPiece(DTorrentBackend backend, TorrentMetadata metadata,
    Directory workspace) async {
  final transfer = backend.prepareTransfer(metadata, workspace: workspace,
      workspaceIdentity: publicationIdentity(workspace.path, directory: true)!, selected: {1, 3});
  final paused = Completer<void>();
  final progress = transfer.progress.listen((event) {
    if (event.verifiedSelectedBytes == 0 || paused.isCompleted) return;
    if (event.verifiedSelectedBytes != _firstSelectedBytes) {
      paused.completeError(StateError('First piece progress includes unselected bytes'));
    } else {
      paused.complete(transfer.stop(checkpoint: true));
    }
  });
  try {
    await transfer.start().timeout(const Duration(seconds: 10));
    await paused.future.timeout(const Duration(seconds: 20));
  } finally {
    await transfer.stop(checkpoint: true);
    await progress.cancel();
  }
  if (await _selectedFile(workspace).length() != _firstSelectedBytes) {
    throw StateError('Pause did not flush exactly one selected piece');
  }
}

Future<void> _completeTransfer(DTorrentBackend backend, TorrentMetadata metadata,
    Directory workspace, {required int initial}) async {
  final transfer = backend.prepareTransfer(metadata, workspace: workspace,
      workspaceIdentity: publicationIdentity(workspace.path, directory: true)!, selected: {1, 3});
  final verified = <int>[];
  final progress = transfer.progress.listen((event) => verified.add(event.verifiedSelectedBytes));
  try {
    await transfer.start().timeout(const Duration(seconds: 10));
    await transfer.selectedComplete.timeout(const Duration(seconds: 20));
  } finally {
    await transfer.stop(checkpoint: true);
    await progress.cancel();
  }
  if (verified.isEmpty || verified.first != initial || verified.last != _expected.length) {
    throw StateError('Resumed verified progress differs: $verified');
  }
}

File _selectedFile(Directory workspace) => File('${workspace.path}/payload/fixture/middle.bin');

Future<void> _verifyOutput(Directory workspace) async {
  final payload = '${workspace.path}/payload/fixture';
  final actual = await _selectedFile(workspace).readAsBytes();
  if (!_sameBytes(actual, _expected) || await File('$payload/empty.bin').length() != 0 ||
      await File('$payload/first.bin').exists() || await File('$payload/last.bin').exists()) {
    throw StateError('Selected payload differs or contains a skipped file');
  }
}

Future<void> _expectRequests(String expected) async {
  final actual = ascii.decode(await _fetch('/piece-requests'));
  if (actual != expected) throw StateError('Expected piece requests $expected; got $actual');
}

Future<void> _verifyEmptySwarm(DTorrentBackend backend) async {
  final metadata = parseMetainfo(await _fetch('/empty-swarm-metainfo'));
  final workspace = await Directory.systemTemp.createTemp('pdm-torrent-no-peers-');
  try {
    final transfer = backend.prepareTransfer(metadata, workspace: workspace,
      workspaceIdentity: publicationIdentity(workspace.path, directory: true)!, selected: {1});
    try {
      await transfer.start().timeout(const Duration(seconds: 10));
      try {
        await transfer.selectedComplete.timeout(const Duration(seconds: 15));
      } on StateError catch (error) {
        if (error.message != 'Torrent payload unavailable') rethrow;
        stdout.writeln('Verified nonempty selection does not complete without peers');
        return;
      }
      throw StateError('Nonempty selection completed with no peers');
    } finally {
      await transfer.stop(checkpoint: true);
    }
  } finally {
    await workspace.delete(recursive: true);
  }
}

bool _sameBytes(List<int> actual, List<int> expected) {
  if (actual.length != expected.length) return false;
  for (var i = 0; i < actual.length; i++) {
    if (actual[i] != expected[i]) return false;
  }
  return true;
}

Future<Uint8List> _fetch(String path) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 1);
  try {
    final request = await client.getUrl(Uri.parse('http://swarm:8080$path'));
    final response = await request.close().timeout(const Duration(seconds: 2));
    if (response.statusCode != HttpStatus.ok) throw StateError('Transfer fixture unavailable');
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(const Duration(seconds: 2))) {
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  } finally {
    client.close(force: true);
  }
}
