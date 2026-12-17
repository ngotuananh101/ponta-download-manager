"""Regression fixtures for the Dart architecture boundary check."""

from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from check_architecture import check_architecture


class ArchitectureTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.write('apps/desktop/pubspec.yaml', 'name: pdm\n')
        for name in ('download_core', 'download_scheduler', 'download_transport',
                     'download_storage', 'download_external'):
            self.write(f'packages/{name}/pubspec.yaml', f'name: {name}\n')

    def write(self, path, contents):
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(contents, encoding='utf-8')

    def desktop(self, path, contents):
        self.write(f'apps/desktop/lib/{path}', contents)

    def diagnostics(self):
        return '\n'.join(map(str, check_architecture(self.root)))

    def test_domain_rejects_framework_io_and_adapters(self):
        self.desktop('features/downloads/domain/workflow.dart', '''
import 'package:flutter/widgets.dart';
import 'package:riverpod/riverpod.dart';
import 'dart:io';
import 'package:download_ipc/download_ipc.dart';
import 'package:pdm_engine/pdm_engine.dart';
import '../data/repository.dart';
export 'package:pdm/features/downloads/presentation/view.dart';
import '../../../core/services/system_log_service.dart';
''')
        diagnostics = self.diagnostics()
        for line in range(2, 10):
            self.assertIn(f'workflow.dart:{line}:', diagnostics)

    def test_data_cannot_import_presentation(self):
        self.desktop('features/downloads/data/repo.dart',
                     "import '../presentation/providers/state.dart';")
        self.assertIn('repo.dart:1:', self.diagnostics())

    def test_presentation_cannot_import_concrete_adapters_or_other_features(self):
        self.desktop('features/downloads/presentation/view.dart', '''
import '../data/repo.dart';
import 'package:pdm/features/settings/providers/settings_dependencies.dart' as settings;
import 'package:pdm/core/services/autostart_service.dart';
import 'package:pdm_engine/pdm_engine.dart';
import 'package:download_external/download_external.dart';
import 'package:pdm/app/window_service.dart';
''')
        diagnostics = self.diagnostics()
        for line in range(2, 8):
            self.assertIn(f'view.dart:{line}:', diagnostics)

    def test_presentation_must_use_the_picker_provider_not_platform_io(self):
        self.desktop('features/downloads/presentation/view.dart', '''
import 'package:file_picker/file_picker.dart';
import 'package:pdm/core/app_data_dir.dart';
import '../../../core/providers/file_dialog_providers.dart';
''')
        self.desktop('core/providers/file_dialog_providers.dart', '''
import 'package:file_picker/file_picker.dart';
import '../app_data_dir.dart';
''')
        diagnostics = self.diagnostics()
        self.assertEqual(len(diagnostics.splitlines()), 2)
        self.assertIn('view.dart:2:', diagnostics)
        self.assertIn('view.dart:3:', diagnostics)

    def test_core_helpers_cannot_import_feature_state_or_adapters(self):
        self.desktop('core/services/helper.dart', '''
import '../../features/downloads/presentation/providers/state.dart';
import 'package:pdm/features/downloads/providers/download_providers.dart';
export 'package:pdm/features/settings/data/repository.dart';
''')
        diagnostics = self.diagnostics()
        for line in range(2, 5):
            self.assertIn(f'helper.dart:{line}:', diagnostics)

    def test_runtime_packages_reject_adapters_by_uri_and_manifest(self):
        self.write('packages/download_core/lib/task.dart',
                   "import '../../download_transport/lib/http.dart';")
        self.write('packages/download_scheduler/lib/scheduler.dart', '''
export 'package:download_storage/download_storage.dart';
import 'package:download_transport/download_transport.dart' as http;
''')
        self.write('packages/download_core/pubspec.yaml', '''name: download_core
dependencies:
  download_transport: any
''')
        self.write('packages/download_scheduler/pubspec.yaml', '''name: download_scheduler
dependencies: {download_storage: any, download_transport: any}
''')
        diagnostics = self.diagnostics()
        for location in ('task.dart:1:', 'scheduler.dart:2:', 'scheduler.dart:3:',
                         'download_core/pubspec.yaml:3:', 'download_scheduler/pubspec.yaml:2:'):
            self.assertIn(location, diagnostics)
        self.assertEqual(diagnostics.count('runtime dependency on'), 3)

    def test_manifest_dependency_keys_preserve_quoting_indent_and_line_numbers(self):
        self.write('packages/download_scheduler/pubspec.yaml', '''name: download_scheduler
"dependencies" : # runtime only
  'download_transport' : any
  download_api:
    path: ../download_api
  "download_storage": any
''')
        diagnostics = self.diagnostics().splitlines()
        self.assertEqual(len(diagnostics), 2)
        for line, dependency in ((3, 'download_transport'), (6, 'download_storage')):
            self.assertTrue(any(f'pubspec.yaml:{line}:' in item and dependency in item
                                for item in diagnostics), diagnostics)

    def test_conditional_branches_and_exports_are_checked(self):
        self.desktop('features/downloads/domain/port.dart', '''
export 'port_stub.dart'
    if (dart.library.io) 'package:pdm/features/downloads/data/io.dart'
    if (custom.platform == 'dart:io') 'port_alt.dart';
import 'port_stub.dart'
    if (dart.library.io) '../data/io.dart' as platform;
''')
        diagnostics = self.diagnostics()
        self.assertEqual(len(diagnostics.splitlines()), 2)
        self.assertIn('port.dart:3:', diagnostics)
        self.assertIn('port.dart:6:', diagnostics)

    def test_di_cannot_leak_concrete_adapters_through_a_reexport(self):
        self.desktop('features/downloads/providers/bindings.dart',
                     "export 'barrel.dart';")
        self.desktop('features/downloads/providers/barrel.dart',
                     "export '../data/repo.dart';")
        self.desktop('features/downloads/presentation/view.dart',
                     "import '../providers/bindings.dart';")
        self.assertIn('view.dart:1:', self.diagnostics())

    def test_model_only_barrel_cannot_reexport_a_concrete_adapter(self):
        self.write('packages/download_external/lib/external_tool_models.dart',
                   "export 'src/external_tool_installer.dart';")
        self.desktop('features/settings/presentation/view.dart',
                     "import 'package:download_external/external_tool_models.dart';")
        self.assertIn('view.dart:1:', self.diagnostics())

    def test_comments_strings_and_parts_are_not_independent_imports(self):
        self.desktop('features/downloads/domain/entity.dart', '''
/* /* import 'dart:io'; */ export 'dart:io'; */
// import 'dart:io';
part '../data/entity.g.dart';
const fixture = r"export 'dart:io';";
const notes = """import 'dart:io';""";
const interpolated = "${'text'} import 'dart:io';";
''')
        self.desktop('features/downloads/data/entity.g.dart',
                     "part of '../domain/entity.dart';\n")
        self.assertEqual(self.diagnostics(), '')

    def test_part_of_uri_cannot_reclassify_the_owning_library(self):
        self.desktop('features/downloads/domain/entity.dart', '''
import 'dart:io';
part '../data/entity.g.dart';
''')
        self.desktop('features/downloads/data/entity.g.dart',
                     "part of '../domain/entity.dart';\n")
        self.assertIn('entity.dart:2:', self.diagnostics())

    def test_valid_layered_graph_and_dev_only_adapters(self):
        self.desktop('features/downloads/domain/port.dart', '''
import 'package:download_api/download_api.dart';
import 'package:fpdart/fpdart.dart';
import '../../../core/models/shared.dart';
''')
        self.desktop('features/downloads/data/repo.dart', '''
import 'dart:io';
import '../domain/port.dart';
import 'package:pdm_engine/pdm_engine.dart';
''')
        self.desktop('features/downloads/providers/bindings.dart', '''
import '../domain/port.dart';
import '../data/repo.dart';
''')
        self.desktop('features/downloads/presentation/view.dart', '''
import '../providers/bindings.dart';
import '../domain/port.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:download_external/external_tool_models.dart';
import 'package:pdm/core/services/window_api.dart';
import 'package:pdm/shared/widgets/file_thumbnail.dart';
''')
        self.desktop('shared/widgets/file_thumbnail.dart', "import 'dart:io' show File;")
        self.desktop('app/providers/app_bindings.dart', '''
import 'package:pdm_engine/pdm_engine.dart';
import '../../features/downloads/data/repo.dart';
import '../../features/settings/providers/bindings.dart';
''')
        self.write('packages/download_core/lib/task.dart',
                   "import 'package:download_api/download_api.dart';")
        self.write('packages/download_core/pubspec.yaml', '''name: download_core
dependencies:
  download_api: any
dev_dependencies:
  download_transport: any
''')
        self.write('packages/download_scheduler/pubspec.yaml', '''name: download_scheduler
dependencies:
  download_core:
    path: ../download_core
  # download_transport: any
# Test adapters are not runtime edges.
dev_dependencies: {download_storage: any, download_transport: any}
''')
        self.write('packages/download_scheduler/test/file_fixture.dart',
                   "import 'package:download_storage/download_storage.dart';")
        self.assertEqual(self.diagnostics(), '')


if __name__ == '__main__':
    unittest.main()
