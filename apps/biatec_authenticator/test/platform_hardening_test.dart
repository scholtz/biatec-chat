// BCHAT-008: the native posture of the committed android/ and ios/ folders is a reviewed property, so it is a test. These read the project
// files (flutter test runs from the package root); the merged release manifest, which also holds what libraries add, is checked in CI after the release build.
import 'dart:io';

import 'package:biatec_authenticator/config.dart';
import 'package:flutter_test/flutter_test.dart';

/// Every data domain Android can back up or transfer; the extraction rules must exclude each one.
const excludedDomains = [
  'root',
  'file',
  'database',
  'sharedpref',
  'external',
  'device_root',
  'device_file',
  'device_database',
  'device_sharedpref',
];

String read(String path) {
  final f = File(path);
  if (!f.existsSync()) throw StateError('$path is missing');
  return f.readAsStringSync();
}

/// Whether a `#if`/`#elseif` condition holds only in a debug build (`DEBUG`, `DEBUG && X`), only in a release build (`!DEBUG`), or neither.
enum _Build { debug, release, either }

_Build _branchOf(String condition) {
  // A trailing // comment is not part of the condition.
  final c = condition.split('//').first.replaceAll(RegExp(r'\s+'), '');
  // With an "||" the branch can also hold in a release build.
  if (c.contains('||')) return _Build.either;
  if (c == 'DEBUG' || c.startsWith('DEBUG&&') || c.endsWith('&&DEBUG')) {
    return _Build.debug;
  }
  if (c == '!DEBUG') return _Build.release;
  return _Build.either;
}

/// C++ without its `//` comments.
String cpp(String path) =>
    read(path).replaceAll('\r', '').replaceAll(RegExp(r'//[^\n]*'), '');

/// The Swift lines a release build compiles. A branch that holds only in a debug build is dropped: `#if DEBUG`, `#elseif DEBUG`, and the
/// `#else` of `#if !DEBUG`. Everything else is kept (the `#else` of `#if DEBUG`, any other condition), and nested blocks are followed.
String releaseOnly(String swift) {
  // Per open #if: what its first condition was, and what the branch now being read is.
  final open = <({_Build first, _Build now})>[];
  final kept = <String>[];
  for (final line in swift.split('\n')) {
    final t = line.trim();
    if (t.startsWith('#if')) {
      final b = _branchOf(t.substring(3));
      open.add((first: b, now: b));
    } else if (t.startsWith('#elseif')) {
      if (open.isNotEmpty) {
        open.last = (first: open.last.first, now: _branchOf(t.substring(7)));
      }
    } else if (t.startsWith('#else')) {
      if (open.isNotEmpty) {
        final first = open.last.first;
        open.last = (
          first: first,
          now: switch (first) {
            _Build.debug => _Build.release,
            _Build.release => _Build.debug,
            _Build.either => _Build.either,
          }
        );
      }
    } else if (t.startsWith('#endif')) {
      if (open.isNotEmpty) open.removeLast();
    } else if (!open.any((o) => o.now == _Build.debug)) {
      kept.add(line);
    }
  }
  return kept.join('\n');
}

/// The opening tag of the activity whose class name ends in [name].
String activityTag(String manifest, String name) =>
    RegExp('<activity\\s[^>]*$name"[^>]*>').firstMatch(manifest)!.group(0)!;

/// The value of every task affinity in [manifest].
Iterable<String> affinities(String manifest) =>
    RegExp(r'android:taskAffinity="([^"]*)"')
        .allMatches(manifest)
        .map((m) => m.group(1)!);

void main() {
  test('releaseOnly keeps #else branches and follows nested blocks', () {
    const swift = '#if DEBUG\nNSLog(a)\n#if os(iOS)\nx\n#endif\nNSLog(b)\n'
        '#else\nNSLog(c)\n#endif\nrelease()';
    final kept = releaseOnly(swift);
    expect(kept, isNot(contains('NSLog(a)')));
    expect(kept, isNot(contains('NSLog(b)')));
    expect(kept, contains('NSLog(c)'));
    expect(kept, contains('release()'));
    // The #else of !DEBUG and an #elseif DEBUG are debug-only; a compound DEBUG condition is too.
    final other = releaseOnly('#if !DEBUG\nrel()\n#else\nNSLog(d)\n#endif\n'
        '#if os(iOS)\nios()\n#elseif DEBUG\nNSLog(e)\n#endif\n'
        '#if DEBUG && targetEnvironment(simulator)\nNSLog(f)\n#endif');
    expect(other, contains('rel()'));
    expect(other, contains('ios()'));
    expect(other, isNot(contains('NSLog(d)')));
    expect(other, isNot(contains('NSLog(e)')));
    expect(other, isNot(contains('NSLog(f)')));
    // An "||" can hold in release, so that branch is kept.
    expect(releaseOnly('#if DEBUG && X || os(macOS)\nNSLog(g)\n#endif'),
        contains('NSLog(g)'));
    // A trailing comment does not change the condition.
    expect(releaseOnly('#if DEBUG // diagnostics\nNSLog(h)\n#endif'),
        isNot(contains('NSLog(h)')));
  });

  group('Android', () {
    final manifest = read('android/app/src/main/AndroidManifest.xml');
    final debugManifest = read('android/app/src/debug/AndroidManifest.xml');
    final profileManifest = read('android/app/src/profile/AndroidManifest.xml');
    final gradle = read('android/app/build.gradle.kts');
    final activity = read(
        'android/app/src/main/kotlin/io/biatec/authenticator/MainActivity.kt');

    test('nothing is backed up or transferred', () {
      expect(manifest, contains('android:allowBackup="false"'));
      expect(manifest, contains('android:fullBackupContent="false"'));
      expect(manifest, contains('android:dataExtractionRules='));
      final rules =
          read('android/app/src/main/res/xml/data_extraction_rules.xml');
      expect(rules, contains('<cloud-backup>'));
      expect(rules, contains('<device-transfer>'));
      expect(RegExp('<include').hasMatch(rules), isFalse);
      for (final domain in excludedDomains) {
        expect('<exclude domain="$domain" />'.allMatches(rules).length, 2,
            reason: '$domain in cloud-backup and device-transfer');
      }
    });

    test('cleartext is forbidden except in the debug manifest', () {
      expect(manifest, contains('android:usesCleartextTraffic="false"'));
      expect(manifest, isNot(contains('usesCleartextTraffic="true"')));
      // No attribute switches cleartext on for every host: the debug build's own network config allows the developer's machine only.
      expect(debugManifest, isNot(contains('usesCleartextTraffic="true"')));
      expect(profileManifest, isNot(contains('usesCleartextTraffic="true"')));
    });

    test(
        'the launcher activity and the login redirect are the only exported components; the one service and the boot receiver are not exported',
        () {
      // T-242: the browser returns to LoginRedirectActivity, which therefore must be exported. Its filters are verified https app links only.
      expect('android:exported="true"'.allMatches(manifest).length, 2);
      expect(manifest, isNot(contains('<provider')),
          reason: 'a provider in the manifest');
      // T-244: the "Stay connected for approvals" service and its boot receiver, nothing else.
      expect('<service'.allMatches(manifest).length, 1);
      expect('<receiver'.allMatches(manifest).length, 1);
      final service = RegExp(r'<service[^>]*>').firstMatch(manifest)!.group(0)!;
      expect(service, contains('android:name=".StayConnectedService"'));
      expect(service, contains('android:exported="false"'));
      expect(service, contains('android:foregroundServiceType="specialUse"'));
      final receiver =
          RegExp(r'<receiver[^>]*>').firstMatch(manifest)!.group(0)!;
      expect(receiver, contains('android:name=".BootReceiver"'));
      expect(receiver, contains('android:exported="false"'));
      // MainActivity, LoginRedirectActivity and AppAuth's own two (not exported, see the task tests below).
      expect('<activity'.allMatches(manifest).length, 4);
      expect(manifest, contains('android:name=".MainActivity"'));
      expect(manifest, isNot(contains('android:debuggable')));
    });

    test(
        'the login redirect is a verified https app link in the main manifest, and the custom scheme is in the debug manifest only',
        () {
      final redirect = RegExp(
              r'<activity\s[^>]*"\.LoginRedirectActivity"[^>]*>.*?</activity>',
              dotAll: true)
          .firstMatch(manifest)!
          .group(0)!;
      final receiver = activityTag(manifest, 'RedirectUriReceiverActivity');
      expect(receiver, contains('tools:node="replace"'),
          reason: 'AppAuth\'s own custom scheme filter is dropped');
      expect(receiver, endsWith('/>'), reason: 'and no filter is added');
      expect(receiver, contains('android:exported="false"'));
      final schemes = RegExp(r'android:scheme="([^"]*)"')
          .allMatches(redirect)
          .map((m) => m.group(1))
          .toSet();
      expect(schemes, {'https'});
      expect('android:autoVerify="true"'.allMatches(redirect).length,
          '<intent-filter'.allMatches(redirect).length);
      expect(redirect, isNot(contains('android:scheme="io.biatec')));
      // The custom scheme fallback of a debug build.
      expect(debugManifest, contains('".LoginRedirectActivity"'));
      expect(debugManifest, contains('android:scheme="\${loginDebugScheme}"'));
      expect(profileManifest, isNot(contains('RedirectActivity')));
      expect(profileManifest, isNot(contains('RedirectUriReceiverActivity')));
    });

    test('#510: no other app can join the app\'s task: every activity has an empty affinity',
        () {
      // Android up to version 10 puts another app's activity with the same affinity into the task (StrandHogg), and any name can be read from the APK.
      final application =
          RegExp(r'<application[^>]*>').firstMatch(manifest)!.group(0)!;
      expect(application, contains('android:taskAffinity=""'));
      for (final m in [manifest, debugManifest, profileManifest]) {
        expect(affinities(m), everyElement(isEmpty));
      }
    });

    test('#510: the filters and the check of the return address have one source, which agrees with the Dart side',
        () {
      for (final host in ['loginHost', 'loginStageHost']) {
        expect(manifest,
            contains('android:host="\${$host}" android:pathPrefix="\${loginPath}"'));
      }
      String value(String name) =>
          RegExp('val $name = "([^"]*)"').firstMatch(gradle)!.group(1)!;
      expect({value('loginHost'), value('loginStageHost')}, AppConfig.appLinkHosts);
      expect(value('loginPath'), AppConfig.appLinkPath);
      expect(
          value('loginDebugLink')
              .replaceFirst(r'$loginDebugScheme', value('loginDebugScheme')),
          AppConfig.debugRedirectUri);
      // The activity checks with the values the build puts there, not with its own.
      final redirect = read(
          'android/app/src/main/kotlin/io/biatec/authenticator/LoginRedirectActivity.kt');
      expect(redirect,
          contains('loginAnswer(it, BuildConfig.LOGIN_REDIRECTS)'));
      // What was checked is what is passed on: a Uri object of another app can read like a return address and be opaque inside.
      expect(redirect, contains('val answer = intent.data?.toString()?.let'));
      expect(redirect, contains('.setData(Uri.parse(answer))'));
      expect(gradle, contains('javaArray(loginLinks))'));
      expect(gradle, contains('javaArray(loginLinks + loginDebugLink))'));
    });

    test('#510: the login finds its way back without an affinity', () {
      // The browser's intent goes into the app's own task by the task, not by an affinity.
      final redirect = read(
          'android/app/src/main/kotlin/io/biatec/authenticator/LoginRedirectActivity.kt');
      expect(redirect, contains('task.startActivity(this, receiver, null)'));
      expect(redirect,
          contains('"net.openid.appauth.RedirectUriReceiverActivity"'));
      // singleTask looks for a task with the same affinity, finds none and starts a second activity that knows no sign-in.
      expect(activityTag(manifest, 'AuthorizationManagementActivity'),
          contains('android:launchMode="singleTop"'));
    });

    test(
        'T-247: MainActivity has its launcher filter and exactly one VIEW filter, for the link code of a service (a custom scheme, host link, nothing else)',
        () {
      final main = RegExp(
              r'<activity\s[^>]*android:name="\.MainActivity"[^>]*>.*?</activity>',
              dotAll: true)
          .firstMatch(manifest)!
          .group(0)!;
      // The comments carry no filter: look at the elements only.
      final xml = main.replaceAll(RegExp(r'<!--.*?-->', dotAll: true), '');
      final filters = RegExp(r'<intent-filter[ >].*?</intent-filter>', dotAll: true)
          .allMatches(xml)
          .map((m) => m.group(0)!)
          .toList();
      expect(filters, hasLength(2));
      final launcher = filters.firstWhere((f) => f.contains('android.intent.action.MAIN'));
      expect(launcher, contains('android.intent.category.LAUNCHER'));
      expect(launcher, isNot(contains('android.intent.action.VIEW')));
      final view = filters.singleWhere((f) => f.contains('android.intent.action.VIEW'));
      expect(view, isNot(contains('android.intent.action.MAIN')));
      expect('<data '.allMatches(view).length, 1);
      expect(RegExp(r'android:scheme="([^"]*)"').allMatches(view).map((m) => m.group(1)).toList(),
          ['biatec-authenticator']);
      expect(RegExp(r'android:host="([^"]*)"').allMatches(view).map((m) => m.group(1)).toList(),
          ['link']);
      // Nothing wider: no path, port or MIME type, and no second scheme on this activity.
      expect(view, isNot(contains('android:path')));
      expect(view, isNot(contains('android:port')));
      expect(view, isNot(contains('android:mimeType')));
      expect(view, contains('android.intent.category.BROWSABLE'));
      expect(view, contains('android.intent.category.DEFAULT'));
      // A custom scheme cannot be verified like an app link.
      expect(view, isNot(contains('autoVerify')));
      // MainActivity was exported already: this adds no exported component.
      expect('android:exported="true"'.allMatches(manifest).length, 2);
    });

    test('the app declares the permission it needs itself', () {
      expect(manifest, contains('android.permission.INTERNET'));
    });

    test('the window is secure and the keystore plugin is wired', () {
      expect(activity, contains('FLAG_SECURE'));
      expect(activity, contains('flutterEngine.plugins.add(KeystorePlugin('));
      expect(activity, contains('FlutterFragmentActivity'),
          reason: 'local_auth needs a FragmentActivity');
      final plugin = read(
          'android/app/src/main/kotlin/io/biatec/authenticator/KeystorePlugin.kt');
      expect(plugin, contains('io.biatec.authenticator/keystore'));
      expect(Directory('native').existsSync(), isFalse,
          reason: 'there must be one copy of the plugins');
    });

    test('the release build is signed with a key that is not in the repository',
        () {
      expect(gradle, isNot(contains('getByName("debug")')));
      expect(gradle, contains('key.properties'));
      expect(gradle, contains('signingConfigs.getByName("release")'));
      expect(gradle, contains('isMinifyEnabled = true'));
      expect(gradle, contains('applicationId = "io.biatec.authenticator"'));
      final ignore = read('android/.gitignore');
      for (final pattern in ['key.properties', '*.jks', '*.keystore']) {
        expect(ignore, contains(pattern));
      }
    });
  });

  // CI sets this after building the release APK, so a manifest that is not found fails the test instead of skipping it.
  final requireMergedManifest =
      Platform.environment['REQUIRE_MERGED_MANIFEST'] == '1';

  group('Android merged release manifest (after flutter build apk --release)',
      () {
    // The final merged release manifest, by the path of the task that writes it, so neither recency nor an intermediate (main-only)
    // manifest decides: processReleaseManifest (current AGP), then the older layout without a task folder.
    final file = [
      'build/app/intermediates/merged_manifests/release/processReleaseManifest/AndroidManifest.xml',
      'build/app/intermediates/merged_manifests/release/AndroidManifest.xml',
    ].map(File.new).where((f) => f.existsSync()).firstOrNull;

    test('every exported component but the launcher is guarded by a permission',
        () {
      expect(file, isNotNull,
          reason: 'build the release APK first (flutter build apk --release)');
      final xml = file!.readAsStringSync();
      expect(xml, contains('android:allowBackup="false"'));
      expect(xml, contains('android:usesCleartextTraffic="false"'));
      expect(xml, isNot(contains('android:debuggable="true"')));
      final tags = RegExp(r'<(activity|service|receiver|provider)\b[^>]*>')
          .allMatches(xml)
          .map((m) => m.group(0)!)
          .where((t) => t.contains('android:exported="true"'));
      expect(tags, isNotEmpty);
      for (final tag in tags) {
        if (tag.contains('.MainActivity')) continue;
        // T-242: the login redirect (see the main manifest test above); its filters are checked below.
        if (tag.contains('.LoginRedirectActivity')) continue;
        expect(tag, contains('android:permission='),
            reason: 'an exported component without a permission: $tag');
      }
    },
        skip: file == null && !requireMergedManifest
            ? 'no merged release manifest: build the release APK first'
            : false);

    test('#510: no activity of a library brings an affinity or AppAuth\'s launch mode back',
        () {
      expect(file, isNotNull,
          reason: 'build the release APK first (flutter build apk --release)');
      final xml = file!.readAsStringSync();
      expect(RegExp(r'<application[^>]*>').firstMatch(xml)!.group(0)!,
          contains('android:taskAffinity=""'));
      expect(affinities(xml), everyElement(isEmpty));
      expect(activityTag(xml, 'AuthorizationManagementActivity'),
          contains('android:launchMode="singleTop"'));
      expect(activityTag(xml, 'RedirectUriReceiverActivity'),
          contains('android:exported="false"'));
    },
        skip: file == null && !requireMergedManifest
            ? 'no merged release manifest: build the release APK first'
            : false);

    test('the merged release manifest has no custom scheme anywhere', () {
      expect(file, isNotNull,
          reason: 'build the release APK first (flutter build apk --release)');
      final xml = file!.readAsStringSync();
      final redirect = RegExp(
              r'<activity[^>]*\.LoginRedirectActivity.*?</activity>',
              dotAll: true)
          .firstMatch(xml)!
          .group(0)!;
      final schemes = RegExp(r'android:scheme="([^"]*)"')
          .allMatches(redirect)
          .map((m) => m.group(1))
          .toSet();
      expect(
          RegExp(r'android:host="([^"]*)"')
              .allMatches(redirect)
              .map((m) => m.group(1))
              .toSet(),
          AppConfig.appLinkHosts);
      expect(schemes, {'https'},
          reason: 'a release build returns from the browser through an app link only');
    },
        skip: file == null && !requireMergedManifest
            ? 'no merged release manifest: build the release APK first'
            : false);
  });

  group('iOS', () {
    final plist = read('ios/Runner/Info.plist');
    final delegate = read('ios/Runner/AppDelegate.swift');
    final project = read('ios/Runner.xcodeproj/project.pbxproj');

    test(
        'App Transport Security has no exceptions and the only URL scheme is the link code of a service (T-247)',
        () {
      expect(plist, isNot(contains('NSAllowsArbitraryLoads')));
      expect(plist, isNot(contains('NSExceptionDomains')));
      // Exactly one scheme: biatec-authenticator (the link code, parsed strictly and never acted on without the link screen).
      expect('CFBundleURLTypes'.allMatches(plist).length, 1);
      final schemes = RegExp(
              r'<key>CFBundleURLSchemes</key>\s*<array>(.*?)</array>',
              dotAll: true)
          .allMatches(plist)
          .expand((m) => RegExp(r'<string>(.*?)</string>').allMatches(m.group(1)!))
          .map((m) => m.group(1))
          .toList();
      expect(schemes, ['biatec-authenticator']);
      expect(plist, contains('NSFaceIDUsageDescription'));
    });

    test('the camera and Face ID texts are in both languages, in the target, and the plist says the English ones', () {
      expect(plist, contains('<string>sk</string>'));
      expect(project, matches(RegExp(r'knownRegions = \([^)]*\bsk\b')));
      final resources = RegExp(r'/\* Begin PBXResourcesBuildPhase section \*/.*?/\* End', dotAll: true).firstMatch(project)!.group(0)!;
      expect(resources, contains('InfoPlist.strings in Resources'));
      Map<String, String> texts(String language) {
        expect(project, contains('path = $language.lproj/InfoPlist.strings;'));
        return {
          for (final m in RegExp(r'^"(\w+)" = "([^"]+)";$', multiLine: true)
              .allMatches(read('ios/Runner/$language.lproj/InfoPlist.strings').replaceAll('\r', '')))
            m.group(1)!: m.group(2)!
        };
      }

      final en = texts('en'), sk = texts('sk');
      expect(en.keys, unorderedEquals(['NSCameraUsageDescription', 'NSFaceIDUsageDescription']));
      expect(sk.keys, unorderedEquals(en.keys));
      en.forEach((key, text) {
        expect(plist, matches(RegExp('<key>$key</key>\\s*<string>${RegExp.escape(text)}</string>')));
        expect(sk[key], isNot(text));
      });
    });

    test(
        'the Secure Enclave plugin and the screen cover are in the target and started',
        () {
      expect(delegate, contains('KeystorePlugin.register('));
      expect(delegate, contains('ScreenCover.shared.start()'));
      for (final file in ['KeystorePlugin.swift', 'ScreenCover.swift']) {
        expect('$file in Sources */,'.allMatches(project).length, 1,
            reason: '$file must be in the Runner sources build phase once');
        expect(File('ios/Runner/$file').existsSync(), isTrue);
      }
      expect(read('ios/Runner/KeystorePlugin.swift'),
          contains('io.biatec.authenticator/keystore'));
    });

    test('the bundle identifier matches Android', () {
      expect(project,
          contains('PRODUCT_BUNDLE_IDENTIFIER = io.biatec.authenticator;'));
      expect(project, isNot(contains('biatecAuthenticator')));
    });
  });

  // BCHAT-091, BCHAT-087. What these calls do is tested by the programs of windows/test, on a Windows machine in CI; this says that the app makes them.
  group('Windows runner', () {
    final window = cpp('windows/runner/flutter_window.cpp');
    final keystore = cpp('windows/runner/keystore.cpp');
    final channels = cpp('windows/runner/key_channels.cpp');

    test('every window is protected from capture before it has content', () {
      final from = window.indexOf('bool FlutterWindow::OnCreate()');
      final body = window.substring(from, window.indexOf('\n}\n', from));
      final protect = body.indexOf('capture_guard::Protect(GetHandle());');
      expect(protect, greaterThan(-1));
      for (final later in [
        'std::make_unique<flutter::FlutterViewController>',
        'SetChildContent(',
        'Show()',
      ]) {
        expect(body.indexOf(later), greaterThan(protect), reason: later);
      }
      // Windows can drop the protection of a window that is hidden or minimized: every message goes through the guard.
      expect(
          window.substring(window.indexOf('FlutterWindow::MessageHandler(')),
          contains(RegExp(
              r'noexcept \{\s*capture_guard::KeepProtected\(hwnd, message, lparam\);')));
      // Always, as on Android: not a choice of a build or of the Dart side.
      expect(body.substring(0, protect), isNot(contains('#if')));
      expect(read('windows/runner/CMakeLists.txt'),
          contains('"capture_guard.cpp"'));
    });

    test('a refused protection is logged, and nothing takes it off again', () {
      final guard = cpp('windows/runner/capture_guard.cpp');
      expect(guard, contains('WDA_EXCLUDEFROMCAPTURE'));
      expect(guard, contains('WDA_MONITOR'));
      expect(guard, contains('NOT protected from screen capture'));
      for (final f
          in Directory('windows/runner').listSync().whereType<File>()) {
        final name = f.uri.pathSegments.last;
        if (!RegExp(r'\.(cpp|h)$').hasMatch(name)) continue;
        if (name.startsWith('capture_guard')) continue;
        expect(cpp(f.path), isNot(contains('SetWindowDisplayAffinity')),
            reason: name);
      }
    });

    test('a key store error owns its text and does not show a status', () {
      // Every KeyError is made from fixed texts; a status goes through Refused(), to the debug output.
      final made = RegExp(r'KeyError\(([^;]*);')
          .allMatches('$keystore\n$channels')
          .map((m) => m.group(1)!)
          .toList();
      expect(made.length, greaterThan(20));
      for (final arguments in made) {
        expect(arguments, isNot(contains('to_string')), reason: arguments);
      }
      expect(
          cpp('windows/runner/keystore.h'), contains('std::string message_;'));
      // With _HAS_EXCEPTIONS=0 this would not catch what the C++ runtime throws.
      expect(channels, isNot(contains('catch (const std::')));
    });
  });

  // T-227: window and build hardening. Like the groups above, these read the committed project files.
  group('Android window and build hardening (T-227)', () {
    final activity = read(
        'android/app/src/main/kotlin/io/biatec/authenticator/MainActivity.kt');
    final manifest = read('android/app/src/main/AndroidManifest.xml');
    final gradle = read('android/app/build.gradle.kts');
    final proguard = read('android/app/proguard-rules.pro');

    test('the window is secure before the first frame, not after', () {
      final secure = activity.indexOf('window.setFlags(');
      final create = activity.indexOf('super.onCreate(');
      expect(secure, greaterThan(-1));
      expect(create, greaterThan(-1));
      expect(secure, lessThan(create),
          reason: 'FLAG_SECURE must be set before the view is created');
    });

    test('recents screenshots are off and overlays are hidden or ignored', () {
      expect(activity, contains('setRecentsScreenshotEnabled(false)'));
      expect(activity, contains('setHideOverlayWindows(true)'));
      expect(activity, contains('filterTouchesWhenObscured = true'));
      // The filter is only for Android 11 and older, where overlays cannot be hidden.
      expect(activity, contains('SDK_INT < 31'));
      // The overlay API needs its permission, and each call is behind its API level.
      expect(manifest, contains('android.permission.HIDE_OVERLAY_WINDOWS'));
      expect(activity, contains('Build.VERSION.SDK_INT >= 33'));
      expect(activity, contains('Build.VERSION.SDK_INT >= 31'));
    });

    test('the touch filter is set after the window exists', () {
      expect(activity.indexOf('window.decorView.filterTouchesWhenObscured'),
          greaterThan(activity.indexOf('super.onCreate(')));
    });

    test('touches are not gated window-wide on partial occlusion', () {
      // Gating every partially obscured touch locks the whole app on Android 10 and 11 whenever a chat head, a screen filter or even the
      // app's own toast is on screen. The activity only notes the flag, and the approve action asks for it (T-220, touch_guard_test.dart).
      final from = activity.indexOf('override fun dispatchTouchEvent(');
      expect(from, isNonNegative);
      final body =
          activity.substring(from, activity.indexOf('\n    }\n', from));
      expect(body, contains('return super.dispatchTouchEvent(ev)'));
      expect(body, isNot(contains('return true')));
      expect(body, isNot(contains('return false')));
      expect(activity, contains('asks for it on the approve action'));
    });

    test('the release build is not debuggable and strips logging', () {
      expect(gradle, contains('isDebuggable = false'));
      expect(gradle, contains('isJniDebuggable = false'));
      expect(gradle, contains('isShrinkResources = true'));
      expect(proguard, contains('-assumenosideeffects class android.util.Log'));
      expect(proguard, contains('isLoggable(...) return false'));
      for (final level in ['v', 'd', 'i', 'w', 'e', 'wtf', 'println']) {
        expect(proguard, contains('public static int $level(...);'),
            reason: 'Log.$level is stripped');
      }
    });

    test('no source file logs', () {
      // Kotlin and Java, wherever they sit under src/main. Flutter's generated GeneratedPluginRegistrant is not ours (it is rewritten on
      // every build, and its Log calls are stripped by R8 with the rest).
      for (final f in Directory('android/app/src/main')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.kt') || f.path.endsWith('.java'))
          .where((f) => !f.path.endsWith('GeneratedPluginRegistrant.java'))) {
        final code = f.readAsStringSync();
        for (final pattern in [
          r'\bLog\.[a-zA-Z]+\(',
          r'printStackTrace',
          r'System\.(out|err)',
          r'\bprintln\(',
          r'Timber\.',
        ]) {
          expect(RegExp(pattern).hasMatch(code), isFalse,
              reason: '${f.path} must not log ($pattern)');
        }
      }
    });

    test('no Dart source in lib logs', () {
      // R8 cannot strip Dart print/debugPrint (they reach logcat through the engine), so the Dart code must not log at all.
      for (final f in Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))) {
        final code = f.readAsStringSync();
        for (final pattern in [
          r'(^|[^\w.])print\(',
          r'\bdebugPrint\(',
          r'\bdebugPrintStack\(',
          r'\bdeveloper\.log\(',
          r'''import\s+['"]dart:developer['"]''',
          r'\bstd(out|err)\.',
          r'''import\s+['"]package:(logging|logger)/''',
        ]) {
          expect(RegExp(pattern, multiLine: true).hasMatch(code), isFalse,
              reason: '${f.path} must not log ($pattern)');
        }
      }
    });

    test(
        'the data extraction rules still exclude every domain from both transfers',
        () {
      final rules =
          read('android/app/src/main/res/xml/data_extraction_rules.xml');
      // Each section on its own excludes every domain, so a domain dropped from one transfer fails even if it is listed twice in the other.
      for (final section in ['cloud-backup', 'device-transfer']) {
        final body = RegExp('<$section>([\\s\\S]*?)</$section>')
            .firstMatch(rules)
            ?.group(1);
        expect(body, isNotNull, reason: '<$section> is missing');
        for (final domain in excludedDomains) {
          expect(body, contains('<exclude domain="$domain" />'),
              reason: '$domain in $section');
        }
      }
    });
  });

  group('iOS storage, keyboard and privacy (T-227)', () {
    final delegate = read('ios/Runner/AppDelegate.swift');
    final project = read('ios/Runner.xcodeproj/project.pbxproj');
    final privacy = read('ios/Runner/PrivacyInfo.xcprivacy');

    test('app folders are excluded from backup at launch', () {
      expect(delegate, contains('excludeStorageFromBackup()'));
      expect(delegate, contains('isExcludedFromBackup = true'));
      // Library holds Application Support and Caches, so it and Documents cover every app folder.
      for (final place in [
        '.libraryDirectory',
        '.applicationSupportDirectory',
        '.documentDirectory'
      ]) {
        expect(delegate, contains(place));
      }
      // A failure is not hidden by try?; it is retried on the next launch, and only a debug build says so.
      expect(delegate, isNot(contains('try? url.setResourceValues')));
      // Documents is created before it is flagged, so a folder created later in the session is covered from the start.
      expect(
          delegate,
          contains(
              'fm.createDirectory(at: url, withIntermediateDirectories: true)'));
      expect(delegate, contains('could not exclude'));
      // Called inside didFinishLaunching, before the app (and its plugins) start to write.
      final launch = delegate.indexOf('didFinishLaunchingWithOptions');
      final exclude =
          delegate.indexOf('AppDelegate.excludeStorageFromBackup()');
      final superCall =
          delegate.indexOf('return super.application(application, didFinish');
      expect(exclude, greaterThan(launch));
      expect(exclude, lessThan(superCall),
          reason: 'before super starts the Flutter engine and plugins');
    });

    test('third-party keyboards are not allowed', () {
      expect(delegate, contains('shouldAllowExtensionPointIdentifier'));
      expect(delegate, contains('extensionPointIdentifier != .keyboard'));
      // FlutterAppDelegate does not implement this method, so "override" would not compile; @objc exposes it to UIKit.
      expect(
          RegExp(r'override\s+func\s+application\(\s*_ application: UIApplication,\s*shouldAllowExtensionPointIdentifier')
              .hasMatch(delegate),
          isFalse);
      expect(
          RegExp(r'@objc\s+func\s+application\(\s*_ application: UIApplication,\s*shouldAllowExtensionPointIdentifier')
              .hasMatch(delegate),
          isTrue);
    });

    test('no Swift source logs outside a debug build', () {
      for (final f in Directory('ios/Runner')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.swift'))) {
        final code = releaseOnly(f.readAsStringSync());
        for (final pattern in [
          r'\bNSLog\(',
          r'\bprint\(',
          r'\bos_log\(',
          r'Logger\('
        ]) {
          expect(RegExp(pattern).hasMatch(code), isFalse,
              reason: '${f.path} must not log in a release build ($pattern)');
        }
      }
    });

    test('the privacy manifest says no tracking, and is part of the app bundle',
        () {
      // Whitespace-tolerant: a checkout may have CRLF line endings.
      expect(
          RegExp(r'<key>NSPrivacyTracking</key>\s*<false/>').hasMatch(privacy),
          isTrue);
      expect(
          RegExp(r'<key>NSPrivacyTrackingDomains</key>\s*<array/>')
              .hasMatch(privacy),
          isTrue);
      expect(privacy, contains('NSPrivacyCollectedDataTypeDeviceID'));
      // The device token, key and signed approvals are tied to the user's account.
      expect(privacy, contains('NSPrivacyCollectedDataTypeUserID'));
      expect(
          'PrivacyInfo.xcprivacy in Resources */,'.allMatches(project).length,
          1,
          reason: 'it must be in the Resources build phase once');
      expect('path = PrivacyInfo.xcprivacy;'.allMatches(project).length, 1);
    });

    test('the keychain items stay on this device', () {
      final storage = read('lib/security/secure_storage.dart');
      // The code itself, not the doc comment that names the same class.
      expect(
          RegExp(r'^[^/\n]*iOptions:\s*IOSOptions\(\s*accessibility:\s*KeychainAccessibility\.unlocked_this_device\s*\)',
                  multiLine: true)
              .hasMatch(storage),
          isTrue);
    });
  });

  group('release build in CI (T-227)', () {
    final ci = File('../../.github/workflows/ci.yml');

    test('is obfuscated, splits the symbols off and keeps them as an artifact',
        () {
      final text = ci.readAsStringSync();
      expect(text, contains('flutter build apk --release --obfuscate'));
      expect(text, contains('--split-debug-info=build/symbols'));
      expect(text, contains('actions/upload-artifact@'));
      expect(text, contains('authenticator-debug-symbols'));
      // The repository is public, so only the encrypted symbols are uploaded, never the folder itself.
      expect(text,
          contains('path: apps/biatec_authenticator/build/symbols.tar.gz.gpg'));
      // Every uploaded path that names the symbols is the encrypted file (whatever the line endings or a trailing slash).
      final symbolPaths =
          RegExp(r'^\s*path:\s*(\S*symbols\S*)\s*$', multiLine: true)
              .allMatches(text)
              .map((m) => m.group(1)!)
              .toList();
      expect(symbolPaths, isNotEmpty);
      for (final p in symbolPaths) {
        expect(p, endsWith('.gpg'), reason: 'unencrypted symbols upload: $p');
      }
      // Nor on any other line, such as an entry of a multi-line "path: |" list: the folder itself is never named as a whole.
      expect(
          RegExp(r'build/symbols/?[ \t]*\r?$', multiLine: true).hasMatch(text),
          isFalse,
          reason: 'the raw symbols folder is named for upload');
      expect(text, contains('--symmetric --cipher-algo AES256'));
      // The throwaway signing key is removed again and never a repository file.
      expect(text,
          contains('rm -f android/key.properties android/ci-throwaway.jks'));
      // The unit tests run before the build, so a failing build still reports them; the hardening test runs again after it, with a
      // missing merged manifest made a failure.
      final build = text.indexOf('flutter build apk --release');
      final unit =
          text.indexOf(RegExp(r'^\s*- run: flutter test\s*$', multiLine: true));
      final hardening = text.indexOf('REQUIRE_MERGED_MANIFEST: "1"');
      expect(unit, greaterThan(-1));
      expect(unit, lessThan(build));
      expect(hardening, greaterThan(build));
      expect(text, contains('flutter test test/platform_hardening_test.dart'));
    }, skip: ci.existsSync() ? false : 'run from the repository checkout');
  });
}
