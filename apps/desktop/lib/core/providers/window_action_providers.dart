import 'package:flutter_riverpod/flutter_riverpod.dart';

final minimizeAppProvider = Provider<Future<void> Function()>(
  (ref) => () async {},
);
final quitAppProvider = Provider<Future<void> Function()>((ref) => () async {});
