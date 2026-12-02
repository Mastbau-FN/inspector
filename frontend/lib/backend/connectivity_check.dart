import 'package:connectivity_plus/connectivity_plus.dart';

/// `connectivity_plus` reports every transport of the active network, e.g.
/// `[vpn, mobile]`, and never a single value.
bool hasNetworkConnection(List<ConnectivityResult> connections) =>
    connections.any((connection) => connection != ConnectivityResult.none);

/// Whether data sent now would use the mobile data plan. A VPN does not hide
/// the mobile network below it.
bool usesMobileNetwork(List<ConnectivityResult> connections) =>
    connections.contains(ConnectivityResult.mobile) &&
    !connections.contains(ConnectivityResult.wifi) &&
    !connections.contains(ConnectivityResult.ethernet);
