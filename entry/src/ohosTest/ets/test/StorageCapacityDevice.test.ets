import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { abilityDelegatorRegistry } from '@kit.TestKit';
import { afterAll, beforeAll, describe, expect, it } from '@ohos/hypium';
import { AppErrorCode } from '../../../main/ets/domain/common/OperationResult';
import { encodeUtf8 } from '../../../main/ets/services/archive/RecordingSidecarFormat';
import { ensureDirectory } from '../../../main/ets/services/files/FileSystemSupport';
import { StorageCapacityGuard } from '../../../main/ets/services/files/StorageCapacityGuard';

function pathExists(path: string): boolean {
  try {
    return fileIo.accessSync(path);
  } catch (_error) {
    return false;
  }
}

function writeText(path: string, value: string): void {
  const bytes: Uint8Array = encodeUtf8(value);
  const file: fileIo.File = fileIo.openSync(path,
    fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
  try {
    fileIo.writeSync(file.fd, bytes.buffer, { length: bytes.byteLength });
    fileIo.fsyncSync(file.fd);
  } finally {
    fileIo.closeSync(file);
  }
}

export default function storageCapacityDeviceTest() {
  describe('Storage capacity device integration', () => {
    let root: string = '';
    let sentinelPath: string = '';

    beforeAll(() => {
      const context: common.Context = abilityDelegatorRegistry.getAbilityDelegator().getAppContext();
      root = context.filesDir + '/ohos-test/storage-capacity-v1';
      ensureDirectory(root);
      sentinelPath = root + '/preserve.txt';
      writeText(sentinelPath, 'preserve');
    });

    afterAll(() => {
      if (pathExists(sentinelPath)) {
        fileIo.unlinkSync(sentinelPath);
      }
      if (pathExists(root)) {
        fileIo.rmdirSync(root);
      }
    });

    it('reads real free space for the application filesystem', 0, () => {
      const result = new StorageCapacityGuard(root).check(0, 0, 'probe', 'full');
      expect(result.ok).assertTrue();
      expect((result.value?.freeBytes ?? 0) > 0).assertTrue();
    });

    it('returns STORAGE_FULL before mutation under an injected low-space condition', 0, () => {
      const guard = new StorageCapacityGuard(root, (_path: string): number => 1024);
      const result = guard.check(4096, 1024, 'commit', '存储空间不足');
      expect(result.ok).assertFalse();
      expect(result.error?.code).assertEqual(AppErrorCode.STORAGE_FULL);
      expect(pathExists(sentinelPath)).assertTrue();
      expect(fileIo.readTextSync(sentinelPath)).assertEqual('preserve');
    });
  });
}
