import 'package:pdm/features/settings/data/settings_json_codec.dart';
import 'package:pdm/features/settings/domain/settings_repository.dart';

bool importSettings(SettingsRepository repository, String text) {
  final imported = SettingsJsonCodec.decodeImport(text);
  if (imported == null) return false;
  repository.saveSettings(
    imported.settings,
    recentDirectories: imported.recentDirectories,
  );
  return true;
}
