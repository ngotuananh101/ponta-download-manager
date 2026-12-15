import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/browser_integration_snapshot.dart';
import '../../providers/browser_integration_providers.dart';

final browserIntegrationStatusProvider =
    FutureProvider<BrowserIntegrationSnapshot>(
      (ref) => ref.watch(browserIntegrationLoaderProvider)(),
    );
