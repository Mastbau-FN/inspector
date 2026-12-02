import 'dart:io';

import 'package:MBG_Inspektionen/backend/offlineProvider.dart' as offline;
import 'package:MBG_Inspektionen/options.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  late Directory documents;

  setUp(() async {
    documents = await Directory.systemTemp.createTemp('inspector-options-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => documents.path);
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    if (await documents.exists()) await documents.delete(recursive: true);
  });

  test('uploads over mobile data stay allowed on existing installations',
      () async {
    await IOOverrides.runZoned(() async {
      final stored = offline.db.collection(other).doc('__options__');
      // what earlier versions stored although nobody chose it
      await stored.set({
        'canBeOffline': true,
        'forceOffline': false,
        'useMobileNetworkForUpload': false,
        'useMobileNetworkForDownload': true,
        'no_image_placeholder_name': 'no_default_picture_yet',
        'useSystemTheme': true,
        'debugMode': false,
        'backupBeforeSync': true,
      });
      await Options().load();
      expect(Options().useMobileNetworkForUpload, isTrue);
      expect(Options().useSystemTheme, isTrue);

      // a choice made from now on is kept
      Options().useMobileNetworkForUpload = false;
      await Options().store();
      Options().useMobileNetworkForUpload = true;
      await Options().load();
      expect(Options().useMobileNetworkForUpload, isFalse);
    }, getCurrentDirectory: () => documents);
  });
}
