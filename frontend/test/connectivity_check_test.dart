import 'package:MBG_Inspektionen/backend/api.dart';
import 'package:MBG_Inspektionen/backend/connectivity_check.dart';
import 'package:MBG_Inspektionen/backend/helpers.dart';
import 'package:MBG_Inspektionen/classes/exceptions.dart';
import 'package:MBG_Inspektionen/l10n/app_localizations_de.dart';
import 'package:MBG_Inspektionen/l10n/locales.dart';
import 'package:MBG_Inspektionen/options.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dev.fluttercommunity.plus/connectivity');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  void connectedTo(List<String> connections) =>
      messenger.setMockMethodCallHandler(channel, (call) async => connections);

  Future<void> tryNetwork(SimulatedRequestType type) =>
      API().tryNetwork(requestType: type).then((_) {});

  Matcher refusedWith(String cause) =>
      throwsA(isA<NoConnectionToBackendException>()
          .having((e) => e.cause, 'cause', cause));

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    S.current = AppLocalizationsDe();
    Options()
      ..forceOffline = false
      ..useMobileNetworkForUpload = false
      ..useMobileNetworkForDownload = true;
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    Options()
      ..useMobileNetworkForUpload = false
      ..useMobileNetworkForDownload = true;
  });

  test('recognizes a missing network', () {
    expect(hasNetworkConnection([ConnectivityResult.none]), isFalse);
    expect(hasNetworkConnection([]), isFalse);
    expect(hasNetworkConnection([ConnectivityResult.mobile]), isTrue);
    expect(hasNetworkConnection([ConnectivityResult.other]), isTrue);
  });

  test('recognizes mobile data, also below a VPN', () {
    expect(usesMobileNetwork([ConnectivityResult.mobile]), isTrue);
    expect(
        usesMobileNetwork([ConnectivityResult.vpn, ConnectivityResult.mobile]),
        isTrue);
    expect(
        usesMobileNetwork([ConnectivityResult.wifi, ConnectivityResult.mobile]),
        isFalse);
    expect(usesMobileNetwork([ConnectivityResult.wifi]), isFalse);
    expect(usesMobileNetwork([ConnectivityResult.none]), isFalse);
  });

  test('refuses requests without a network', () async {
    connectedTo(['none']);
    for (final type in SimulatedRequestType.values) {
      await expectLater(
          tryNetwork(type), refusedWith('Kein Netzwerk verfügbar'));
    }
  });

  test('applies the upload setting to mobile data', () async {
    connectedTo(['mobile']);
    await expectLater(tryNetwork(SimulatedRequestType.PUT),
        refusedWith('mobile Netzwerke nicht erlaubt'));
    await expectLater(tryNetwork(SimulatedRequestType.DELETE),
        refusedWith('mobile Netzwerke nicht erlaubt'));
    await tryNetwork(SimulatedRequestType.GET);

    Options().useMobileNetworkForUpload = true;
    await tryNetwork(SimulatedRequestType.PUT);
  });

  test('applies the download setting to mobile data', () async {
    connectedTo(['vpn', 'mobile']);
    Options().useMobileNetworkForDownload = false;
    await expectLater(tryNetwork(SimulatedRequestType.GET),
        refusedWith('mobile Netzwerke nicht erlaubt'));
  });

  test('Wi-Fi is not restricted by the mobile settings', () async {
    connectedTo(['wifi']);
    Options().useMobileNetworkForDownload = false;
    await tryNetwork(SimulatedRequestType.GET);
    await tryNetwork(SimulatedRequestType.PUT);
  });
}
