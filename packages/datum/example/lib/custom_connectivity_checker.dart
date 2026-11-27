// ignore_for_file: public_member_api_docs, sort_constructors_first

import 'package:datum/datum.dart';
import 'package:internet_connection_checker_plus/internet_connection_checker_plus.dart';

class CustomConnectivityChecker extends DatumConnectivityChecker {
  /// Uses the last answer of the library's background check (while Datum
  /// listens to [onStatusChange]) instead of probing before every sync.
  @override
  Future<bool> get isConnected async {
    final known = InternetConnection().lastTryResults;
    return known == null ? await InternetConnection().hasInternetAccess : known == InternetStatus.connected;
  }

  @override
  Stream<bool> get onStatusChange => InternetConnection().onStatusChange.map(
        (status) => status == InternetStatus.connected,
      );
}
