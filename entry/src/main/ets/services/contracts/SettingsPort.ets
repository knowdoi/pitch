import { OperationResult } from '../../domain/common/OperationResult';

export interface UserSettings {
  schemaVersion: number;
  showWaveform: boolean;
  showLivePitch: boolean;
  showScientificNoteName: boolean;
  showJianpu: boolean;
  showPiano: boolean;
  verticalLock: boolean;
  pianoOnLeft: boolean;
  receiveThreshold: number;
  selectedKey: string;
}

export interface SettingsPort {
  read(): Promise<OperationResult<UserSettings>>;
  write(settings: UserSettings): Promise<OperationResult<void>>;
  restoreDefaults(): Promise<OperationResult<UserSettings>>;
  replaceAtomically(settings: UserSettings): Promise<OperationResult<void>>;
}
