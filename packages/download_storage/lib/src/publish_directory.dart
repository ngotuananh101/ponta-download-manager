import 'dart:ffi';
import 'dart:io';

import 'package:download_api/download_api.dart';
import 'package:ffi/ffi.dart';

import 'publication_identity.dart';
import 'windows_path.dart';

final _renameAt = DynamicLibrary.process().lookupFunction<
  Int Function(Int, Pointer<Utf8>, Int, Pointer<Utf8>, UnsignedInt),
  int Function(int, Pointer<Utf8>, int, Pointer<Utf8>, int)
>('renameat2', isLeaf: true);
final _linuxErrno = DynamicLibrary.process().lookupFunction<
  Pointer<Int> Function(), Pointer<Int> Function()
>('__errno_location', isLeaf: true);

final _kernel32 = DynamicLibrary.open('kernel32.dll');
final _moveFile = _kernel32.lookupFunction<
  Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Uint32),
  int Function(Pointer<Utf16>, Pointer<Utf16>, int)
>('MoveFileExW', isLeaf: true);
final _lastError = _kernel32.lookupFunction<Uint32 Function(), int Function()>(
  'GetLastError',
  isLeaf: true,
);

/// Publishes a prepared directory with a single same-volume rename.
/// No copy, replacement, or fallback to a check-then-rename on failure.
/// The caller must keep the source and its parent under exclusive control
/// until the move. The identity check alone cannot prevent source races.
void publishDirectoryWithoutReplacing(Directory prepared, String destination) {
  if (!Platform.isLinux && !Platform.isWindows) throw _unsupported();
  if (publicationIdentity(prepared.path, directory: true) == null) {
    throw const DownloadError('finish-failed', 'Cannot prove prepared directory identity');
  }
  using((arena) {
    if (Platform.isLinux) {
      final source = prepared.path.toNativeUtf8(allocator: arena);
      final target = destination.toNativeUtf8(allocator: arena);
      final errno = _linuxErrno();
      try {
        // AT_FDCWD, RENAME_NOREPLACE.
        if (_renameAt(-100, source, -100, target, 1) == 0) return;
      } on ArgumentError {
        throw _unsupported();
      }
      final error = errno.value;
      if (error == 17) throw _destinationExists();
      if (error == 22 || error == 38 || error == 95) throw _unsupported();
      throw FileSystemException(
        'Could not publish directory', destination, OSError('renameat2 failed', error),
      );
    }
    if (Platform.isWindows) {
      final source = windowsExtendedPath(prepared.path).toNativeUtf16(allocator: arena);
      final target = windowsExtendedPath(destination).toNativeUtf16(allocator: arena);
      final getError = _lastError;
      if (_moveFile(source, target, 0) != 0) return;
      final error = getError();
      if (error == 80 || error == 183 ||
          FileSystemEntity.typeSync(destination, followLinks: false) !=
              FileSystemEntityType.notFound) {
        throw _destinationExists();
      }
      throw FileSystemException(
        'Could not publish directory', destination, OSError('MoveFileExW failed', error),
      );
    }
    throw _unsupported();
  });
}

DownloadError _destinationExists() =>
    const DownloadError('file-exists', 'Destination already exists');

DownloadError _unsupported() =>
    const DownloadError('finish-failed', 'No safe directory publication on this filesystem');
