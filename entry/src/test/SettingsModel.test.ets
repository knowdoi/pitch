import { describe, expect, it } from '@ohos/hypium';
import {
  createDefaultUserSettings,
  decodeUserSettingsJson,
  encodeUserSettingsJson,
  isValidUserSettings,
  SETTINGS_SCHEMA_VERSION,
  SettingsDecodeKind
} from '../main/ets/domain/settings/SettingsModel';
import { ThemeMode, UserSettings } from '../main/ets/services/contracts/SettingsPort';

export default function settingsModelTest() {
  describe('SettingsModel', () => {
    it('uses the confirmed offline defaults', 0, () => {
      const settings: UserSettings = createDefaultUserSettings();
      expect(settings.schemaVersion).assertEqual(SETTINGS_SCHEMA_VERSION);
      expect(settings.showWaveform).assertTrue();
      expect(settings.showLivePitch).assertTrue();
      expect(settings.showScientificNoteName).assertTrue();
      expect(settings.showJianpu).assertFalse();
      expect(settings.showPiano).assertFalse();
      expect(settings.verticalLock).assertFalse();
      expect(settings.pianoOnLeft).assertTrue();
      expect(settings.receiveThreshold).assertEqual(0);
      expect(settings.selectedKey).assertEqual('C4');
      expect(settings.themeMode).assertEqual(ThemeMode.SYSTEM);
    });

    it('round trips a valid current snapshot', 0, () => {
      const settings: UserSettings = createDefaultUserSettings();
      settings.showPiano = true;
      settings.receiveThreshold = 24.5;
      settings.selectedKey = 'F#4';
      settings.themeMode = ThemeMode.DARK;
      const encoded: string | undefined = encodeUserSettingsJson(settings);
      expect(encoded === undefined).assertFalse();
      const decoded = decodeUserSettingsJson(encoded === undefined ? '' : encoded);
      expect(decoded.kind).assertEqual(SettingsDecodeKind.VALID);
      expect(decoded.shouldRewrite).assertFalse();
      expect(decoded.settings.showPiano).assertTrue();
      expect(decoded.settings.receiveThreshold).assertEqual(24.5);
      expect(decoded.settings.selectedKey).assertEqual('F#4');
      expect(decoded.settings.themeMode).assertEqual(ThemeMode.DARK);
    });

    it('repairs a snapshot without a theme by following the system', 0, () => {
      const decoded = decodeUserSettingsJson('{"schemaVersion":1,"showWaveform":true,' +
        '"showLivePitch":true,"showScientificNoteName":true,"showJianpu":false,' +
        '"showPiano":false,"verticalLock":false,"pianoOnLeft":true,' +
        '"receiveThreshold":10,"selectedKey":"C4"}');
      expect(decoded.kind).assertEqual(SettingsDecodeKind.REPAIRED);
      expect(decoded.shouldRewrite).assertTrue();
      expect(decoded.settings.themeMode).assertEqual(ThemeMode.SYSTEM);
      expect(decoded.settings.receiveThreshold).assertEqual(10);
    });

    it('falls back to following the system for an unknown theme value', 0, () => {
      const decoded = decodeUserSettingsJson('{"schemaVersion":1,"showWaveform":true,' +
        '"showLivePitch":true,"showScientificNoteName":true,"showJianpu":false,' +
        '"showPiano":false,"verticalLock":false,"pianoOnLeft":true,' +
        '"receiveThreshold":10,"selectedKey":"C4","themeMode":"sepia"}');
      expect(decoded.kind).assertEqual(SettingsDecodeKind.REPAIRED);
      expect(decoded.settings.themeMode).assertEqual(ThemeMode.SYSTEM);
    });

    it('repairs invalid current fields without rejecting all settings', 0, () => {
      const decoded = decodeUserSettingsJson('{"schemaVersion":1,"showWaveform":false,' +
        '"showLivePitch":true,"showScientificNoteName":true,"showJianpu":false,' +
        '"showPiano":true,"verticalLock":false,"pianoOnLeft":true,' +
        '"receiveThreshold":999,"selectedKey":"unsafe"}');
      expect(decoded.kind).assertEqual(SettingsDecodeKind.REPAIRED);
      expect(decoded.shouldRewrite).assertTrue();
      expect(decoded.settings.showWaveform).assertFalse();
      expect(decoded.settings.showPiano).assertTrue();
      expect(decoded.settings.receiveThreshold).assertEqual(0);
      expect(decoded.settings.selectedKey).assertEqual('C4');
    });

    it('migrates the legacy aliases to schema v1', 0, () => {
      const decoded = decodeUserSettingsJson('{"schemaVersion":0,"showWaveform":false,' +
        '"showPitchLine":false,"showNoteName":false,"showPiano":true,' +
        '"pianoLeft":false,"threshold":30,"key":"D4"}');
      expect(decoded.kind).assertEqual(SettingsDecodeKind.MIGRATED);
      expect(decoded.settings.schemaVersion).assertEqual(SETTINGS_SCHEMA_VERSION);
      expect(decoded.settings.showWaveform).assertFalse();
      expect(decoded.settings.showLivePitch).assertFalse();
      expect(decoded.settings.showScientificNoteName).assertFalse();
      expect(decoded.settings.showPiano).assertTrue();
      expect(decoded.settings.pianoOnLeft).assertFalse();
      expect(decoded.settings.receiveThreshold).assertEqual(30);
      expect(decoded.settings.selectedKey).assertEqual('D4');
    });

    it('does not overwrite a snapshot from a newer schema', 0, () => {
      const decoded = decodeUserSettingsJson('{"schemaVersion":99,"showWaveform":false}');
      expect(decoded.kind).assertEqual(SettingsDecodeKind.FUTURE_VERSION);
      expect(decoded.shouldRewrite).assertFalse();
      expect(decoded.settings.showWaveform).assertTrue();
    });

    it('rejects invalid snapshots before persistence', 0, () => {
      const settings: UserSettings = createDefaultUserSettings();
      settings.receiveThreshold = -1;
      expect(isValidUserSettings(settings)).assertFalse();
      expect(encodeUserSettingsJson(settings) === undefined).assertTrue();
    });
  });
}
