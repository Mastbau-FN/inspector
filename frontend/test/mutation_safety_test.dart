import 'dart:convert';
import 'dart:io';

import 'package:MBG_Inspektionen/backend/failedRequestManager.dart';
import 'package:MBG_Inspektionen/backend/remote.dart';
import 'package:MBG_Inspektionen/classes/exceptions.dart';
import 'package:MBG_Inspektionen/classes/requestData.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  const scope = '6006413-1-1-7';
  late Directory documents;

  setUp(() async {
    documents = await Directory.systemTemp.createTemp('mutation-safety-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => documents.path);
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    if (await documents.exists()) await documents.delete(recursive: true);
  });

  RequestData upload(List<String> files) => RequestData(
        '/image/set',
        json: {
          'type': 'defect',
          'data': jsonEncode({
            'PjNr': 6006413,
            'E1': 1,
            'E2': 1,
            'E3': 7,
            'local_id': scope,
          }),
        },
        multipartFileNames: files,
      );

  Future<void> store(String name) async {
    final file = File('${documents.path}/$scope/$name');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(List.filled(16, 1));
  }

  const first = '02_12_2026_22_42_13.jpg';
  const second = '02_12_2026_22_42_14.jpg';
  const third = '02_12_2026_22_42_15.jpg';

  group('queued photo uploads', () {
    test('one missing photo does not discard the others', () async {
      await store(first);
      await store(third);
      final request =
          upload(['$scope/$first', '$scope/$second', '$scope/$third']);

      final missing = await canonicalizeImageMultipartFilenames(request);

      expect(missing, ['$scope/$second']);
      expect(request.multipartFileNames, ['$scope/$first', '$scope/$third']);
      // a retry must not report the same photo again
      expect(await canonicalizeImageMultipartFilenames(request), isEmpty);
    });

    test('an upload without any remaining photo is still isolated', () async {
      final request = upload(['$scope/$first', '$scope/$second']);

      await expectLater(
        canonicalizeImageMultipartFilenames(request),
        throwsA(isA<MultipartFileUnavailableException>()),
      );
      expect(request.multipartFileNames, ['$scope/$first', '$scope/$second']);
    });

    test('complete uploads are unchanged', () async {
      await store(first);
      await store(second);
      final request = upload(['$scope/$first', '$scope/$second']);

      expect(await canonicalizeImageMultipartFilenames(request), isEmpty);
      expect(request.multipartFileNames, ['$scope/$first', '$scope/$second']);
    });
  });

  group('changes', () {
    test('are saved only when the backend confirmed them', () {
      for (final status in [301, 400, 401, 403, 404, 500, 502, 503]) {
        expect(
          () => requireSuccessfulMutation(http.Response('', status)),
          throwsA(isA<BackendCommunicationException>()),
          reason: '$status',
        );
      }
      expect(() => requireSuccessfulMutation(null),
          throwsA(isA<BackendCommunicationException>()));
      expect(requireSuccessfulMutation(http.Response('{}', 200)).body, '{}');
      expect(requireSuccessfulMutation(http.Response('', 204)).statusCode, 204);
    });

    test('a rejected photo deletion is not treated as done', () async {
      final parser = Remote().deleteImageByHash('hash').parser;

      expect(() async => await parser(http.Response('', 500)),
          throwsA(isA<BackendCommunicationException>()));
      expect(await parser(http.Response('ok', 200)), 'ok');
    });

    test('rejected deletions are recognized', () {
      expect(wasDeletionRejected('{"success":false}'), isTrue);
      expect(wasDeletionRejected('{"success":true,"id":5}'), isFalse);
      expect(wasDeletionRejected('{}'), isFalse);
      expect(wasDeletionRejected('not json'), isFalse);
      expect(wasDeletionRejected(null), isFalse);
    });
  });

  test('an offline change follows the photo of its new entry', () {
    final sorted = sortSyncRequestsForDependencies([
      ('1', RequestData('/pruefer/touch')),
      ('2', RequestData('/set', json: {'type': 'defect'})),
      ('3', RequestData('/image/set', json: {'type': 'defect'})),
      ('4', RequestData('/update', json: {'type': 'defect'})),
      ('5', RequestData('/delete', json: {'type': 'defect'})),
    ]);

    expect(sorted.map((entry) => entry.$2!.route),
        ['/pruefer/touch', '/set', '/image/set', '/update', '/delete']);
  });
}
