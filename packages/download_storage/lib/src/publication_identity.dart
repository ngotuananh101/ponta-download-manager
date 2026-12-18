import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'windows_path.dart';

final _statx = DynamicLibrary.process().lookupFunction<
  Int Function(Int, Pointer<Utf8>, Int, UnsignedInt, Pointer<Uint8>),
  int Function(int, Pointer<Utf8>, int, int, Pointer<Uint8>)
>('statx', isLeaf: true);

final _kernel32 = DynamicLibrary.open('kernel32.dll');
final _open = _kernel32.lookupFunction<
  IntPtr Function(Pointer<Utf16>, Uint32, Uint32, Pointer<Void>, Uint32, Uint32, IntPtr),
  int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)
>('CreateFileW', isLeaf: true);
final _close = _kernel32.lookupFunction<Int32 Function(IntPtr), int Function(int)>(
  'CloseHandle', isLeaf: true,
);
final _info = _kernel32.lookupFunction<
  Int32 Function(IntPtr, Int32, Pointer<Uint8>, Uint32),
  int Function(int, int, Pointer<Uint8>, int)
>('GetFileInformationByHandleEx', isLeaf: true);

/// Returns an identity stable across a same-volume rename, or null when
/// identity cannot be established. Rejects links/reparse points at the leaf.
/// This is a snapshot, not a lock. Callers must anchor ancestor paths and
/// operations independently; never authorize a later path-based write with it.
String? publicationIdentity(String path, {required bool directory}) {
  try {
    return using((arena) {
      if (Platform.isLinux) return _linuxIdentity(path, directory, arena);
      if (Platform.isWindows) return _windowsIdentity(path, directory, arena);
      return null;
    });
  } on ArgumentError {
    // Unsupported native API (e.g. older libc without statx).
    return null;
  }
}

bool isPrivateRegularLinuxFile(int descriptor) => using((arena) {
  final buffer = arena<Uint8>(256);
  const wanted = 0x5; // STATX_TYPE | STATX_NLINK
  // AT_EMPTY_PATH inspects the held object, even when it is a symlink.
  if (_statx(descriptor, ''.toNativeUtf8(allocator: arena), 0x1000, wanted, buffer) != 0) {
    return false;
  }
  final data = ByteData.sublistView(buffer.asTypedList(256));
  return data.getUint32(0, Endian.host) & wanted == wanted &&
      data.getUint16(28, Endian.host) & 0xf000 == 0x8000 &&
      data.getUint32(16, Endian.host) == 1;
});

/// Mount ID and ownership metadata of an already opened Linux directory.
({int mount, int uid, int mode})? linuxDirectoryOwnership(int descriptor) => using((arena) {
  final buffer = arena<Uint8>(256);
  const wanted = 0x1013; // STATX_MNT_ID | STATX_UID | STATX_MODE | STATX_TYPE
  if (_statx(descriptor, ''.toNativeUtf8(allocator: arena), 0x1000, wanted, buffer) != 0) {
    return null;
  }
  final data = ByteData.sublistView(buffer.asTypedList(256));
  if (data.getUint32(0, Endian.host) & wanted != wanted) return null;
  final mode = data.getUint16(28, Endian.host);
  if (mode & 0xf000 != 0x4000) return null;
  return (mount: data.getUint64(144, Endian.host), uid: data.getUint32(20, Endian.host), mode: mode);
});

String? _linuxIdentity(String path, bool directory, Arena arena) {
  // Linux struct statx has a fixed 256-byte ABI. Require birth time as well
  // as device and inode, so a recycled inode does not alone prove ownership.
  final buffer = arena<Uint8>(256);
  const wanted = 0x901; // STATX_TYPE | STATX_INO | STATX_BTIME
  if (_statx(-100, path.toNativeUtf8(allocator: arena), 0x100, wanted, buffer) != 0) {
    return null; // AT_SYMLINK_NOFOLLOW
  }
  final data = ByteData.sublistView(buffer.asTypedList(256));
  if (data.getUint32(0, Endian.host) & wanted != wanted) return null;
  final type = data.getUint16(28, Endian.host) & 0xf000;
  if (type != (directory ? 0x4000 : 0x8000)) return null;
  final inode = data.getUint64(32, Endian.host);
  final seconds = data.getInt64(80, Endian.host);
  final nanos = data.getUint32(88, Endian.host);
  final major = data.getUint32(136, Endian.host);
  final minor = data.getUint32(140, Endian.host);
  if (inode == 0) return null;
  return 'linux:$major:$minor:$inode:$seconds:$nanos';
}

String? _windowsIdentity(String path, bool directory, Arena arena) {
  final close = _close;
  final info = _info;
  final handle = _open(
    windowsExtendedPath(path).toNativeUtf16(allocator: arena),
    0x80, // FILE_READ_ATTRIBUTES
    7, // Share read, write and delete.
    nullptr,
    3, // OPEN_EXISTING
    0x02200000, // BACKUP_SEMANTICS | OPEN_REPARSE_POINT
    0,
  );
  if (handle == -1) return null;
  try {
    final attributes = arena<Uint8>(8);
    if (info(handle, 9, attributes, 8) == 0) return null; // FileAttributeTagInfo
    final flags = attributes.cast<Uint32>().value;
    if (flags & 0x400 != 0 || (flags & 0x10 != 0) != directory) return null;
    final identity = arena<Uint8>(24);
    if (info(handle, 18, identity, 24) == 0) return null; // FileIdInfo
    final bytes = identity.asTypedList(24);
    if (bytes.skip(8).every((byte) => byte == 0)) return null;
    final key = bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
    return 'windows:$key';
  } finally {
    close(handle);
  }
}
