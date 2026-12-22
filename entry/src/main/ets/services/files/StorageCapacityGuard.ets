import { statfs } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';

const MEBIBYTE: number = 1024 * 1024;

export const RECORDING_START_MIN_FREE_BYTES: number = 64 * MEBIBYTE;
export const RECORDING_RUNTIME_MIN_FREE_BYTES: number = 32 * MEBIBYTE;
export const ARCHIVE_COMMIT_RESERVE_BYTES: number = 16 * MEBIBYTE;

export type FreeSizeReader = (path: string) => number;

export interface StorageCapacitySnapshot {
  freeBytes: number;
  requiredBytes: number;
  reserveBytes: number;
}

function capacityError(code: AppErrorCode, operation: string, message: string,
  causeCode?: number): AppError {
  const error: AppError = { code: code, operation: operation, message: message, recoverable: true };
  if (causeCode !== undefined) {
    error.causeCode = causeCode;
  }
  return error;
}

export function isStorageCapacityError(error: Object): boolean {
  const businessError: BusinessError = error as BusinessError;
  return businessError.code === 13900024 || businessError.code === 13900025 ||
    businessError.code === 13900041 || businessError.code === 14800029;
}

export function storageCapacityErrorFromException(error: Object, operation: string,
  message: string): AppError | undefined {
  if (!isStorageCapacityError(error)) {
    return undefined;
  }
  const businessError: BusinessError = error as BusinessError;
  return capacityError(AppErrorCode.STORAGE_FULL, operation, message, businessError.code);
}

export function evaluateStorageCapacity(freeBytes: number, requiredBytes: number,
  reserveBytes: number, operation: string, message: string): OperationResult<StorageCapacitySnapshot> {
  if (!Number.isSafeInteger(freeBytes) || freeBytes < 0 ||
    !Number.isSafeInteger(requiredBytes) || requiredBytes < 0 ||
    !Number.isSafeInteger(reserveBytes) || reserveBytes < 0 ||
    !Number.isSafeInteger(requiredBytes + reserveBytes)) {
    return failure<StorageCapacitySnapshot>(capacityError(
      AppErrorCode.INVALID_INPUT, operation, '存储容量检查参数无效'));
  }
  const snapshot: StorageCapacitySnapshot = {
    freeBytes: freeBytes,
    requiredBytes: requiredBytes,
    reserveBytes: reserveBytes
  };
  if (freeBytes < requiredBytes + reserveBytes) {
    return failure<StorageCapacitySnapshot>(capacityError(AppErrorCode.STORAGE_FULL, operation, message));
  }
  return success<StorageCapacitySnapshot>(snapshot);
}

/** Synchronous guard used directly before or during filesystem mutations. */
export class StorageCapacityGuard {
  private readonly rootPath: string;
  private readonly reader: FreeSizeReader;

  constructor(rootPath: string,
    reader: FreeSizeReader = (path: string): number => statfs.getFreeSizeSync(path)) {
    this.rootPath = rootPath;
    this.reader = reader;
  }

  check(requiredBytes: number, reserveBytes: number,
    operation: string, message: string): OperationResult<StorageCapacitySnapshot> {
    let freeBytes: number;
    try {
      freeBytes = this.reader(this.rootPath);
    } catch (error) {
      const businessError: BusinessError = error as BusinessError;
      return failure<StorageCapacitySnapshot>(capacityError(AppErrorCode.FILE_IO, operation,
        '无法读取可用存储空间', businessError.code));
    }
    return evaluateStorageCapacity(freeBytes, requiredBytes, reserveBytes, operation, message);
  }
}
