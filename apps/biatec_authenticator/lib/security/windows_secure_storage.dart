import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:path_provider/path_provider.dart';
import 'package:win32/win32.dart'
    show
        CRYPT_INTEGER_BLOB,
        CryptProtectData,
        CryptUnprotectData,
        ERROR_INVALID_DATA,
        ERROR_INVALID_PARAMETER,
        GetLastError,
        LocalFree;

/// The file with the stored values is there and was read, but what is in it is not known. It is left as it is: only the user gives it up
/// ([WindowsSecureStorage.discard], "Erase everything").
sealed class UnreadableStorage implements Exception {
  const UnreadableStorage();
}

/// The content is not whole, or not what the app writes.
final class DamagedStorage extends UnreadableStorage {
  const DamagedStorage();
}

/// Windows does not decrypt it now. The content may be good: after an administrator reset the password, or a password change without the company network, Windows
/// has no access to its key, and can have it again later.
final class ClosedStorage extends UnreadableStorage {
  const ClosedStorage();
}

/// Turns the stored text into what lies on the disk and back. [open] throws [DamagedStorage] when the bytes are not whole, and [ClosedStorage] when they are not
/// known to be damaged.
abstract class StorageCipher {
  Uint8List seal(Uint8List plain);
  Uint8List open(Uint8List sealed);
}

/// The data protection of Windows for the signed-in account (DPAPI), called as the plugin does, so that each reads what the other wrote.
class DpapiCipher implements StorageCipher {
  const DpapiCipher();

  /// No dialog: a damaged file can ask for one, and the call would wait for it.
  static const _noDialog = 1; // CRYPTPROTECT_UI_FORBIDDEN

  @override
  Uint8List seal(Uint8List plain) =>
      _call(
          plain,
          (from, to) => CryptProtectData(
              from, nullptr, nullptr, nullptr, nullptr, 0, to)).$1 ??
      (throw const FileSystemException('The data could not be encrypted'));

  @override
  Uint8List open(Uint8List sealed) => settle(() => _call(
      sealed,
      (from, to) => CryptUnprotectData(
          from, nullptr, nullptr, nullptr, nullptr, _noDialog, to)));

  /// Calls [attempt] until its answer is certain: the content, or the error of Windows. The Dart runtime can change the error between the call and the question for
  /// it; it is then mostly 0. So 0 is asked again, and only an error seen twice means damage. Anything else, or no certain answer after a few quick calls, does not.
  @visibleForTesting
  static Uint8List settle((Uint8List?, int) Function() attempt) {
    final time = Stopwatch()..start();
    var damaged = 0;
    for (var n = 0; n < 6 && time.elapsed < _patience; n++) {
      final (plain, error) = attempt();
      if (plain != null) return plain;
      switch (error) {
        case 0:
          break;
        // The second one for a file cut off in its first bytes: of what the app gives the call, only the bytes can be wrong.
        case ERROR_INVALID_DATA || ERROR_INVALID_PARAMETER:
          if (++damaged == 2) throw const DamagedStorage();
        default:
          throw const ClosedStorage();
      }
    }
    throw const ClosedStorage();
  }

  /// No further call is made after this, far within [WindowsSecureStorage.limit]: the app stands still during a call.
  static const _patience = Duration(seconds: 1);

  /// One call, with memory of its own: the result, or null and the error.
  static (Uint8List?, int) _call(
          Uint8List bytes,
          int Function(Pointer<CRYPT_INTEGER_BLOB>, Pointer<CRYPT_INTEGER_BLOB>)
              call) =>
      using((alloc) {
        final data = alloc<Uint8>(bytes.length + 1);
        data.asTypedList(bytes.length).setAll(0, bytes);
        final from = alloc<CRYPT_INTEGER_BLOB>();
        from.ref.cbData = bytes.length;
        from.ref.pbData = data;
        final to = alloc<CRYPT_INTEGER_BLOB>();
        // Finds the function: the first use would otherwise change the error that the second one reads.
        GetLastError();
        if (call(from, to) == 0) return (null, GetLastError());
        try {
          return (
            Uint8List.fromList(to.ref.pbData.asTypedList(to.ref.cbData)),
            0
          );
        } finally {
          LocalFree(to.ref.pbData);
        }
      });
}

/// The secure storage of a Windows build, in place of the one of `flutter_secure_storage_windows`: the same file with the same content, so what an earlier
/// version of the app stored is still there. All values are in that one file, and the plugin (3.1.2, and in 4.2.2 all but the first point still) loses them:
/// two changes at the same time each write the file they read; it is written over the old one, so a computer that stops in between leaves a damaged file; a
/// damaged file is deleted, and the next read finds "nothing stored"; and a file that could not be deleted counts as deleted.
///
/// Here every call of every `FlutterSecureStorage` goes one after another, and a change is written to a file of its own that then takes the place of the old
/// one in one step. There is never a second copy to read from: one could bring back a value that was deleted, or an older "lowest build". What a stopped
/// computer leaves of an unfinished change is only ever deleted.
///
/// One process at a time: the app has a single instance (`windows/runner/main.cpp`).
class WindowsSecureStorage extends FlutterSecureStoragePlatform {
  WindowsSecureStorage({
    Future<Directory> Function() folder = getApplicationSupportDirectory,
    StorageCipher cipher = const DpapiCipher(),
    this.limit = const Duration(seconds: 10),
  })  : _folder = folder,
        _cipher = cipher;

  /// Makes this the storage of the app. Before the first use of the storage.
  static void register() =>
      FlutterSecureStoragePlatform.instance = WindowsSecureStorage();

  /// The name the plugin gave the file.
  static const fileName = 'flutter_secure_storage.dat';

  final Future<Directory> Function() _folder;
  final StorageCipher _cipher;

  /// How long a call may take, with its wait for the ones before it. It then ends with an error, the next one goes on, and it changes nothing any more, whenever
  /// the disk answers. Shorter than what the callers wait (`PhoneEraser.stepTimeout`, `ObservableEnrollmentStore.persistTimeout`).
  final Duration limit;

  /// How often, and how far apart, a file that another program holds open (a virus scanner) is tried again.
  static const _tries = 20;
  static const _pause = Duration(milliseconds: 100);

  Future<void> _last = Future.value();
  int _writes = 0;
  bool _swept = false;

  Future<T> _run<T>(Future<T> Function(_Turn turn) step) {
    final turn = _Turn();
    final done = Completer<T>();
    final timer = Timer(limit, () {
      turn.over = true;
      if (!done.isCompleted) done.completeError(TimeoutException(null, limit));
    });
    final before = _last;
    _last = before
        .then((_) => done.future)
        .then<void>((_) {}, onError: (Object _) {});
    before.then((_) async {
      if (turn.over) return;
      try {
        final result = await step(turn);
        if (!done.isCompleted) done.complete(result);
      } on Object catch (e, s) {
        if (!done.isCompleted) done.completeError(e, s);
      } finally {
        timer.cancel();
      }
    });
    return done.future;
  }

  /// Runs [step], again when another program holds the file. What changes a file does so without waiting, right after [turn] was asked: a call that was given up
  /// can then never change anything late.
  Future<T> _patiently<T>(_Turn turn, FutureOr<T> Function() step) async {
    for (var n = 1;; n++) {
      if (turn.over) throw TimeoutException(null, limit);
      try {
        return await step();
      } on PathNotFoundException {
        rethrow;
      } on FileSystemException {
        if (n == _tries) rethrow;
      }
      await Future<void>.delayed(_pause);
    }
  }

  Future<File> _file() async =>
      File('${(await _folder()).path}${Platform.pathSeparator}$fileName');

  /// Only a file that is not there is "nothing stored". One that cannot be read throws, so nothing is written over it.
  Future<Map<String, String>> _load(_Turn turn) async {
    final file = await _file();
    if (!_swept) {
      _swept = true;
      await _sweep(turn, file);
    }
    final Uint8List sealed;
    try {
      sealed = await _patiently(turn, file.readAsBytes);
    } on PathNotFoundException {
      return {};
    }
    final plain = _cipher.open(sealed);
    try {
      return Map<String, String>.from(jsonDecode(utf8.decode(plain)) as Map);
    } on Object {
      throw const DamagedStorage();
    }
  }

  Future<void> _save(_Turn turn, Map<String, String> values) async {
    final file = await _file();
    // A name of its own: a write that was given up may still be busy with its file.
    final next = File('${file.path}.${_writes++}.tmp');
    try {
      await file.parent.create(recursive: true);
      await next.writeAsBytes(_cipher.seal(utf8.encode(jsonEncode(values))),
          flush: true);
      // On Windows: MoveFileEx with "replace existing" and "write through". The old file or the new one, also after a power cut.
      await _patiently(turn, () {
        next.renameSync(file.path);
      });
    } on Object {
      try {
        next.deleteSync();
      } on Object {
        // Swept later.
      }
      rethrow;
    }
  }

  /// Deletes what unfinished changes left, but not the file of a later call. False when something stayed.
  Future<bool> _sweep(_Turn turn, File file) async {
    var clean = true;
    try {
      await for (final entry in file.parent.list()) {
        final name = entry.uri.pathSegments.last;
        if (entry is! File ||
            !name.startsWith('$fileName.') ||
            !name.endsWith('.tmp')) {
          continue;
        }
        if (turn.over) return false;
        try {
          entry.deleteSync();
        } on PathNotFoundException {
          // Gone already.
        } on FileSystemException {
          clean = false;
        }
      }
    } on PathNotFoundException {
      // No folder, nothing in it.
    } on FileSystemException {
      clean = false;
    }
    return clean;
  }

  static Never _left() =>
      throw const FileSystemException('Stored data could not be deleted');

  Future<void> _clear(_Turn turn) async {
    final file = await _file();
    final clean = await _sweep(turn, file);
    try {
      await _patiently(turn, () {
        file.deleteSync();
      });
    } on PathNotFoundException {
      // Nothing was stored.
    }
    if (!clean || file.existsSync()) _left();
  }

  @override
  Future<String?> read(
          {required String key, required Map<String, String> options}) =>
      _run((turn) async => (await _load(turn))[key]);

  @override
  Future<bool> containsKey(
          {required String key, required Map<String, String> options}) =>
      _run((turn) async => (await _load(turn)).containsKey(key));

  @override
  Future<Map<String, String>> readAll({required Map<String, String> options}) =>
      _run(_load);

  @override
  Future<void> write(
          {required String key,
          required String value,
          required Map<String, String> options}) =>
      _run((turn) async => _save(turn, (await _load(turn))..[key] = value));

  /// Throws also when an unfinished change is left that could still hold the value.
  @override
  Future<void> delete(
          {required String key, required Map<String, String> options}) =>
      _run((turn) async {
        final values = await _load(turn);
        if (values.remove(key) != null) await _save(turn, values);
        if (!await _sweep(turn, await _file())) _left();
      });

  /// Throws when anything stayed. A file that cannot be decrypted goes too.
  @override
  Future<void> deleteAll({required Map<String, String> options}) =>
      _run(_clear);

  /// Why the stored values cannot be known, or null when they are. Any other error (a file held open) is thrown: it says nothing about them.
  Future<UnreadableStorage?> problem() => _run((turn) async {
        try {
          await _load(turn);
          return null;
        } on UnreadableStorage catch (e) {
          return e;
        }
      });

  /// Deletes the file, when the user gave it up because of [confirmed]. One that can be read (again), or not for another reason than the user was told, stays.
  Future<void> discard(UnreadableStorage confirmed) => _run((turn) async {
        try {
          await _load(turn);
        } on UnreadableStorage catch (e) {
          if (e.runtimeType == confirmed.runtimeType) await _clear(turn);
        }
      });
}

/// One call: whether it was given up.
class _Turn {
  bool over = false;
}

/// What the start of the app asks about the stored data when it cannot be read. Only a Windows build has an answer.
class SavedData {
  const SavedData();

  WindowsSecureStorage? get _windows =>
      switch (FlutterSecureStoragePlatform.instance) {
        final WindowsSecureStorage storage => storage,
        _ => null,
      };

  /// See [WindowsSecureStorage.problem].
  Future<UnreadableStorage?> problem() async => _windows?.problem();

  /// See [WindowsSecureStorage.discard].
  Future<void> discard(UnreadableStorage confirmed) async =>
      _windows?.discard(confirmed);
}
