import { describe, expect, it } from '@ohos/hypium';
import { AppErrorCode } from '../main/ets/domain/common/OperationResult';
import {
  evaluateStorageCapacity,
  isStorageCapacityError
} from '../main/ets/services/files/StorageCapacityGuard';

class ErrorCodeFixture {
  code: number;

  constructor(code: number) {
    this.code = code;
  }
}

export default function storageCapacityTest() {
  describe('Storage capacity policy', () => {
    it('accepts exact capacity and rejects a one-byte deficit', 0, () => {
      const exact = evaluateStorageCapacity(30, 10, 20, 'test', 'full');
      expect(exact.ok).assertTrue();
      expect(exact.value?.freeBytes).assertEqual(30);

      const deficit = evaluateStorageCapacity(29, 10, 20, 'test', 'full');
      expect(deficit.ok).assertFalse();
      expect(deficit.error?.code).assertEqual(AppErrorCode.STORAGE_FULL);
    });

    it('rejects invalid or overflowing capacity inputs', 0, () => {
      expect(evaluateStorageCapacity(-1, 0, 0, 'test', 'full').error?.code)
        .assertEqual(AppErrorCode.INVALID_INPUT);
      expect(evaluateStorageCapacity(Number.MAX_SAFE_INTEGER, Number.MAX_SAFE_INTEGER, 1,
        'test', 'full').error?.code).assertEqual(AppErrorCode.INVALID_INPUT);
    });

    it('classifies platform no-space, file-too-large, quota, and RDB-full errors', 0, () => {
      expect(isStorageCapacityError(new ErrorCodeFixture(13900024))).assertTrue();
      expect(isStorageCapacityError(new ErrorCodeFixture(13900025))).assertTrue();
      expect(isStorageCapacityError(new ErrorCodeFixture(13900041))).assertTrue();
      expect(isStorageCapacityError(new ErrorCodeFixture(14800029))).assertTrue();
      expect(isStorageCapacityError(new ErrorCodeFixture(13900012))).assertFalse();
    });
  });
}
