export enum AppErrorCode {
  PERMISSION_DENIED = 'PERMISSION_DENIED',
  DEVICE_BUSY = 'DEVICE_BUSY',
  AUDIO_UNAVAILABLE = 'AUDIO_UNAVAILABLE',
  STORAGE_FULL = 'STORAGE_FULL',
  FILE_IO = 'FILE_IO',
  FILE_CORRUPT = 'FILE_CORRUPT',
  UNSUPPORTED_FORMAT = 'UNSUPPORTED_FORMAT',
  DATABASE = 'DATABASE',
  PLAYBACK = 'PLAYBACK',
  INVALID_INPUT = 'INVALID_INPUT',
  CANCELLED = 'CANCELLED',
  UNKNOWN = 'UNKNOWN'
}

export interface AppError {
  code: AppErrorCode;
  message: string;
  operation: string;
  recoverable: boolean;
  causeCode?: number;
}

export class OperationResult<T> {
  ok: boolean;
  value?: T;
  error?: AppError;

  constructor(ok: boolean, value?: T, error?: AppError) {
    this.ok = ok;
    this.value = value;
    this.error = error;
  }
}

export function success<T>(value: T): OperationResult<T> {
  return new OperationResult<T>(true, value);
}

export function failure<T>(error: AppError): OperationResult<T> {
  return new OperationResult<T>(false, undefined, error);
}
