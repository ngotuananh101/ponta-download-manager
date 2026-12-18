import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:download_storage/download_storage.dart';
import 'package:pdm_engine/src/torrent/dtorrent_backend.dart';
import 'package:pdm_engine/src/torrent/torrent_input.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  test('does not prepare a transfer in a directory with the wrong job identity', () async {
    final parent = Directory.systemTemp.createTempSync('pdm-torrent-transfer-');
    addTearDown(() => parent.deleteSync(recursive: true));
    final workspace = Directory(p.join(parent.path, 'workspace'))..createSync();
    final expected = publicationIdentity(workspace.path, directory: true)!;
    workspace.renameSync(p.join(parent.path, 'old'));
    workspace.createSync();
    final metadata = parseMetainfo(Uint8List.fromList(ascii.encode(
      'd4:infod6:lengthi0e4:name5:empty12:piece lengthi4e6:pieces0:ee',
    )));
    final transfer = DTorrentBackend().prepareTransfer(metadata,
      workspace: workspace, workspaceIdentity: expected, selected: {0},
    );
    addTearDown(() => transfer.stop(checkpoint: false));
    await expectLater(transfer.start(), throwsStateError);
    expect(workspace.listSync(), isEmpty);
  }, skip: !Platform.isLinux);
}
