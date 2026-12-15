import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:download_external/download_external.dart';
import 'package:test/test.dart';

void main() {
  late Directory temp;
  setUp(() async => temp = await Directory.systemTemp.createTemp('installer-'));
  tearDown(() async => temp.delete(recursive: true));

  ExternalToolRelease release(
    List<int> bytes, {
    String? digest,
    ExternalTool tool = ExternalTool.ytDlp,
  }) => ExternalToolRelease(
    tool: tool,
    version: tool == ExternalTool.ytDlp ? '2026.11.19' : '0.19.0',
    url: Uri.https('github.com', '/binary'),
    sha256: digest ?? sha256.convert(bytes).toString(),
    sizeBytes: bytes.length,
    archiveFormat: ToolArchiveFormat.executable,
    releaseId: '1',
  );

  test(
    'digest mismatch leaves old binary untouched and never executes downloaded bytes',
    () async {
      final old = await File('${temp.path}/yt-dlp').writeAsString('old');
      var processes = 0;
      final client = ExternalToolReleaseClient(
        cacheDirectory: temp,
        request: (_, _) async =>
            ToolHttpResponse(200, {}, Stream.value([1, 2, 3])),
      );
      final installer = ExternalToolInstaller(
        userToolsDirectory: temp,
        releases: client,
        runProcess: (_, _) async {
          processes++;
          return ProcessResult(1, 0, '2026.11.19', '');
        },
      );
      final result = await installer.install(
        release([1, 2, 3], digest: 'a' * 64),
      );
      expect(result.changed, isFalse);
      expect(result.error, contains('SHA-256'));
      expect(processes, 0);
      expect(await old.readAsString(), 'old');
      expect((await temp.list().toList()).map((e) => e.path), [old.path]);
    },
  );

  test(
    'installs verified executable then removes only managed files',
    () async {
      final unrelated = await File(
        '${temp.path}/pdm-native-host',
      ).writeAsString('keep');
      final client = ExternalToolReleaseClient(
        cacheDirectory: temp,
        request: (_, _) async =>
            ToolHttpResponse(200, {}, Stream.value([1, 2, 3])),
      );
      final installer = ExternalToolInstaller(
        userToolsDirectory: temp,
        releases: client,
        runProcess: (executable, args) async {
          expect(args, ['--version']);
          expect(await File(executable).readAsBytes(), [1, 2, 3]);
          return ProcessResult(1, 0, '2026.11.19', '');
        },
      );
      expect((await installer.install(release([1, 2, 3]))).changed, isTrue);
      expect(await File('${temp.path}/yt-dlp').readAsBytes(), [1, 2, 3]);
      expect((await installer.remove(ExternalTool.ytDlp)).changed, isTrue);
      expect(await unrelated.readAsString(), 'keep');
      expect(await File('${temp.path}/yt-dlp').exists(), isFalse);
    },
  );

  test(
    'accepts a patch-level ffmpeg build from the selected release family',
    () async {
      final bytes = [1, 2, 3];
      final client = ExternalToolReleaseClient(
        cacheDirectory: temp,
        request: (_, _) async => ToolHttpResponse(200, {}, Stream.value(bytes)),
      );
      final installer = ExternalToolInstaller(
        userToolsDirectory: temp,
        releases: client,
        runProcess: (_, _) async =>
            ProcessResult(1, 0, 'ffmpeg version n9.0.1-12-gabc', ''),
      );
      final result = await installer.install(
        ExternalToolRelease(
          tool: ExternalTool.ffmpeg,
          version: '9.0',
          url: Uri.https('github.com', '/archive'),
          sha256: sha256.convert(bytes).toString(),
          sizeBytes: bytes.length,
          archiveFormat: ToolArchiveFormat.executable,
          releaseId: '1',
        ),
      );
      expect(result.changed, isTrue, reason: result.error);
    },
  );

  test(
    'replacement failure preserves old binary and reports unchanged',
    () async {
      final old = await File('${temp.path}/yt-dlp').writeAsString('old');
      final bytes = [1, 2, 3];
      final client = ExternalToolReleaseClient(
        cacheDirectory: temp,
        request: (_, _) async => ToolHttpResponse(200, {}, Stream.value(bytes)),
      );
      final installer = ExternalToolInstaller(
        userToolsDirectory: temp,
        releases: client,
        runProcess: (_, _) async => ProcessResult(1, 0, '2026.11.19', ''),
        replaceFile: (_, _) async =>
            throw const FileSystemException('sharing violation'),
      );
      final result = await installer.install(release(bytes));
      expect(result.changed, isFalse);
      expect(result.error, contains('sharing violation'));
      expect(await old.readAsString(), 'old');
    },
  );

  test(
    'delete failure retains managed executable and reports unchanged',
    () async {
      final binary = await File('${temp.path}/yt-dlp').writeAsString('old');
      final installer = ExternalToolInstaller(
        userToolsDirectory: temp,
        releases: ExternalToolReleaseClient(cacheDirectory: temp),
        deleteFile: (_) async =>
            throw const FileSystemException('sharing violation'),
      );
      final result = await installer.remove(ExternalTool.ytDlp);
      expect(result.changed, isFalse);
      expect(result.error, contains('sharing violation'));
      expect(await binary.readAsString(), 'old');
    },
  );

  test('failed version verification retains previous binary', () async {
    final old = await File('${temp.path}/yt-dlp').writeAsString('old');
    final client = ExternalToolReleaseClient(
      cacheDirectory: temp,
      request: (_, _) async =>
          ToolHttpResponse(200, {}, Stream.value([1, 2, 3])),
    );
    final installer = ExternalToolInstaller(
      userToolsDirectory: temp,
      releases: client,
      runProcess: (_, _) async => ProcessResult(1, 0, '2020.01.01', ''),
    );
    expect((await installer.install(release([1, 2, 3]))).changed, isFalse);
    expect(await old.readAsString(), 'old');
  });

  for (final windows in [false, true]) {
    test(
      '${windows ? 'zip' : 'tar.xz'} extraction does not send progress callback state to isolate',
      () async {
        final name = windows ? 'ffmpeg.exe' : 'ffmpeg';
        final archive = Archive()
          ..add(ArchiveFile('distribution/bin/$name', 3, [1, 2, 3]));
        final bytes = windows
            ? ZipEncoder().encode(archive)
            : XZEncoder().encodeBytes(TarEncoder().encode(archive));
        final client = ExternalToolReleaseClient(
          cacheDirectory: temp,
          request: (_, _) async =>
              ToolHttpResponse(200, {}, Stream.value(bytes)),
        );
        final installer = ExternalToolInstaller(
          userToolsDirectory: temp,
          releases: client,
          isWindows: windows,
          runProcess: (_, _) async =>
              ProcessResult(1, 0, 'ffmpeg version 9.0', ''),
        );
        // A UI progress callback can retain unsendable Riverpod/Future state.
        // ReceivePort provides a deterministic equivalent without a Flutter dependency.
        final progressPort = ReceivePort();
        addTearDown(progressPort.close);
        final phases = <String>[];
        final result = await installer.install(
          ExternalToolRelease(
            tool: ExternalTool.ffmpeg,
            version: '9.0',
            url: Uri.https('github.com', '/archive'),
            sha256: sha256.convert(bytes).toString(),
            sizeBytes: bytes.length,
            archiveFormat: windows
                ? ToolArchiveFormat.zip
                : ToolArchiveFormat.tarXz,
            releaseId: '1',
          ),
          onProgress: (progress) {
            progressPort.sendPort.send(progress.phase);
            phases.add(progress.phase);
          },
        );
        expect(result.error, isNull);
        expect(result.changed, isTrue);
        expect(await File('${temp.path}/$name').readAsBytes(), [1, 2, 3]);
        expect(phases, containsAll(['Downloading', 'Verifying']));
      },
    );

    for (final unsafe in [false, true]) {
      test(
        '${windows ? 'zip' : 'tar.xz'} extracts only ffmpeg and rejects traversal=$unsafe',
        () async {
          final name = windows ? 'ffmpeg.exe' : 'ffmpeg';
          final archive = Archive()
            ..add(ArchiveFile('distribution/bin/$name', 3, [1, 2, 3]))
            ..add(
              ArchiveFile(unsafe ? '../escape' : 'distribution/readme', 1, [9]),
            );
          final bytes = windows
              ? ZipEncoder().encode(archive)
              : XZEncoder().encodeBytes(TarEncoder().encode(archive));
          final client = ExternalToolReleaseClient(
            cacheDirectory: temp,
            request: (_, _) async =>
                ToolHttpResponse(200, {}, Stream.value(bytes)),
          );
          final installer = ExternalToolInstaller(
            userToolsDirectory: temp,
            releases: client,
            isWindows: windows,
            runProcess: (path, args) async {
              expect(args, ['-version']);
              expect(await File(path).readAsBytes(), [1, 2, 3]);
              return ProcessResult(1, 0, 'ffmpeg version 9.0', '');
            },
          );
          final result = await installer.install(
            ExternalToolRelease(
              tool: ExternalTool.ffmpeg,
              version: '9.0',
              url: Uri.https('github.com', '/archive'),
              sha256: sha256.convert(bytes).toString(),
              sizeBytes: bytes.length,
              archiveFormat: windows
                  ? ToolArchiveFormat.zip
                  : ToolArchiveFormat.tarXz,
              releaseId: '1',
            ),
          );
          expect(result.changed, !unsafe, reason: result.error);
          expect(await File('${temp.path}/$name').exists(), !unsafe);
          expect(await File('${temp.path}/readme').exists(), isFalse);
        },
      );
    }
  }

  for (final property in [32, 34, 40]) {
    test('tar.xz accepts LZMA2 dictionary property $property', () async {
      final tar = TarEncoder().encode(
        Archive()..add(ArchiveFile('distribution/bin/ffmpeg', 3, [1, 2, 3])),
      );
      // Properties 32, 34 and 40 declare 256 MiB, 512 MiB and 4 GiB - 1.
      // Stored LZMA2 chunks need no large allocation or large fixture.
      final bytes = _xzWithDictionary(tar, property);
      final result = await _installArchive(temp, bytes, windows: false);
      expect(result.changed, isTrue, reason: result.error);
      expect(await File('${temp.path}/ffmpeg').readAsBytes(), [1, 2, 3]);
      expect((await temp.list().toList()).map((e) => e.path), [
        '${temp.path}/ffmpeg',
      ]);
    });
  }

  test(
    'tar.xz accepts total logical entry sizes above 2 GiB without expanding unrelated sparse files',
    () async {
      final metadata = utf8.encode(
        _paxRecord('GNU.sparse.map', '0,1') +
            _paxRecord('GNU.sparse.size', '2147483649'),
      );
      final tar = _tarEntries([
        _tarEntry('distribution/sparse.pax', metadata, type: 'x'),
        _tarEntry('distribution/large-data', [9]),
        _tarEntry('distribution/bin/ffmpeg', [1, 2, 3]),
      ]);
      // This is a valid sparse entry, not a truncated multi-gigabyte payload.
      final decoded = TarDecoder().decodeBytes(tar, verify: true);
      expect(decoded.findFile('distribution/large-data')!.size, 2147483649);
      expect(tar.length, lessThan(8192));
      final result = await _installArchive(
        temp,
        XZEncoder().encodeBytes(tar),
        windows: false,
      );
      expect(result.changed, isTrue, reason: result.error);
      expect(await File('${temp.path}/ffmpeg').readAsBytes(), [1, 2, 3]);
      expect((await temp.list().toList()).map((e) => e.path), [
        '${temp.path}/ffmpeg',
      ]);
    },
  );

  test(
    'zip executable above the old 512 MiB cap still undergoes content integrity checks',
    () async {
      final bytes = ZipEncoder().encode(
        Archive()
          ..add(ArchiveFile('distribution/bin/ffmpeg.exe', 3, [1, 2, 3])),
      );
      // A small, deliberately inconsistent archive exercises selection without
      // writing 512 MiB. The decoder must reject its size mismatch, not a cap.
      var patched = false;
      for (var i = 0; i + 28 <= bytes.length; i++) {
        if (bytes[i] == 0x50 &&
            bytes[i + 1] == 0x4b &&
            bytes[i + 2] == 0x01 &&
            bytes[i + 3] == 0x02) {
          // Central directory uncompressed size = 512 MiB + 1, little endian.
          bytes.setRange(i + 24, i + 28, [1, 0, 0, 32]);
          patched = true;
          break;
        }
      }
      expect(patched, isTrue);
      final old = await File('${temp.path}/ffmpeg.exe').writeAsString('old');
      final result = await _installArchive(temp, bytes, windows: true);
      expect(result.changed, isFalse);
      expect(result.error, contains('uncompressed size'));
      expect(await old.readAsString(), 'old');
      expect((await temp.list().toList()).map((e) => e.path), [old.path]);
    },
  );

  for (final windows in [false, true]) {
    final name = windows ? 'ffmpeg.exe' : 'ffmpeg';
    for (final badName in [
      '../escape',
      '/escape',
      r'distribution\escape',
      'C:escape',
    ]) {
      test(
        '${windows ? 'zip' : 'tar.xz'} unsafe path $badName preserves existing executable and cleans staging',
        () async {
          final archive = Archive()
            ..add(ArchiveFile('distribution/bin/$name', 3, [1, 2, 3]))
            ..add(ArchiveFile(badName, 1, [9]));
          final bytes = windows
              ? ZipEncoder().encode(archive)
              : XZEncoder().encodeBytes(TarEncoder().encode(archive));
          if (windows && badName.contains('\\')) {
            // ZipEncoder normalizes backslashes, so restore the unsafe name in
            // both local and central headers without changing entry content.
            const normalized = 'distribution/escape';
            for (var i = 0; i + normalized.length <= bytes.length; i++) {
              if (String.fromCharCodes(
                    bytes.sublist(i, i + normalized.length),
                  ) ==
                  normalized) {
                bytes[i + 12] = 0x5c;
              }
            }
          }
          await _expectRejectedArchive(
            temp,
            bytes,
            windows: windows,
            error: 'Unsafe archive entry',
          );
        },
      );
    }

    test(
      '${windows ? 'zip' : 'tar.xz'} rejects duplicate executable and cleans staging',
      () async {
        final archive = Archive()
          ..add(ArchiveFile('first/bin/$name', 3, [1, 2, 3]))
          ..add(ArchiveFile('second/bin/$name', 3, [4, 5, 6]));
        final bytes = windows
            ? ZipEncoder().encode(archive)
            : XZEncoder().encodeBytes(TarEncoder().encode(archive));
        await _expectRejectedArchive(
          temp,
          bytes,
          windows: windows,
          error: 'duplicate',
        );
      },
    );

    test('${windows ? 'zip' : 'tar.xz'} rejects empty executable', () async {
      final archive = Archive()
        ..add(ArchiveFile('distribution/bin/$name', 0, []));
      final bytes = windows
          ? ZipEncoder().encode(archive)
          : XZEncoder().encodeBytes(TarEncoder().encode(archive));
      await _expectRejectedArchive(
        temp,
        bytes,
        windows: windows,
        error: 'Invalid',
      );
    });

    test('${windows ? 'zip' : 'tar.xz'} rejects symbolic links', () async {
      final archive = Archive()
        ..add(ArchiveFile('distribution/bin/$name', 3, [1, 2, 3]))
        ..add(ArchiveFile.symlink('distribution/link', 'bin/$name'));
      final bytes = windows
          ? ZipEncoder().encode(archive)
          : XZEncoder().encodeBytes(TarEncoder().encode(archive));
      await _expectRejectedArchive(
        temp,
        bytes,
        windows: windows,
        error: 'Unsafe archive entry',
      );
    });

    test(
      '${windows ? 'zip' : 'tar.xz'} retains archive entry count guard',
      () async {
        final archive = Archive()
          ..add(ArchiveFile('distribution/bin/$name', 3, [1, 2, 3]));
        for (var i = 0; i < 10000; i++) {
          archive.add(ArchiveFile('distribution/data/$i', 0, []));
        }
        final bytes = windows
            ? ZipEncoder().encode(archive)
            : XZEncoder().encodeBytes(TarEncoder().encode(archive));
        await _expectRejectedArchive(
          temp,
          bytes,
          windows: windows,
          error: 'Unsafe archive entry',
        );
      },
    );
  }

  test('tar.xz rejects hard links', () async {
    final tar = _tarEntries([
      _tarEntry('distribution/bin/ffmpeg', [1, 2, 3]),
      _tarEntry(
        'distribution/link',
        [],
        type: '1',
        link: 'distribution/bin/ffmpeg',
      ),
    ]);
    await _expectRejectedArchive(
      temp,
      XZEncoder().encodeBytes(tar),
      windows: false,
      error: 'Unsafe archive entry',
    );
  });

  test('zip rejects unsupported entry types', () async {
    final archive = Archive()
      ..add(ArchiveFile('distribution/bin/ffmpeg.exe', 3, [1, 2, 3]))
      ..add(ArchiveFile('distribution/fifo', 0, [])..mode = 0x1000);
    await _expectRejectedArchive(
      temp,
      ZipEncoder().encode(archive),
      windows: true,
      error: 'Unsafe archive entry',
    );
  });

  for (final corruption in [
    'xz checksum',
    'tar checksum',
    'truncated xz',
    'zip checksum',
  ]) {
    test(
      '$corruption failure preserves existing binary and cleans staging',
      () async {
        final windows = corruption == 'zip checksum';
        final name = windows ? 'ffmpeg.exe' : 'ffmpeg';
        final archive = Archive()
          ..add(ArchiveFile('distribution/bin/$name', 3, [1, 2, 3]));
        var bytes = windows
            ? ZipEncoder().encode(archive)
            : _xzWithDictionary(TarEncoder().encode(archive), 32);
        if (corruption == 'tar checksum') {
          final tar = TarEncoder().encode(archive)..[0] ^= 1;
          bytes = _xzWithDictionary(tar, 32);
        } else if (corruption == 'truncated xz') {
          bytes = bytes.sublist(0, bytes.length - 16);
        } else if (windows) {
          // The central directory CRC-32 starts at byte 16 of its header.
          for (var i = 0; i + 20 < bytes.length; i++) {
            if (bytes[i] == 0x50 &&
                bytes[i + 1] == 0x4b &&
                bytes[i + 2] == 1 &&
                bytes[i + 3] == 2) {
              bytes[i + 16] ^= 1;
              break;
            }
          }
        } else {
          // Stored LZMA2 payload starts after the 12-byte stream header,
          // 12-byte block header and 3-byte chunk header. Leave checks intact.
          bytes[27] ^= 1;
        }
        await _expectRejectedArchive(
          temp,
          bytes,
          windows: windows,
          error: corruption == 'truncated xz'
              ? 'XZ'
              : windows
              ? 'CRC32'
              : 'check',
        );
      },
    );
  }

  test('does not follow a managed executable symlink on removal', () async {
    final outside = await File('${temp.path}/unrelated').writeAsString('keep');
    await Link('${temp.path}/yt-dlp').create(outside.path);
    final installer = ExternalToolInstaller(
      userToolsDirectory: temp,
      releases: ExternalToolReleaseClient(cacheDirectory: temp),
    );
    final result = await installer.remove(ExternalTool.ytDlp);
    expect(result.changed, isFalse);
    expect(result.error, isNotNull);
    expect(await outside.readAsString(), 'keep');
  });
}

List<int> _xzWithDictionary(List<int> tar, int property) {
  final bytes = XZEncoder().encodeBytes(tar);
  // The encoder emits one LZMA2 filter and no optional block lengths.
  expect(bytes.sublist(12, 16), [2, 0, 0x21, 1]);
  bytes[16] = property;
  final crc = getCrc32(bytes.sublist(12, 20));
  for (var i = 0; i < 4; i++) {
    bytes[20 + i] = (crc >> (8 * i)) & 0xff;
  }
  return bytes;
}

TarFile _tarEntry(
  String name,
  List<int> data, {
  String type = '0',
  String? link,
}) => TarFile()
  ..filename = name
  ..fileSize = data.length
  ..typeFlag = type
  ..nameOfLinkedFile = link
  ..contentBytes = Uint8List.fromList(data);

List<int> _tarEntries(List<TarFile> entries) {
  final output = OutputMemoryStream();
  for (final entry in entries) {
    entry.write(output);
  }
  output.writeBytes(List<int>.filled(1024, 0));
  return output.getBytes();
}

String _paxRecord(String key, String value) {
  final record = '$key=$value\n';
  var length = record.length + 2;
  while ('$length $record'.length != length) {
    length = '$length $record'.length;
  }
  return '$length $record';
}

Future<ToolMutationResult> _installArchive(
  Directory temp,
  List<int> bytes, {
  required bool windows,
  ToolProcessRunner? runProcess,
}) {
  final client = ExternalToolReleaseClient(
    cacheDirectory: temp,
    request: (_, _) async => ToolHttpResponse(200, {}, Stream.value(bytes)),
  );
  final installer = ExternalToolInstaller(
    userToolsDirectory: temp,
    releases: client,
    isWindows: windows,
    runProcess:
        runProcess ??
        (_, _) async => ProcessResult(1, 0, 'ffmpeg version 9.0', ''),
  );
  return installer.install(
    ExternalToolRelease(
      tool: ExternalTool.ffmpeg,
      version: '9.0',
      url: Uri.https('github.com', '/archive'),
      sha256: sha256.convert(bytes).toString(),
      sizeBytes: bytes.length,
      archiveFormat: windows ? ToolArchiveFormat.zip : ToolArchiveFormat.tarXz,
      releaseId: '1',
    ),
  );
}

Future<void> _expectRejectedArchive(
  Directory temp,
  List<int> bytes, {
  required bool windows,
  required String error,
}) async {
  final old = await File(
    '${temp.path}/${windows ? 'ffmpeg.exe' : 'ffmpeg'}',
  ).writeAsString('old');
  var processes = 0;
  final result = await _installArchive(
    temp,
    bytes,
    windows: windows,
    runProcess: (_, _) async {
      processes++;
      return ProcessResult(1, 0, 'ffmpeg version 9.0', '');
    },
  );
  expect(result.changed, isFalse);
  expect(result.error, contains(error));
  expect(processes, 0);
  expect(await old.readAsString(), 'old');
  expect((await temp.list().toList()).map((e) => e.path), [old.path]);
}
