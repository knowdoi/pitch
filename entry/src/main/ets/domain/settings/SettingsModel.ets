import { ThemeMode, UserSettings } from '../../services/contracts/SettingsPort';

export const SETTINGS_SCHEMA_VERSION: number = 1;
export const DEFAULT_SELECTED_KEY: string = 'C4';
export const MIN_RECEIVE_THRESHOLD: number = 0;
export const MAX_RECEIVE_THRESHOLD: number = 100;

export enum SettingsDecodeKind {
  VALID = 'VALID',
  MIGRATED = 'MIGRATED',
  REPAIRED = 'REPAIRED',
  DEFAULTED = 'DEFAULTED',
  FUTURE_VERSION = 'FUTURE_VERSION'
}

export interface DecodedUserSettings {
  settings: UserSettings;
  kind: SettingsDecodeKind;
  shouldRewrite: boolean;
}

export function createDefaultUserSettings(): UserSettings {
  return {
    schemaVersion: SETTINGS_SCHEMA_VERSION,
    showWaveform: true,
    showLivePitch: true,
    showScientificNoteName: true,
    showJianpu: false,
    showPiano: false,
    verticalLock: false,
    pianoOnLeft: true,
    receiveThreshold: 0,
    selectedKey: DEFAULT_SELECTED_KEY,
    themeMode: ThemeMode.SYSTEM
  };
}

export function cloneUserSettings(source: UserSettings): UserSettings {
  return {
    schemaVersion: source.schemaVersion,
    showWaveform: source.showWaveform,
    showLivePitch: source.showLivePitch,
    showScientificNoteName: source.showScientificNoteName,
    showJianpu: source.showJianpu,
    showPiano: source.showPiano,
    verticalLock: source.verticalLock,
    pianoOnLeft: source.pianoOnLeft,
    receiveThreshold: source.receiveThreshold,
    selectedKey: source.selectedKey,
    themeMode: source.themeMode
  };
}

export function isValidSelectedKey(value: string): boolean {
  return /^(A|A#|B|C|C#|D|D#|E|F|F#|G|G#)[0-8]$/.test(value);
}

export function isValidThemeMode(value: string): boolean {
  return value === ThemeMode.SYSTEM || value === ThemeMode.LIGHT || value === ThemeMode.DARK;
}

export function isValidUserSettings(settings: UserSettings): boolean {
  return settings.schemaVersion === SETTINGS_SCHEMA_VERSION &&
    typeof settings.showWaveform === 'boolean' && typeof settings.showLivePitch === 'boolean' &&
    typeof settings.showScientificNoteName === 'boolean' && typeof settings.showJianpu === 'boolean' &&
    typeof settings.showPiano === 'boolean' && typeof settings.verticalLock === 'boolean' &&
    typeof settings.pianoOnLeft === 'boolean' && Number.isFinite(settings.receiveThreshold) &&
    settings.receiveThreshold >= MIN_RECEIVE_THRESHOLD &&
    settings.receiveThreshold <= MAX_RECEIVE_THRESHOLD &&
    isValidSelectedKey(settings.selectedKey) &&
    isValidThemeMode(settings.themeMode);
}

function isRecord(value: Object): boolean {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function readBoolean(record: Record<string, Object>, key: string, fallback: boolean): boolean {
  const value: Object = record[key];
  return typeof value === 'boolean' ? value as boolean : fallback;
}

function readNumber(record: Record<string, Object>, key: string, fallback: number): number {
  const value: Object = record[key];
  return typeof value === 'number' && Number.isFinite(value as number) ? value as number : fallback;
}

function readString(record: Record<string, Object>, key: string, fallback: string): string {
  const value: Object = record[key];
  return typeof value === 'string' ? value as string : fallback;
}

function strictCurrentRecord(record: Record<string, Object>): boolean {
  return record['schemaVersion'] === SETTINGS_SCHEMA_VERSION &&
    typeof record['showWaveform'] === 'boolean' && typeof record['showLivePitch'] === 'boolean' &&
    typeof record['showScientificNoteName'] === 'boolean' && typeof record['showJianpu'] === 'boolean' &&
    typeof record['showPiano'] === 'boolean' && typeof record['verticalLock'] === 'boolean' &&
    typeof record['pianoOnLeft'] === 'boolean' && typeof record['receiveThreshold'] === 'number' &&
    Number.isFinite(record['receiveThreshold'] as number) &&
    (record['receiveThreshold'] as number) >= MIN_RECEIVE_THRESHOLD &&
    (record['receiveThreshold'] as number) <= MAX_RECEIVE_THRESHOLD &&
    typeof record['selectedKey'] === 'string' && isValidSelectedKey(record['selectedKey'] as string) &&
    typeof record['themeMode'] === 'string' && isValidThemeMode(record['themeMode'] as string);
}

function readThemeMode(record: Record<string, Object>, fallback: ThemeMode): ThemeMode {
  const value: Object = record['themeMode'];
  if (typeof value !== 'string' || !isValidThemeMode(value as string)) {
    return fallback;
  }
  return value as ThemeMode;
}

function currentSettingsFromRecord(record: Record<string, Object>): UserSettings {
  const defaults: UserSettings = createDefaultUserSettings();
  const threshold: number = readNumber(record, 'receiveThreshold', defaults.receiveThreshold);
  const selectedKey: string = readString(record, 'selectedKey', defaults.selectedKey);
  return {
    schemaVersion: SETTINGS_SCHEMA_VERSION,
    showWaveform: readBoolean(record, 'showWaveform', defaults.showWaveform),
    showLivePitch: readBoolean(record, 'showLivePitch', defaults.showLivePitch),
    showScientificNoteName: readBoolean(record, 'showScientificNoteName', defaults.showScientificNoteName),
    showJianpu: readBoolean(record, 'showJianpu', defaults.showJianpu),
    showPiano: readBoolean(record, 'showPiano', defaults.showPiano),
    verticalLock: readBoolean(record, 'verticalLock', defaults.verticalLock),
    pianoOnLeft: readBoolean(record, 'pianoOnLeft', defaults.pianoOnLeft),
    receiveThreshold: threshold >= MIN_RECEIVE_THRESHOLD && threshold <= MAX_RECEIVE_THRESHOLD ?
      threshold : defaults.receiveThreshold,
    selectedKey: isValidSelectedKey(selectedKey) ? selectedKey : defaults.selectedKey,
    themeMode: readThemeMode(record, defaults.themeMode)
  };
}

function migrateLegacySettings(record: Record<string, Object>): UserSettings {
  const defaults: UserSettings = createDefaultUserSettings();
  const threshold: number = readNumber(record, 'threshold',
    readNumber(record, 'receiveThreshold', defaults.receiveThreshold));
  const selectedKey: string = readString(record, 'key',
    readString(record, 'selectedKey', defaults.selectedKey));
  return {
    schemaVersion: SETTINGS_SCHEMA_VERSION,
    showWaveform: readBoolean(record, 'showWaveform', defaults.showWaveform),
    showLivePitch: readBoolean(record, 'showPitchLine',
      readBoolean(record, 'showLivePitch', defaults.showLivePitch)),
    showScientificNoteName: readBoolean(record, 'showNoteName',
      readBoolean(record, 'showScientificNoteName', defaults.showScientificNoteName)),
    showJianpu: readBoolean(record, 'showJianpu', defaults.showJianpu),
    showPiano: readBoolean(record, 'showPiano', defaults.showPiano),
    verticalLock: readBoolean(record, 'verticalLock', defaults.verticalLock),
    pianoOnLeft: readBoolean(record, 'pianoLeft',
      readBoolean(record, 'pianoOnLeft', defaults.pianoOnLeft)),
    receiveThreshold: threshold >= MIN_RECEIVE_THRESHOLD && threshold <= MAX_RECEIVE_THRESHOLD ?
      threshold : defaults.receiveThreshold,
    selectedKey: isValidSelectedKey(selectedKey) ? selectedKey : defaults.selectedKey,
    themeMode: readThemeMode(record, defaults.themeMode)
  };
}

export function decodeUserSettingsJson(jsonText: string): DecodedUserSettings {
  if (jsonText.trim().length === 0) {
    return {
      settings: createDefaultUserSettings(),
      kind: SettingsDecodeKind.DEFAULTED,
      shouldRewrite: true
    };
  }
  let parsed: Object;
  try {
    parsed = JSON.parse(jsonText) as Object;
  } catch (_error) {
    return {
      settings: createDefaultUserSettings(),
      kind: SettingsDecodeKind.DEFAULTED,
      shouldRewrite: true
    };
  }
  if (!isRecord(parsed)) {
    return {
      settings: createDefaultUserSettings(),
      kind: SettingsDecodeKind.DEFAULTED,
      shouldRewrite: true
    };
  }
  const record: Record<string, Object> = parsed as Record<string, Object>;
  const versionValue: Object = record['schemaVersion'];
  if (typeof versionValue === 'number' && Number.isInteger(versionValue as number) &&
    (versionValue as number) > SETTINGS_SCHEMA_VERSION) {
    return {
      settings: createDefaultUserSettings(),
      kind: SettingsDecodeKind.FUTURE_VERSION,
      shouldRewrite: false
    };
  }
  if (versionValue === SETTINGS_SCHEMA_VERSION) {
    const normalized: UserSettings = currentSettingsFromRecord(record);
    const valid: boolean = strictCurrentRecord(record);
    return {
      settings: normalized,
      kind: valid ? SettingsDecodeKind.VALID : SettingsDecodeKind.REPAIRED,
      shouldRewrite: !valid
    };
  }
  if (versionValue === 0 || versionValue === undefined) {
    return {
      settings: migrateLegacySettings(record),
      kind: SettingsDecodeKind.MIGRATED,
      shouldRewrite: true
    };
  }
  return {
    settings: createDefaultUserSettings(),
    kind: SettingsDecodeKind.DEFAULTED,
    shouldRewrite: true
  };
}

export function encodeUserSettingsJson(settings: UserSettings): string | undefined {
  if (!isValidUserSettings(settings)) {
    return undefined;
  }
  return JSON.stringify(settings);
}
