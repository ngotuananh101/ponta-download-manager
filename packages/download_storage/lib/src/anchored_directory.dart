import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'publication_identity.dart';

final _libc = DynamicLibrary.process();
final _openAt = _libc.lookupFunction<
  Int Function(Int, Pointer<Utf8>, Int),
  int Function(int, Pointer<Utf8>, int)
>('openat', isLeaf: true);
final _openAtCreate = _libc.lookupFunction<
  Int Function(Int, Pointer<Utf8>, Int, VarArgs<(UnsignedInt,)>),
  int Function(int, Pointer<Utf8>, int, int)
>('openat', isLeaf: true);
final _mkdirAt = _libc.lookupFunction<
  Int Function(Int, Pointer<Utf8>, UnsignedInt),
  int Function(int, Pointer<Utf8>, int)
>('mkdirat', isLeaf: true);
final _close = _libc.lookupFunction<Int Function(Int), int Function(int)>(
  'close', isLeaf: true,
);
final _unlinkAt = _libc.lookupFunction<
  Int Function(Int, Pointer<Utf8>, Int),
  int Function(int, Pointer<Utf8>, int)
>('unlinkat', isLeaf: true);
final _getEffectiveUid = _libc.lookupFunction<UnsignedInt Function(), int Function()>(
  'geteuid', isLeaf: true,
);

// Linux x64 ABI: O_PATH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC.
const _directoryFlags = 0x2b0000;

/// Holds a Linux directory open without following symlink components.
/// Its descriptor path stays bound to the opened object even if renamed.
/// Only use it in this process, before [close], and open descendant
/// directories separately before doing work in them.
final class AnchoredDirectory {
  AnchoredDirectory._(this._fd, this.identity);

  int? _fd;
  final String identity;

  String get path => '/proc/self/fd/$_descriptor';

  int get _descriptor => _fd ?? (throw StateError('Directory anchor is closed'));

  static AnchoredDirectory open(String path) {
    if (!Platform.isLinux || Abi.current() != Abi.linuxX64) {
      throw UnsupportedError('Directory anchors require Linux x64');
    }
    final absolute = p.posix.isAbsolute(path) ? path : p.join(Directory.current.path, path);
    final parts = p.posix.split(absolute).where((part) => part != '/' && part != '.');
    if (parts.any((part) => part == '..' || part.contains('\u0000'))) {
      throw FileSystemException('Invalid directory anchor path');
    }
    var fd = _openDirectory(-100, '/'); // AT_FDCWD
    try {
      for (final part in parts) {
        final next = _openDirectory(fd, part);
        _close(fd);
        fd = next;
      }
      return _identify(fd);
    } catch (_) {
      _close(fd);
      rethrow;
    }
  }

  AnchoredDirectory openChild(String name) {
    _checkComponent(name);
    final fd = _openDirectory(_descriptor, name);
    try {
      return _identify(fd);
    } catch (_) {
      _close(fd);
      rethrow;
    }
  }

  /// Creates a private directory, failing even if the existing child is empty.
  AnchoredDirectory createChild(String name) {
    _checkComponent(name);
    final fd = _descriptor;
    final result = using((arena) => _mkdirAt(
      fd, name.toNativeUtf8(allocator: arena), 0x1c0, // 0700
    ));
    if (result != 0) throw FileSystemException('Cannot create private staging directory');
    return openChild(name);
  }

  /// Opens only a regular child with one link. Verify the held object before
  /// reopening its descriptor, without resolving the original name again.
  RandomAccessFile openFileForRead(String name) => _openFile(name, FileMode.read);

  /// Opens a private file for positioned writes without truncating it.
  RandomAccessFile openFileForUpdate(String name) => _openFile(name, FileMode.append);

  RandomAccessFile _openFile(String name, FileMode mode) {
    _checkComponent(name);
    const fileFlags = 0x2a0000; // O_PATH | O_NOFOLLOW | O_CLOEXEC
    final fd = using((arena) => _openAt(
      _descriptor, name.toNativeUtf8(allocator: arena), fileFlags,
    ));
    if (fd < 0) throw FileSystemException('Cannot open staged file');
    try {
      if (!isPrivateRegularLinuxFile(fd)) {
        throw FileSystemException('Staged input is not a private regular file');
      }
      return File('/proc/self/fd/$fd').openSync(mode: mode);
    } finally {
      _close(fd);
    }
  }

  RandomAccessFile createFileForWrite(String name) {
    _checkComponent(name);
    // openat takes a variadic mode argument when O_CREAT is set.
    final create = _openAtCreate;
    const flags = 0xa00c1; // WRONLY | CREAT | EXCL | NOFOLLOW | CLOEXEC
    final fd = using((arena) => create(
      _descriptor, name.toNativeUtf8(allocator: arena), flags, 0x180, // 0600
    ));
    if (fd < 0) throw FileSystemException('Cannot create staged output file');
    try {
      return File('/proc/self/fd/$fd').openSync(mode: FileMode.write);
    } finally {
      _close(fd);
    }
  }

  /// Removes a recorded child tree through held directory descriptors.
  /// A rejected preflight leaves contents untouched. This is not a sandbox
  /// against another process running with the same effective UID.
  bool removeOwnedChild(String name, String expectedIdentity) {
    _checkComponent(name);
    final uid = _getEffectiveUid();
    final parent = linuxDirectoryOwnership(_descriptor);
    if (parent == null || (parent.uid != uid && parent.uid != 0) ||
        (parent.mode & 0x12 != 0 && parent.mode & 0x200 == 0)) {
      return false;
    }
    try {
      final child = openChild(name);
      try {
        if (child.identity != expectedIdentity ||
            !child._processOwnedTree(uid, parent.mount, remove: false)) {
          return false;
        }
        return child._processOwnedTree(uid, parent.mount, remove: true) &&
            _stillNames(name, expectedIdentity) && _remove(name, directory: true);
      } finally {
        child.close();
      }
    } on FileSystemException {
      return false;
    }
  }

  bool _processOwnedTree(int uid, int mount, {required bool remove, int depth = 0}) {
    final ownership = linuxDirectoryOwnership(_descriptor);
    if (depth > 128 || ownership == null || ownership.uid != uid ||
        ownership.mount != mount || ownership.mode & 0x12 != 0) {
      return false;
    }
    for (final entry in Directory(path).listSync(followLinks: false)) {
      final name = p.basename(entry.path);
      if (entry is Directory) {
        final child = openChild(name);
        try {
          if (!child._processOwnedTree(uid, mount, remove: remove, depth: depth + 1) ||
              (remove && (!_stillNames(name, child.identity) || !_remove(name, directory: true)))) {
            return false;
          }
        } finally {
          child.close();
        }
      } else if (entry is File) {
        openFileForRead(name).closeSync();
        if (remove && !_remove(name, directory: false)) return false;
      } else {
        return false;
      }
    }
    return true;
  }

  bool _stillNames(String name, String identity) =>
      publicationIdentity(p.join(path, name), directory: true) == identity;

  bool _remove(String name, {required bool directory}) => using((arena) => _unlinkAt(
    _descriptor, name.toNativeUtf8(allocator: arena), directory ? 0x200 : 0, // AT_REMOVEDIR
  )) == 0;

  static void _checkComponent(String name) {
    if (name.isEmpty || name == '.' || name == '..' ||
        name.contains('/') || name.contains('\u0000')) {
      throw ArgumentError('Expected one directory name component');
    }
  }

  static AnchoredDirectory _identify(int fd) {
    final identity = publicationIdentity('/proc/self/fd/$fd/.', directory: true);
    if (identity == null) throw FileSystemException('Cannot prove directory identity');
    return AnchoredDirectory._(fd, identity);
  }

  static int _openDirectory(int fd, String name) {
    final next = using((arena) => _openAt(
      fd, name.toNativeUtf8(allocator: arena), _directoryFlags,
    ));
    if (next < 0) throw FileSystemException('Cannot open directory without following links');
    return next;
  }

  void close() {
    final fd = _fd;
    if (fd == null) return;
    _fd = null;
    _close(fd);
  }
}
