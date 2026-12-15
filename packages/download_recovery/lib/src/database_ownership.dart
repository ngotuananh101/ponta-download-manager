import 'dart:io';

import 'package:download_api/download_api.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

/// Holds an exclusive SQLite lock on a separate, persistent lock file.
/// Checkpoint readers can still use the main database. SQLite coordinates
/// its file locks across both connections in one process and other processes.
class DatabaseOwnership {
  DatabaseOwnership._(this.databasePath, this._lock);

  final String databasePath;
  final Database _lock;

  static DatabaseOwnership acquire(String path) {
    // Resolve the actual parent before simplifying '..': a preceding
    // component may be a symlink to a different directory.
    final absolute = p.absolute(path);
    final directory = Directory(p.dirname(absolute));
    if (!directory.existsSync()) directory.createSync(recursive: true);
    final candidate = p.join(
      directory.resolveSymbolicLinksSync(),
      p.basename(absolute),
    );
    final databasePath =
        FileSystemEntity.typeSync(candidate, followLinks: false) ==
            FileSystemEntityType.link
        ? File(candidate).resolveSymbolicLinksSync()
        : candidate;
    final lock = sqlite3.open('$databasePath.engine-lock');
    try {
      lock.execute('BEGIN EXCLUSIVE;');
      return DatabaseOwnership._(databasePath, lock);
    } on SqliteException catch (error) {
      lock.close();
      if (error.resultCode == 5 || error.resultCode == 6) {
        throw DownloadError(
          'database-in-use',
          'Another PDM engine is using this database: $databasePath',
        );
      }
      rethrow;
    }
  }

  /// Closing releases the lock. Never unlink the sidecar: another process
  /// may already have opened it and be about to acquire ownership.
  void close() => _lock.close();
}
