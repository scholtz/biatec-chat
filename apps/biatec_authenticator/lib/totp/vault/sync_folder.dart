import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

/// Makes the names in [folder] last: a file renamed there a moment ago is still the new one after the phone lost its power. `dart:io` flushes a file, not the folder that names it.
///
/// Android, iOS, macOS and Linux: `fsync` of the folder. Throws when it does not succeed, so that nothing goes on as if the file were safe. Windows has no such call for a folder, and needs it less: no key is deleted there right after the vault was written.
void syncFolder(Directory folder) {
  if (Platform.isWindows) return;
  final libc = DynamicLibrary.process();
  final malloc = libc.lookupFunction<Pointer<Uint8> Function(Size),
      Pointer<Uint8> Function(int)>('malloc');
  final free = libc.lookupFunction<Void Function(Pointer<Uint8>),
      void Function(Pointer<Uint8>)>('free');
  final open = libc.lookupFunction<Int Function(Pointer<Uint8>, Int),
      int Function(Pointer<Uint8>, int)>('open');
  final fsync = libc.lookupFunction<Int Function(Int), int Function(int)>('fsync');
  final close = libc.lookupFunction<Int Function(Int), int Function(int)>('close');

  final path = utf8.encode(folder.path);
  final name = malloc(path.length + 1);
  if (name == nullptr) throw FileSystemException('Not synced');
  final int handle;
  try {
    name.asTypedList(path.length + 1)
      ..setAll(0, path)
      ..[path.length] = 0;
    handle = open(name, 0); // O_RDONLY
  } finally {
    free(name);
  }
  if (handle < 0) throw FileSystemException('Not synced');
  try {
    if (fsync(handle) != 0) throw FileSystemException('Not synced');
  } finally {
    close(handle);
  }
}
