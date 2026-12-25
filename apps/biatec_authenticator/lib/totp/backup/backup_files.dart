import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:file_selector/file_selector.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../totp_texts.dart';

import 'backup_format.dart';

/// Where a backup file goes to and comes from. The real one is the system share sheet and the system file picker; tests use a fake.
abstract class BackupFiles {
  /// Offers [bytes] to the user as a file called [fileName] through the system share sheet. True when the sheet was shown.
  Future<bool> share(Uint8List bytes, String fileName);

  /// Lets the user pick a backup file. Null when they closed the picker.
  Future<Uint8List?> pick();

  /// Deletes the copies of backup files that [share] and [pick] leave in the app's own temporary folders, or only those [olderThan] some time (another app may still be reading a fresh one). Not what the user saved or sent somewhere. Throws when something stayed.
  Future<void> deleteCopies({Duration? olderThan});
}

/// The temporary folders the app leaves copies of backup files in.
///
/// On a phone these folders are the app's alone ([private]), and the share sheet and the file picker put copies of their own there: `share_plus` one in `share_plus/`, `file_selector` one in a folder named by a UUID (Android), the system's picker one in a folder that ends with `-Inbox` (iOS). On a computer the folder is shared with every other program, and the picker opens the user's own file: there only a file with the name this app gives is touched.
class BackupCopies {
  const BackupCopies(this.folders, {required this.private});

  final List<Directory> folders;
  final bool private;

  static final _ownName =
      RegExp(r'^biatec-authenticator-backup-\d{8}\.biatecbackup$');
  static final _pluginFolder = RegExp(
      r'^(share_plus|[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}|.*-Inbox)$');

  static String _name(FileSystemEntity e) =>
      e.path.split(Platform.pathSeparator).last.split('/').last;

  Future<void> delete({Duration? olderThan}) async {
    Object? failure;
    for (final folder in folders) {
      try {
        if (!await folder.exists()) continue;
        await for (final entry in folder.list(followLinks: false)) {
          final name = _name(entry);
          final Iterable<File> copies;
          if (entry is File) {
            copies = [
              if (private
                  ? name.endsWith('.biatecbackup')
                  : _ownName.hasMatch(name))
                entry
            ];
          } else if (entry is Directory &&
              private &&
              _pluginFolder.hasMatch(name)) {
            copies = [
              await for (final e
                  in entry.list(recursive: true, followLinks: false))
                if (e is File) e
            ];
          } else {
            continue;
          }
          for (final copy in copies) {
            try {
              if (olderThan != null) {
                // Either way: a clock that was set back since makes a file look new for as long.
                final age =
                    DateTime.now().difference((await copy.stat()).modified);
                if (age.abs() <= olderThan) continue;
              }
              await copy.delete();
            } on Object catch (e) {
              failure = e;
            }
          }
        }
      } on Object catch (e) {
        failure = e;
      }
    }
    if (failure != null) throw const BackupCopyLeft();
  }

  /// Deletes the copy at [path] that the file picker made, once it was read. The user's own file, which a computer's picker opens, is not one.
  Future<void> forgetPicked(String path) async {
    if (!private) return;
    try {
      final file = File(await File(path).resolveSymbolicLinks());
      for (final folder in folders) {
        if (!await folder.exists()) continue;
        final root = await folder.resolveSymbolicLinks();
        if (!file.path.startsWith('$root${Platform.pathSeparator}')) continue;
        await file.delete();
        return;
      }
    } on Object {
      // The next unlock, an export or an erase deletes it.
    }
  }
}

/// A copy of a backup file could not be deleted. Names no file.
class BackupCopyLeft implements Exception {
  const BackupCopyLeft();
}

/// The bytes of [chosen], or none when it is larger than any backup: the codec refuses those like any other bad file.
///
/// Read from the copy the picker made, not from what it holds in memory: on Android that is cut off at the size the other app reported, and a backup that was cut off looks like a wrong passphrase.
Future<Uint8List> readPicked(XFile chosen) async {
  final max = const BackupPolicy().maxFileBytes;
  final copy = File(chosen.path);
  if (chosen.path.isNotEmpty && await copy.exists()) {
    return await copy.length() > max ? Uint8List(0) : await copy.readAsBytes();
  }
  if (await chosen.length() > max) return Uint8List(0);
  return Uint8List.fromList(await chosen.readAsBytes());
}

class SystemBackupFiles implements BackupFiles {
  const SystemBackupFiles();

  Future<BackupCopies> _copies() async {
    final phone = Platform.isAndroid || Platform.isIOS;
    return BackupCopies([
      await getTemporaryDirectory(),
      // Not the same folder on iOS: the picker's copies are in `tmp`, not in `Library/Caches`.
      if (Platform.isIOS) Directory.systemTemp,
    ], private: phone);
  }

  @override
  Future<void> deleteCopies({Duration? olderThan}) async =>
      (await _copies()).delete(olderThan: olderThan);

  Future<void> _tidy() async {
    try {
      await deleteCopies();
    } on Object {
      // Tried again at the next unlock, export or erase.
    }
  }

  @override
  Future<bool> share(Uint8List bytes, String fileName) async {
    // The file lives in the app's temporary folder. It is not deleted when the sheet returns, because the receiving app may still be reading it (Android reports the sheet as done as soon as a target is chosen); it goes at the first unlock an hour later, before a new one is written, or with "Erase everything".
    await _tidy();
    final file = File('${(await getTemporaryDirectory()).path}/$fileName');
    var offered = false;
    try {
      offered = await _offer(file, bytes, fileName);
      return offered;
    } finally {
      // Nobody has it: no reason to keep it.
      if (!offered) await _tidy();
    }
  }

  Future<bool> _offer(File file, Uint8List bytes, String fileName) async {
    await file.writeAsBytes(bytes, flush: true);
    final result = await SharePlus.instance.share(ShareParams(
      // iPad needs somewhere to anchor the share popover.
      sharePositionOrigin: const Rect.fromLTWH(0, 0, 1, 1),
      files: [
        XFile(file.path, mimeType: 'application/octet-stream', name: fileName)
      ],
    ));
    // Some platforms cannot say what the user chose (unavailable); only a closed sheet is a refusal.
    return result.status != ShareResultStatus.dismissed;
  }

  @override
  Future<Uint8List?> pick() async {
    final chosen = await openFile(acceptedTypeGroups: [
      XTypeGroup(
        label: TotpTexts.of().text('fileType'),
        extensions: ['biatecbackup'],
        mimeTypes: ['application/octet-stream'],
        uniformTypeIdentifiers: ['public.data'],
      ),
    ]);
    if (chosen == null) return null;
    try {
      return await readPicked(chosen);
    } finally {
      await (await _copies()).forgetPicked(chosen.path);
    }
  }
}
