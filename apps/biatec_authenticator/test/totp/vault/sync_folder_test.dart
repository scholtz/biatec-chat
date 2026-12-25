import 'dart:io';

import 'package:biatec_authenticator/totp/vault/sync_folder.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a folder is synced, also with a name outside ASCII; one that is not there is an error', () {
    final folder = Directory.systemTemp.createTempSync('žltý');
    addTearDown(() => folder.deleteSync(recursive: true));
    syncFolder(folder);
    final missing = Directory('${folder.path}/missing');
    expect(() => syncFolder(missing),
        Platform.isWindows ? returnsNormally : throwsA(isA<FileSystemException>()));
  });
}
