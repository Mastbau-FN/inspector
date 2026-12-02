import 'dart:async';
import 'dart:io';

import 'package:MBG_Inspektionen/backend/failedRequestManager.dart';
import 'package:MBG_Inspektionen/backend/progressManagerStateNotifier.dart';
import 'package:MBG_Inspektionen/l10n/app_localizations_de.dart';
import 'package:MBG_Inspektionen/l10n/locales.dart';
import 'package:MBG_Inspektionen/pages/settings/settingsView.dart';
import 'package:awesome_notifications/awesome_notifications_platform_interface.dart';
import 'package:MBG_Inspektionen/options.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  group('runSyncWithProgress', () {
    late List<(double, bool?)> reported;
    void onProgress(
            double overall, bool? success, String? _, double __, String ___) =>
        reported.add((overall, success));

    setUp(() => reported = []);

    test('ends after success and reports the result once', () async {
      final success = await runSyncWithProgress(
        onProgress: onProgress,
        sync: (report) async {
          report(0.5, null, 'a', 1.0, '');
          report(1.0, true, null, 1.0, '');
        },
      ).timeout(const Duration(seconds: 2));

      expect(success, isTrue);
      expect(reported, [(0.5, null), (1.0, true)]);
    });

    test('ends with a failure if the sync throws', () async {
      final success = await runSyncWithProgress(
        onProgress: onProgress,
        sync: (report) async {
          report(0.25, null, 'a', 1.0, '');
          throw StateError('unexpected');
        },
      ).timeout(const Duration(seconds: 2));

      expect(success, isFalse);
      expect(reported, [(0.25, null), (1.0, false)]);
    });

    test('ends with a failure if the sync throws synchronously', () async {
      final success = await runSyncWithProgress(
        onProgress: onProgress,
        sync: (report) => throw StateError('unexpected'),
      ).timeout(const Duration(seconds: 2));

      expect(success, isFalse);
      expect(reported, [(1.0, false)]);
    });

    test('ends with a failure if the sync reports no result', () async {
      final success = await runSyncWithProgress(
        onProgress: onProgress,
        sync: (report) async {},
      ).timeout(const Duration(seconds: 2));

      expect(success, isFalse);
    });

    test('an error in the display does not abort the upload', () async {
      var uploaded = false;
      final success = await runSyncWithProgress(
        onProgress: (_, __, ___, ____, _____) => throw StateError('disposed'),
        sync: (report) async {
          report(0.5, null, 'a', 1.0, '');
          uploaded = true;
          report(1.0, true, null, 1.0, '');
        },
      );

      expect(uploaded, isTrue);
      expect(success, isTrue);
    });
  });

  group('withSyncKeepAlive', () {
    // The test binding fails a test that leaves a timer running.
    testWidgets('stops the timer after an exception', (tester) async {
      var pings = 0;
      final upload = Completer<void>();
      Object? error;
      unawaited(withSyncKeepAlive<void>(
        interval: const Duration(seconds: 30),
        ping: () async {
          pings++;
          throw const SocketException('offline');
        },
        body: () => upload.future,
      ).catchError((Object e) {
        error = e;
      }));

      await tester.pump(const Duration(seconds: 61));
      expect(pings, 2);

      upload.completeError(StateError('unexpected'));
      await tester.pump();
      expect(error, isStateError);

      await tester.pump(const Duration(minutes: 5));
      expect(pings, 2);
    });

    testWidgets('stops the timer after success', (tester) async {
      var pings = 0;
      final result = await withSyncKeepAlive<int>(
        ping: () async => pings++,
        body: () async => 4,
      );
      await tester.pump(const Duration(minutes: 5));
      expect(result, 4);
      expect(pings, 0);
    });
  });

  group('retryFailedrequests', () {
    const notifications = MethodChannel('awesome_notifications');
    const connectivity =
        MethodChannel('dev.fluttercommunity.plus/connectivity');
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    const toasts = MethodChannel('PonnamKarthik/fluttertoast');
    const storage =
        MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    Object? user;
    late Directory documents;
    late List<String> messages;
    var connections = ['wifi'];

    setUp(() async {
      S.current = AppLocalizationsDe();
      AwesomeNotificationsPlatform.operatingSystem = 'android';
      AwesomeNotificationsPlatform.resetInstance();
      SharedPreferences.setMockInitialValues({});
      documents = await Directory.systemTemp.createTemp('sync-completion-');
      messages = [];
      connections = ['wifi'];
      messenger.setMockMethodCallHandler(notifications, (call) async => true);
      messenger.setMockMethodCallHandler(
          connectivity, (call) async => connections);
      messenger.setMockMethodCallHandler(paths, (call) async => documents.path);
      user = null;
      messenger.setMockMethodCallHandler(storage, (call) async => user);
      messenger.setMockMethodCallHandler(toasts, (call) async {
        if (call.method == 'showToast') {
          messages.add((call.arguments as Map)['msg'] as String);
        }
        return true;
      });
    });

    tearDown(() async {
      AwesomeNotificationsPlatform.operatingSystem = Platform.operatingSystem;
      AwesomeNotificationsPlatform.resetInstance();
      for (final channel in [
        notifications,
        connectivity,
        paths,
        toasts,
        storage
      ]) {
        messenger.setMockMethodCallHandler(channel, null);
      }
      if (await documents.exists()) await documents.delete(recursive: true);
    });

    Future<BuildContext> context(WidgetTester tester) async {
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      return tester.element(find.byType(SizedBox).first);
    }

    testWidgets('returns and reports the end to the display', (tester) async {
      final reported = <bool?>[];
      final element = await context(tester);
      // without a logged in user the sync ends right after it started
      final success = await tester.runAsync(() => FailedRequestmanager()
          .retryFailedrequests(
            context: element,
            onProgress: (_, success, __, ___, ____) => reported.add(success),
          )
          .timeout(const Duration(seconds: 10)));

      expect(success, isFalse);
      expect(reported, [false]);
      final preferences = await SharedPreferences.getInstance();
      expect(preferences.getBool(sync_in_progress_str), isFalse);
    });

    testWidgets('reports success once everything is uploaded', (tester) async {
      user = 'TEST';
      final reported = <bool?>[];
      final element = await context(tester);
      final success = await tester.runAsync(() => FailedRequestmanager()
          .retryFailedrequests(
            context: element,
            onProgress: (_, success, __, ___, ____) => reported.add(success),
          )
          .timeout(const Duration(seconds: 10)));

      expect(success, isTrue);
      expect(reported, [true]);
    });

    testWidgets('names the reason if mobile uploads are not allowed',
        (tester) async {
      Options().useMobileNetworkForUpload = false;
      addTearDown(() => Options().useMobileNetworkForUpload = true);
      connections = ['mobile'];
      final element = await context(tester);
      final reported = <bool?>[];
      final success = await tester.runAsync(() => FailedRequestmanager()
          .retryFailedrequests(
            context: element,
            onProgress: (_, success, __, ___, ____) => reported.add(success),
          )
          .timeout(const Duration(seconds: 10)));

      expect(success, isFalse);
      expect(reported, isEmpty);
      expect(messages, ['mobile Netzwerke nicht erlaubt']);
    });
  });

  test('waiting for the progress writer ends if preferences are unreadable',
      () async {
    SharedPreferences.setMockInitialValues({sync_progress_str: 'no number'});
    addTearDown(() => SharedPreferences.setMockInitialValues({}));
    await UploadProgressWriter()
        .awaitInitDone()
        .timeout(const Duration(seconds: 2));
  });

  group('display after the sync', () {
    GroupedInspection inspection(String pjNr, int total) => GroupedInspection(
          pjNr: pjNr,
          requests: const [],
          total: total,
          completed: 0,
          progress: 0,
          requestTypes: const {},
          totalSize: 0,
          lastModified: DateTime(2026, 12, 2),
        );

    test('a synchronized inspection is completed', () {
      final data = InspectionData()
        ..setAnalyzedInspections([inspection('6006413', 4)])
        ..updateProgress('6006413', 1.0);

      data.finishSync([]);

      expect(data.completedInspections, ['6006413']);
    });

    test('an inspection with remaining requests stays open', () {
      final data = InspectionData()
        ..setAnalyzedInspections(
            [inspection('6006413', 4), inspection('6006386', 3)])
        ..updateProgress('6006413', 1.0)
        ..updateProgress('6006386', 1.0);

      data.finishSync([inspection('6006386', 1)]);

      expect(data.completedInspections, ['6006413']);
      expect(data.inspectionProgress, isEmpty);
      expect(
        data.analyzedInspections!.map((entry) => (entry.pjNr, entry.total)),
        [('6006413', 4), ('6006386', 1)],
      );
    });
  });
}
