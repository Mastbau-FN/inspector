import 'dart:async';

import 'package:MBG_Inspektionen/backend/failedRequestManager.dart';
import 'package:MBG_Inspektionen/fragments/camera/cameraModel.dart';
import 'package:MBG_Inspektionen/fragments/camera/views/cameraMainPreview.dart';
import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _FakeCameraModel extends CameraModel {
  final pending = Completer<CameraController>();
  bool starting = true;
  int disposals = 0;

  @override
  bool get isStarting => starting;

  @override
  Future<CameraController> start({bool reuse = true}) => pending.future;

  @override
  Future<void> disposeCamera({bool cancelCapture = true}) async => disposals++;
}

void main() {
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');

  Future<_FakeCameraModel> pump(WidgetTester tester) async {
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProvider, (_) async => null);
    final model = _FakeCameraModel();
    await tester.pumpWidget(MaterialApp(
      home: ChangeNotifierProvider<CameraModel>.value(
        value: model,
        child: const CameraPreviewOnly(),
      ),
    ));
    addTearDown(() => tester.binding
        .handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    return model;
  }

  void change(WidgetTester tester, AppLifecycleState state) =>
      tester.binding.handleAppLifecycleStateChanged(state);

  testWidgets('the permission dialog does not cancel the starting camera',
      (tester) async {
    final model = await pump(tester);

    change(tester, AppLifecycleState.inactive);
    expect(model.disposals, 0);

    change(tester, AppLifecycleState.resumed);
    await tester.pump();
    expect(model.disposals, 0);
    expect(find.text('Keine Kamera verfügbar'), findsNothing);
  });

  testWidgets('a running camera is still released when the app gets inactive',
      (tester) async {
    final model = await pump(tester);
    model.starting = false;

    change(tester, AppLifecycleState.inactive);
    expect(model.disposals, 1);
  });

  testWidgets('a starting camera is released when the app is left',
      (tester) async {
    final model = await pump(tester);

    change(tester, AppLifecycleState.inactive);
    change(tester, AppLifecycleState.hidden);
    expect(model.disposals, greaterThan(0));
  });

  test('every queued request has a label in the sync view', () {
    const routes = [
      '/set',
      '/update',
      '/delete',
      '/image/set',
      '/deleteImgH',
      '/setMainImgH',
      '/pruefer/touch',
    ];
    final labels = routes.map(syncRequestLabel).toList();
    expect(labels.toSet(), hasLength(routes.length));
    expect(labels, everyElement(isNotEmpty));
    expect(labels, isNot(contains('Sonstige')));
    expect(syncRequestLabel('/unknown'), 'Sonstige');
  });
}
