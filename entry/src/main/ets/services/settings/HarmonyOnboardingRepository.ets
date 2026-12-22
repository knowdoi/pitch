import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';

const ONBOARDING_STORE_NAME: string = 'app_onboarding';
const NOTICE_VERSION_KEY: string = 'notice_version';
const CURRENT_NOTICE_VERSION: number = 1;

/** Persists only whether the current local-use and privacy notice has been acknowledged. */
export class HarmonyOnboardingRepository {
  private readonly context: common.Context;
  private store?: preferences.Preferences;

  constructor(context: common.Context) {
    this.context = context;
  }

  async hasSeenCurrentNotice(): Promise<OperationResult<boolean>> {
    try {
      const store: preferences.Preferences = await this.ensureStore();
      const value: preferences.ValueType = await store.get(NOTICE_VERSION_KEY, 0);
      return success<boolean>(typeof value === 'number' && value >= CURRENT_NOTICE_VERSION);
    } catch (err) {
      return failure<boolean>(this.fromException('readOnboarding', '无法读取本地说明状态', err));
    }
  }

  async markCurrentNoticeSeen(): Promise<OperationResult<void>> {
    try {
      const store: preferences.Preferences = await this.ensureStore();
      await store.put(NOTICE_VERSION_KEY, CURRENT_NOTICE_VERSION);
      await store.flush();
      return success<void>(undefined);
    } catch (err) {
      return failure<void>(this.fromException('writeOnboarding', '无法保存本地说明状态', err));
    }
  }

  private async ensureStore(): Promise<preferences.Preferences> {
    if (this.store !== undefined) {
      return this.store;
    }
    this.store = await preferences.getPreferences(this.context, ONBOARDING_STORE_NAME);
    return this.store;
  }

  private fromException(operation: string, message: string, err: Object): AppError {
    const businessError: BusinessError = err as BusinessError;
    const error: AppError = {
      code: AppErrorCode.FILE_IO,
      operation: operation,
      message: message,
      recoverable: true
    };
    if (businessError.code !== undefined) {
      error.causeCode = businessError.code;
    }
    return error;
  }
}
