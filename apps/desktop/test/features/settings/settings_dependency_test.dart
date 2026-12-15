import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('settings bindings have no dependency on the downloads feature', () {
    final file = File(
      'lib/features/settings/providers/settings_dependencies.dart',
    );
    expect(file.existsSync(), isTrue, reason: 'Settings must own its bindings');
    expect(file.readAsStringSync(), isNot(contains('/downloads/')));
  });
}
