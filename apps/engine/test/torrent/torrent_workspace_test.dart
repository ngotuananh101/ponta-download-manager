import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:download_api/download_api.dart';
import 'package:download_recovery/download_recovery.dart';
import 'package:pdm_engine/src/torrent/torrent_input.dart';
import 'package:pdm_engine/src/torrent/torrent_workspace.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

TorrentMetadata _metadata() => parseMetainfo(Uint8List.fromList(ascii.encode(
  'd4:infod5:filesl'
  'd6:lengthi1e4:pathl8:skip.txtee'
  'd6:lengthi3e4:pathl6:nested8:keep.txtee'
  'd6:lengthi0e4:pathl9:empty.txtee'
  'e4:name6:sample12:piece lengthi4e6:pieces20:${'x' * 20}ee',
)));

void main() {
  group('torrent workspace', () {
    late Directory parent;
    late DownloadStore store;
    late String databasePath;
    late TorrentMetadata metadata;
    late TorrentWorkspace workspace;
    late String destination;
    const selected = {1, 2};

    setUp(() {
      parent = Directory.systemTemp.createTempSync('pdm-torrent-workspace-');
      addTearDown(() => parent.deleteSync(recursive: true));
      databasePath = p.join(parent.path, 'state.db');
      store = DownloadStore.open(databasePath);
      addTearDown(store.close);
      metadata = _metadata();
      destination = p.join(parent.path, 'sample');
      workspace = TorrentWorkspace.create(parent, store: store, downloadId: 'job');
      store.saveTorrent(
        DownloadRecord(id: 'job', url: '', fileName: 'sample', directory: parent.path),
        TorrentRecord(
          downloadId: 'job',
          infoHash: metadata.infoHash,
          metainfo: metadata.bytes,
          selectedIndices: selected,
          workspacePath: workspace.directory.path,
          workspaceIdentity: workspace.identity,
          outputIsDirectory: true,
        ),
      );
      File(p.join(workspace.directory.path, 'payload', 'sample', 'nested', 'keep.txt'))
        ..createSync(recursive: true)
        ..writeAsStringSync('yes');
      File(p.join(workspace.directory.path, 'payload', 'sample', 'empty.txt')).createSync();
      File(p.join(workspace.directory.path, 'boundary', '0'))
        ..createSync(recursive: true)
        ..writeAsStringSync('x');
    });

    test('publishes only selected paths including empty files', () async {
      final prepared = await workspace.prepareOutput(metadata, selected);
      expect(await workspace.recoverPublication(), isFalse);
      await workspace.publish(prepared, destination);
      expect(File(p.join(destination, 'nested', 'keep.txt')).readAsStringSync(), 'yes');
      expect(File(p.join(destination, 'empty.txt')).lengthSync(), 0);
      expect(Directory(destination).listSync().map((e) => p.basename(e.path)),
          unorderedEquals(['nested', 'empty.txt']));
      final reopened = TorrentWorkspace.reopen(store, store.getTorrent('job')!);
      expect(await reopened.recoverPublication(), isTrue);
      await expectLater(reopened.prepareOutput(metadata, selected), throwsStateError);
    });

    test('publishes a single-file torrent as a file, not a directory', () async {
      final single = parseMetainfo(Uint8List.fromList(ascii.encode(
        'd4:infod6:lengthi3e4:name8:only.txt12:piece lengthi4e'
        '6:pieces20:${'x' * 20}ee',
      )));
      final singleWorkspace = TorrentWorkspace.create(
        parent, store: store, downloadId: 'single',
      );
      store.saveTorrent(
        DownloadRecord(id: 'single', url: '', fileName: 'only.txt', directory: parent.path),
        TorrentRecord(
          downloadId: 'single',
          infoHash: single.infoHash,
          metainfo: single.bytes,
          selectedIndices: {0},
          workspacePath: singleWorkspace.directory.path,
          workspaceIdentity: singleWorkspace.identity,
          outputIsDirectory: false,
        ),
      );
      File(p.join(singleWorkspace.directory.path, 'payload', 'only.txt'))
        ..createSync(recursive: true)
        ..writeAsStringSync('one');
      final prepared = await singleWorkspace.prepareOutput(single, {0});
      expect(prepared, isA<File>());
      final target = p.join(parent.path, 'only.txt');
      await singleWorkspace.publish(prepared, target);
      expect(File(target).readAsStringSync(), 'one');
      expect(await singleWorkspace.recoverPublication(), isTrue);
    });

    test('journal does not adopt an existing destination or a later substitute', () async {
      final prepared = await workspace.prepareOutput(metadata, selected);
      Directory(destination).createSync();
      await expectLater(workspace.publish(prepared, destination), throwsA(isA<DownloadError>()));
      final reader = DownloadStore.open(databasePath);
      addTearDown(reader.close);
      expect(reader.getTorrent('job')!.publication, isNotNull);
      final reopened = TorrentWorkspace.reopen(reader, reader.getTorrent('job')!);
      expect(await reopened.recoverPublication(), isFalse);
      expect(Directory(destination).listSync(), isEmpty);
      expect(File(p.join(prepared.path, 'nested', 'keep.txt')).readAsStringSync(), 'yes');
      Directory(destination).deleteSync();
      await workspace.publish(prepared, destination);
      expect(await reopened.recoverPublication(), isTrue);
      Directory(destination).renameSync(p.join(parent.path, 'moved'));
      final substitute = Directory(destination)..createSync();
      expect(await reopened.recoverPublication(), isFalse);
      expect(substitute.existsSync(), isTrue);
    });

    test('restages selected output beside a new destination without moving the payload', () async {
      final other = Directory(p.join(parent.path, 'other'))..createSync();
      final prepared = await workspace.prepareOutput(metadata, selected, publicationParent: other);
      expect(p.isWithin(other.path, prepared.path), isTrue);
      final target = p.join(other.path, 'renamed');
      await workspace.publish(prepared, target);
      expect(File(p.join(target, 'nested', 'keep.txt')).readAsStringSync(), 'yes');
      expect(File(p.join(target, 'empty.txt')).lengthSync(), 0);
      expect(File(p.join(workspace.directory.path, 'payload', 'sample', 'nested', 'keep.txt'))
          .readAsStringSync(), 'yes');
      final saved = store.getTorrent('job')!;
      expect(saved.workspacePath, workspace.directory.path);
      expect(p.isWithin(other.path, saved.publication!.stagingPath!), isTrue);
      final reopened = TorrentWorkspace.reopen(store, saved);
      expect(await reopened.recoverPublication(), isTrue);
    });

    final alternateVolume = Platform.environment['PDM_TEST_ALTERNATE_VOLUME'];
    test('publishes across volumes only after restaging beside the destination', () async {
      final other = Directory(alternateVolume!).createTempSync('pdm-torrent-output-');
      addTearDown(() => other.deleteSync(recursive: true));
      final target = p.join(other.path, 'result');
      final initial = await workspace.prepareOutput(metadata, selected);
      await expectLater(workspace.publish(initial, target), throwsA(isA<FileSystemException>()));
      expect(Directory(target).existsSync(), isFalse);
      final restaged = await workspace.prepareOutput(metadata, selected, publicationParent: other);
      await workspace.publish(restaged, target);
      expect(File(p.join(target, 'nested', 'keep.txt')).readAsStringSync(), 'yes');
      expect(File(p.join(workspace.directory.path, 'payload', 'sample', 'nested', 'keep.txt'))
          .readAsStringSync(), 'yes');
      expect(await workspace.recoverPublication(), isTrue);
    }, skip: alternateVolume == null ? 'No alternate test volume supplied' : false);

    test('does not copy through a substituted staging directory', () async {
      final outside = Directory(p.join(parent.path, 'outside'))..createSync();
      File(p.join(outside.path, 'keep.txt')).writeAsStringSync('no!');
      final nested = Directory(p.join(workspace.directory.path, 'payload', 'sample', 'nested'));
      nested.renameSync(p.join(parent.path, 'original'));
      Link(nested.path).createSync(outside.path);
      await expectLater(workspace.prepareOutput(metadata, selected), throwsA(isA<FileSystemException>()));
      expect(File(p.join(outside.path, 'keep.txt')).readAsStringSync(), 'no!');
      expect(Directory(destination).existsSync(), isFalse);
    });

    test('does not reopen or copy from a replacement workspace root', () async {
      workspace.directory.renameSync(p.join(parent.path, 'original'));
      workspace.directory.createSync();
      expect(() => TorrentWorkspace.reopen(store, store.getTorrent('job')!),
          throwsA(isA<FileSystemException>()));
      await expectLater(workspace.prepareOutput(metadata, selected),
          throwsA(isA<FileSystemException>()));
      expect(workspace.directory.listSync(), isEmpty);
    });

    test('discard removes owned staging but preserves published output', () async {
      final other = Directory(p.join(parent.path, 'other'))..createSync();
      final prepared = await workspace.prepareOutput(metadata, selected, publicationParent: other);
      final target = p.join(other.path, 'result');
      await workspace.publish(prepared, target);
      final saved = store.getTorrent('job')!;
      final reopened = TorrentWorkspace.reopen(store, saved);
      expect(reopened.discard(), isTrue);
      expect(workspace.directory.existsSync(), isFalse);
      expect(Directory(saved.publication!.stagingPath!).existsSync(), isFalse);
      expect(File(p.join(target, 'nested', 'keep.txt')).readAsStringSync(), 'yes');
    });

    test('discard reclaims alternate staging prepared before the publish journal', () async {
      final other = Directory(p.join(parent.path, 'other'))..createSync();
      final prepared = await workspace.prepareOutput(metadata, selected, publicationParent: other);
      expect(store.getTorrent('job')!.publication, isNull);
      expect(Directory(prepared.path).existsSync(), isTrue);
      final reopened = TorrentWorkspace.reopen(store, store.getTorrent('job')!);
      expect(reopened.discard(), isTrue);
      expect(other.listSync(), isEmpty);
    });

    test('discard leaves a replaced workspace and its content intact', () {
      workspace.directory.renameSync(p.join(parent.path, 'original'));
      final sentinel = File(p.join(workspace.directory.path, 'unrelated'))
        ..createSync(recursive: true)
        ..writeAsStringSync('keep');
      expect(workspace.discard(), isFalse);
      expect(sentinel.readAsStringSync(), 'keep');
    });

    test('discard refuses a staging tree containing a link', () {
      final outside = File(p.join(parent.path, 'unrelated'))..writeAsStringSync('keep');
      Link(p.join(workspace.directory.path, 'alias')).createSync(outside.path);
      expect(workspace.discard(), isFalse);
      expect(outside.readAsStringSync(), 'keep');
      expect(File(p.join(workspace.directory.path, 'payload', 'sample', 'nested', 'keep.txt'))
          .readAsStringSync(), 'yes');
    });

    test('does not replace a previous successful publication journal', () async {
      final prepared = await workspace.prepareOutput(metadata, selected);
      final second = TorrentWorkspace.reopen(store, store.getTorrent('job')!);
      final otherPrepared = await second.prepareOutput(metadata, selected);
      await workspace.publish(prepared, destination);
      final otherTarget = p.join(parent.path, 'other');
      await expectLater(second.publish(otherPrepared, otherTarget), throwsStateError);
      expect(store.getTorrent('job')!.publication!.destination, destination);
      expect(Directory(otherTarget).existsSync(), isFalse);
    });

    test('does not publish after the prepared directory is substituted', () async {
      final prepared = await workspace.prepareOutput(metadata, selected) as Directory;
      prepared.renameSync(p.join(parent.path, 'original'));
      Directory(prepared.path).createSync();
      await expectLater(workspace.publish(prepared, destination), throwsA(isA<FileSystemException>()));
      expect(Directory(destination).existsSync(), isFalse);
      expect(Directory(prepared.path).existsSync(), isTrue);
    });
  }, skip: !Platform.isLinux);
}
