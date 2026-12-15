import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/browser_integration_loader.dart';
import '../domain/browser_integration_snapshot.dart';

final browserIntegrationLoaderProvider =
    Provider<Future<BrowserIntegrationSnapshot> Function()>(
      (ref) => loadBrowserIntegrationSnapshot,
    );
