import 'dart:ffi';
import 'dart:io';

import 'package:download_api/download_api.dart';
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

final _libc = DynamicLibrary.process();
final _errno = _libc
    .lookupFunction<Pointer<Int> Function(), Pointer<Int> Function()>(
      '__error',
      isLeaf: true,
    );
final _linuxErrno = _libc
    .lookupFunction<Pointer<Int> Function(), Pointer<Int> Function()>(
      '__errno_location',
      isLeaf: true,
    );
final _renameAt = _libc
    .lookupFunction<
      Int Function(Int, Pointer<Utf8>, Int, Pointer<Utf8>, UnsignedInt),
      int Function(int, Pointer<Utf8>, int, Pointer<Utf8>, int)
    >('renameat2', isLeaf: true);
final _renameExclusive = _libc
    .lookupFunction<
      Int Function(Pointer<Utf8>, Pointer<Utf8>, UnsignedInt),
      int Function(Pointer<Utf8>, Pointer<Utf8>, int)
    >('renamex_np', isLeaf: true);
final _link = _libc
    .lookupFunction<
      Int Function(Pointer<Utf8>, Pointer<Utf8>),
      int Function(Pointer<Utf8>, Pointer<Utf8>)
    >('link', isLeaf: true);
final _kernel32 = DynamicLibrary.open('kernel32.dll');
final _moveFile = _kernel32
    .lookupFunction<
      Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Uint32),
      int Function(Pointer<Utf16>, Pointer<Utf16>, int)
    >('MoveFileExW', isLeaf: true);
final _lastError = _kernel32.lookupFunction<Uint32 Function(), int Function()>(
  'GetLastError',
  isLeaf: true,
);
final _createHardLink = _kernel32
    .lookupFunction<
      Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Pointer<Void>),
      int Function(Pointer<Utf16>, Pointer<Utf16>, Pointer<Void>)
    >('CreateHardLinkW', isLeaf: true);

/// Retains the identity of a prepared file across an atomic rename.
/// Returns false on filesystems without hard-link support.
bool retainPublicationWitness(File source, String witness) => using((arena) {
  if (Platform.isWindows) {
    final original = _windowsPath(source.path).toNativeUtf16(allocator: arena);
    final copy = _windowsPath(witness).toNativeUtf16(allocator: arena);
    return _createHardLink(copy, original, nullptr) != 0;
  }
  if (!Platform.isLinux && !Platform.isMacOS) return false;
  final original = source.path.toNativeUtf8(allocator: arena);
  final copy = witness.toNativeUtf8(allocator: arena);
  return _link(original, copy) == 0;
});

/// Moves a finished partial without ever replacing a destination. An
/// existence check followed by File.rename would leave a race.
void publishWithoutReplacing(File partial, String destination) {
  var linked = false;
  using((arena) {
    if (Platform.isWindows) {
      final source = _windowsPath(partial.path).toNativeUtf16(allocator: arena);
      final target = _windowsPath(destination).toNativeUtf16(allocator: arena);
      // Resolve the lazy binding before MoveFileExW sets the error.
      final getLastError = _lastError;
      if (_moveFile(source, target, 0) != 0) return;
      final error = getLastError();
      if (error == 80 || error == 183 || _exists(destination)) {
        throw _destinationExists(destination);
      }
      throw FileSystemException(
        'Could not publish download',
        destination,
        OSError('MoveFileExW failed', error),
      );
    }
    if (!(Platform.isLinux || Platform.isMacOS)) {
      throw const DownloadError(
        'finish-failed',
        'No safe file publication on this platform',
      );
    }
    final source = partial.path.toNativeUtf8(allocator: arena);
    final target = destination.toNativeUtf8(allocator: arena);
    final errno = Platform.isLinux ? _linuxErrno() : _errno();
    if (Platform.isLinux) {
      try {
        // AT_FDCWD, RENAME_NOREPLACE. Both paths are on the same
        // filesystem, so there is no copy or visible incomplete file.
        if (_renameAt(-100, source, -100, target, 1) == 0) return;
        final error = errno.value;
        if (error == 17) throw _destinationExists(destination);
        // Older kernels / filesystems can lack rename-no-replace.
        if (error != 22 && error != 38 && error != 95) {
          throw FileSystemException(
            'Could not publish download',
            destination,
            OSError('renameat2 failed', error),
          );
        }
      } on ArgumentError {
        // A C library without renameat2 can still support hard links.
      }
    } else {
      try {
        // RENAME_EXCL also works on volumes without hard links.
        if (_renameExclusive(source, target, 0x00000004) == 0) return;
        final error = errno.value;
        if (error == 17) throw _destinationExists(destination);
        if (error != 22 && error != 45 && error != 78 && error != 102) {
          throw FileSystemException(
            'Could not publish download',
            destination,
            OSError('renamex_np failed', error),
          );
        }
      } on ArgumentError {
        // An older C library can still support hard links.
      }
    }
    if (_link(source, target) != 0) {
      final error = errno.value;
      if (error == 17) throw _destinationExists(destination);
      throw FileSystemException(
        'Could not publish download',
        destination,
        OSError('link failed', error),
      );
    }
    linked = true;
  });
  if (linked) {
    // The destination already contains all bytes. Failure to unlink
    // the work name cannot undo successful publication.
    try {
      partial.deleteSync();
    } on FileSystemException {
      // Startup recovery can recognize the remaining hard link.
    }
  }
}

bool _exists(String path) =>
    FileSystemEntity.typeSync(path, followLinks: false) !=
    FileSystemEntityType.notFound;

DownloadError _destinationExists(String path) =>
    DownloadError('file-exists', 'Destination already exists: $path');

String _windowsPath(String path) {
  // Extended-length paths are passed to Windows without normalizing dot
  // segments or converting forward slashes.
  final absolute = p.windows.normalize(File(path).absolute.path);
  if (absolute.startsWith(r'\\?\') || absolute.startsWith(r'\\.\')) {
    return absolute;
  }
  return absolute.startsWith(r'\\')
      ? r'\\?\UNC\' + absolute.substring(2)
      : r'\\?\' + absolute;
}
