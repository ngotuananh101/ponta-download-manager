import 'dart:io';
import 'dart:math';

import 'package:download_recovery/download_recovery.dart';
import 'package:download_storage/download_storage.dart';
import 'package:path/path.dart' as p;

import 'torrent_input.dart';

/// Job-owned staging and publication. Call only after the transfer has drained
/// when preparing or publishing output. Keep the payload until the caller
/// records completion; a publication failure does not discard partials.
final class TorrentWorkspace {
  TorrentWorkspace._(this.directory, this.identity, this._store, this._id);

  final Directory directory;
  final String identity;
  final DownloadStore _store;
  final String _id;
  ({String path, String container, String identity, bool directory,
    String stagingPath, String stagingIdentity})? _prepared;
  ({String path, String identity, bool separate})? _outputCopy;

  static TorrentWorkspace create(
    Directory parent, {
    required DownloadStore store,
    required String downloadId,
  }) {
    final parentPath = parent.absolute.path;
    final anchor = AnchoredDirectory.open(parentPath);
    try {
      final name = '.pdm-torrent-${_randomToken()}';
      final root = anchor.createChild(name);
      try {
        return TorrentWorkspace._(
          Directory(p.join(parentPath, name)), root.identity, store, downloadId,
        );
      } finally {
        root.close();
      }
    } finally {
      anchor.close();
    }
  }

  static TorrentWorkspace _fromRecord(DownloadStore store, TorrentRecord record) =>
      TorrentWorkspace._(Directory(record.workspacePath), record.workspaceIdentity, store, record.downloadId);

  static bool discardRecorded(DownloadStore store, TorrentRecord record) =>
      _fromRecord(store, record).discard();

  static TorrentWorkspace reopen(DownloadStore store, TorrentRecord record) {
    final workspace = _fromRecord(store, record);
    workspace._openRoot().close();
    return workspace;
  }

  AnchoredDirectory _openRoot() {
    final root = AnchoredDirectory.open(directory.path);
    if (root.identity == identity) return root;
    root.close();
    throw FileSystemException('Torrent workspace identity changed');
  }

  Future<FileSystemEntity> prepareOutput(
    TorrentMetadata metadata,
    Set<int> selected, {
    Directory? publicationParent,
  }) async {
    final record = _store.getTorrent(_id);
    if (record == null || record.workspaceIdentity != identity ||
        record.workspacePath != directory.path || record.infoHash != metadata.infoHash ||
        record.outputIsDirectory != metadata.isMultiFile || selected.isEmpty ||
        selected.length != record.selectedIndices.length ||
        !selected.containsAll(record.selectedIndices) ||
        selected.any((index) => index < 0 || index >= metadata.files.length ||
            metadata.files[index].isPadding)) {
      throw StateError('Invalid torrent publication selection');
    }
    if (record.publication != null && _hasPublishedOutput()) {
      throw StateError('Torrent output already published');
    }
    _prepared = null;
    final root = _openRoot();
    AnchoredDirectory? separate;
    try {
      var stagingPath = directory.path;
      if (publicationParent != null) {
        final parentPath = publicationParent.absolute.path;
        if (p.equals(parentPath, directory.path) || p.isWithin(directory.path, parentPath)) {
          throw FileSystemException('Publication staging cannot be nested in the payload workspace');
        }
        final parent = AnchoredDirectory.open(parentPath);
        try {
          final name = '.pdm-torrent-output-${_randomToken()}';
          final created = separate = parent.createChild(name);
          stagingPath = p.join(parentPath, name);
          try {
            _store.saveTorrentStagingRoot(_id, stagingPath, created.identity);
            _outputCopy = (path: stagingPath, identity: created.identity, separate: true);
          } catch (_) {
            parent.removeOwnedChild(name, created.identity);
            rethrow;
          }
        } finally {
          parent.close();
        }
      }
      final staging = separate ?? root;
      final payload = root.openChild('payload');
      try {
        final outputName = 'output-${_randomToken()}';
        final output = staging.createChild(outputName);
        try {
          final outputPath = p.join(stagingPath, outputName);
          if (separate == null) {
            _outputCopy = (path: outputPath, identity: output.identity, separate: false);
          }
          for (final index in selected) {
            final file = metadata.files[index];
            final inputDirs = [if (metadata.isMultiFile) metadata.name, ...file.path.take(file.path.length - 1)];
            final outputDirs = file.path.take(file.path.length - 1);
            final source = _openParents(payload, inputDirs);
            try {
              final target = _openParents(output, outputDirs, create: true);
              try {
                await _copy(source, target, file.path.last, file.length);
              } finally {
                if (!identical(target, output)) target.close();
              }
            } finally {
              if (!identical(source, payload)) source.close();
            }
          }
          final path = metadata.isMultiFile
              ? outputPath
              : p.join(outputPath, metadata.files.single.path.single);
          final preparedIdentity = metadata.isMultiFile ? output.identity : publicationIdentity(
            p.join(output.path, metadata.files.single.path.single), directory: false,
          );
          if (preparedIdentity == null) throw FileSystemException('Cannot prove output identity');
          _prepared = (
            path: path, container: outputName, identity: preparedIdentity,
            directory: metadata.isMultiFile,
            stagingPath: stagingPath, stagingIdentity: staging.identity,
          );
          return metadata.isMultiFile ? Directory(path) : File(path);
        } finally {
          output.close();
        }
      } finally {
        payload.close();
      }
    } finally {
      separate?.close();
      root.close();
    }
  }

  Future<void> publish(FileSystemEntity prepared, String destination) async {
    final staged = _prepared;
    if (staged == null || staged.path != prepared.path) {
      throw StateError('Torrent output was not prepared by this workspace');
    }
    final target = File(destination).absolute.path;
    final normalized = p.normalize(target);
    if (target != normalized || p.equals(normalized, directory.path) ||
        p.isWithin(directory.path, normalized)) {
      throw FileSystemException('Invalid torrent destination');
    }
    final parent = AnchoredDirectory.open(p.dirname(target));
    try {
      if (parent.identity == identity) throw FileSystemException('Invalid torrent destination');
      final root = _openRoot();
      AnchoredDirectory? separate;
      try {
        if (staged.stagingPath != directory.path) {
          separate = AnchoredDirectory.open(staged.stagingPath);
        }
        final staging = separate ?? root;
        if (staging.identity != staged.stagingIdentity ||
            p.equals(staged.stagingPath, target) || p.isWithin(staged.stagingPath, target)) {
          throw FileSystemException('Invalid torrent publication staging');
        }
        final output = staging.openChild(staged.container);
        try {
          final source = staged.directory
              ? p.join(staging.path, staged.container)
              : p.join(output.path, p.basename(staged.path));
          if (publicationIdentity(source, directory: staged.directory) != staged.identity) {
            throw FileSystemException('Prepared torrent output changed');
          }
          if (_hasPublishedOutput()) throw StateError('Torrent output already published');
          final anchoredTarget = p.join(parent.path, p.basename(target));
          _store.setTorrentPublication(_id, TorrentPublication(
            preparedIdentity: staged.identity, destination: target,
            stagingPath: separate == null ? null : staged.stagingPath,
            stagingIdentity: separate == null ? null : staged.stagingIdentity,
          ));
          if (staged.directory) {
            publishDirectoryWithoutReplacing(Directory(source), anchoredTarget);
          } else {
            publishWithoutReplacing(File(source), anchoredTarget);
          }
          if (publicationIdentity(anchoredTarget, directory: staged.directory) != staged.identity ||
              !_hasPublishedOutput()) {
            throw FileSystemException('Cannot prove torrent publication');
          }
          _prepared = null;
        } finally {
          output.close();
        }
      } finally {
        separate?.close();
        root.close();
      }
    } finally {
      parent.close();
    }
  }

  Future<bool> recoverPublication() async => _hasPublishedOutput();

  bool _hasPublishedOutput() {
    final record = _store.getTorrent(_id);
    final publication = record?.publication;
    if (record == null || publication == null || record.workspaceIdentity != identity ||
        record.workspacePath != directory.path || !p.isAbsolute(publication.destination)) {
      return false;
    }
    final path = publication.destination;
    try {
      final parent = AnchoredDirectory.open(p.dirname(path));
      try {
        return publicationIdentity(
          p.join(parent.path, p.basename(path)), directory: record.outputIsDirectory,
        ) == publication.preparedIdentity;
      } finally {
        parent.close();
      }
    } on FileSystemException {
      return false;
    }
  }

  /// Reclaims only this attempt's copied output, retaining verified payload.
  /// The publication journal remains available to recognize a successful rename.
  void discardOutputCopy() {
    final copy = _outputCopy;
    if (copy == null) return;
    final protectedPath = _store.getTorrent(_id)?.publication?.destination;
    if (copy.separate) {
      if (_discardRoot(copy.path, copy.identity, _alternateRootName, protectedPath: protectedPath)) {
        _store.forgetTorrentStagingRoot(_id, copy.path, copy.identity);
      }
    } else if (protectedPath == null ||
        (!p.equals(protectedPath, copy.path) && !p.isWithin(copy.path, protectedPath))) {
      try {
        final root = _openRoot();
        try {
          root.removeOwnedChild(p.basename(copy.path), copy.identity);
        } finally {
          root.close();
        }
      } on FileSystemException {
        // Do not touch an unavailable or replaced workspace.
      }
    }
    _prepared = null;
    _outputCopy = null;
  }

  /// Rolls back a just-created workspace when its parent row cannot be saved.
  void discardUncommitted() {
    if (_store.getDownload(_id) == null) {
      _discardRoot(directory.path, identity, _workspaceRootName);
    }
  }

  /// Discards only recorded staging roots after the caller drains the worker.
  /// Never removes the journal destination, even for completed jobs.
  bool discard() {
    final record = _store.getTorrent(_id);
    if (record == null || record.workspacePath != directory.path ||
        record.workspaceIdentity != identity) {
      return false;
    }
    final publication = record.publication;
    var allRemoved = true;
    for (final staging in _store.getTorrentStagingRoots(_id)) {
      if (_discardRoot(staging.path, staging.identity, _alternateRootName,
          protectedPath: publication?.destination)) {
        _store.forgetTorrentStagingRoot(_id, staging.path, staging.identity);
      } else {
        allRemoved = false;
      }
    }
    return allRemoved && _discardRoot(directory.path, identity, _workspaceRootName,
      protectedPath: publication?.destination);
  }

  static final _workspaceRootName = RegExp(r'^\.pdm-torrent-[a-f0-9]{32}$');
  static final _alternateRootName = RegExp(r'^\.pdm-torrent-output-[a-f0-9]{32}$');

  static bool _discardRoot(String path, String expectedIdentity, RegExp rootName, {
    String? protectedPath,
  }) {
    if (!p.isAbsolute(path) || path != p.normalize(path) ||
        !rootName.hasMatch(p.basename(path)) ||
        (protectedPath != null &&
            (p.equals(path, protectedPath) || p.isWithin(path, protectedPath)))) {
      return false;
    }
    try {
      final parent = AnchoredDirectory.open(p.dirname(path));
      try {
        return parent.removeOwnedChild(p.basename(path), expectedIdentity);
      } finally {
        parent.close();
      }
    } on FileSystemException {
      return false;
    } on UnsupportedError {
      return false;
    }
  }

  static AnchoredDirectory _openParents(
    AnchoredDirectory root,
    Iterable<String> names, {
    bool create = false,
  }) {
    var directory = root;
    try {
      for (final name in names) {
        final next = create && FileSystemEntity.typeSync(
          p.join(directory.path, name), followLinks: false,
        ) == FileSystemEntityType.notFound
            ? directory.createChild(name)
            : directory.openChild(name);
        if (!identical(directory, root)) directory.close();
        directory = next;
      }
      return directory;
    } catch (_) {
      if (!identical(directory, root)) directory.close();
      rethrow;
    }
  }

  static Future<void> _copy(AnchoredDirectory source, AnchoredDirectory target,
      String name, int length) async {
    final input = source.openFileForRead(name);
    try {
      if (await input.length() != length) throw FileSystemException('Incomplete staged file');
      final output = target.createFileForWrite(name);
      try {
        var remaining = length;
        while (remaining > 0) {
          final bytes = await input.read(min(remaining, 256 * 1024));
          if (bytes.isEmpty) throw FileSystemException('Staged file truncated during copy');
          await output.writeFrom(bytes);
          remaining -= bytes.length;
        }
        await output.flush();
      } finally {
        await output.close();
      }
    } finally {
      await input.close();
    }
  }

  static String _randomToken() {
    final random = Random.secure();
    return List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  }
}
