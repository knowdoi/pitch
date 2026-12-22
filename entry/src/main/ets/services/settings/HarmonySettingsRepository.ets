import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import {
  createDefaultUserSettings,
  decodeUserSettingsJson,
  DecodedUserSettings,
  encodeUserSettingsJson
} from '../../domain/settings/SettingsModel';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';
import { SettingsPort, UserSettings } from '../contracts/SettingsPort';

const SETTINGS_STORE_NAME: string = 'user_settings';
const SETTINGS_JSON_KEY: string = 'settings_json';

/** Stores the complete settings snapshot under one key for replace/rollback semantics. */
export class HarmonySettingsRepository implements SettingsPort {
  private readonly context: common.Context;
  private store?: preferences.Preferences;

  constructor(context: common.Context) {
    this.context = context;
  }

  async read(): Promise<OperationResult<UserSettings>> {
    try {
      const store: preferences.Preferences = await this.ensureStore();
      const value: preferences.ValueType = await store.get(SETTINGS_JSON_KEY, '');
      const raw: string = typeof value === 'string' ? value as string : '';
      const decoded: DecodedUserSettings = decodeUserSettingsJson(raw);
      if (decoded.shouldRewrite) {
        // Reading settings must remain available even when a best-effort repair
        // cannot be flushed. The caller receives a valid in-memory snapshot.
        await this.replaceAtomically(decoded.settings);
      }
      return success<UserSettings>(decoded.settings);
    } catch (err) {
      return failure<UserSettings>(this.fromException('read', '无法读取本地设置', err));
    }
  }

  write(settings: UserSettings): Promise<OperationResult<void>> {
    return this.replaceAtomically(settings);
  }

  async restoreDefaults(): Promise<OperationResult<UserSettings>> {
    const defaults: UserSettings = createDefaultUserSettings();
    const replaced = await this.replaceAtomically(defaults);
    if (!replaced.ok) {
      return failure<UserSettings>(replaced.error === undefined ?
        this.error(AppErrorCode.FILE_IO, 'restoreDefaults', '无法恢复默认设置') : replaced.error);
    }
    return success<UserSettings>(defaults);
  }

  async replaceAtomically(settings: UserSettings): Promise<OperationResult<void>> {
    const encoded: string | undefined = encodeUserSettingsJson(settings);
    if (encoded === undefined) {
      return failure<void>(this.error(AppErrorCode.INVALID_INPUT, 'replaceAtomically',
        '设置包含无效值'));
    }
    let store: preferences.Preferences;
    let previousExists: boolean = false;
    let previousValue: preferences.ValueType = '';
    try {
      store = await this.ensureStore();
      previousExists = await store.has(SETTINGS_JSON_KEY);
      if (previousExists) {
        previousValue = await store.get(SETTINGS_JSON_KEY, '');
      }
      await store.put(SETTINGS_JSON_KEY, encoded);
      await store.flush();
      return success<void>(undefined);
    } catch (err) {
      if (this.store !== undefined) {
        try {
          if (previousExists) {
            await this.store.put(SETTINGS_JSON_KEY, previousValue);
          } else {
            await this.store.delete(SETTINGS_JSON_KEY);
          }
          await this.store.flush();
        } catch (_rollbackError) {
        }
      }
      return failure<void>(this.fromException('replaceAtomically', '无法保存本地设置', err));
    }
  }

  private async ensureStore(): Promise<preferences.Preferences> {
    if (this.store !== undefined) {
      return this.store;
    }
    this.store = await preferences.getPreferences(this.context, SETTINGS_STORE_NAME);
    return this.store;
  }

  private fromException(operation: string, message: string, err: Object): AppError {
    const businessError: BusinessError = err as BusinessError;
    return this.error(AppErrorCode.FILE_IO, operation, message, businessError.code);
  }

  private error(code: AppErrorCode, operation: string, message: string,
    causeCode?: number): AppError {
    const result: AppError = {
      code: code,
      operation: operation,
      message: message,
      recoverable: true
    };
    if (causeCode !== undefined) {
      result.causeCode = causeCode;
    }
    return result;
  }
}
