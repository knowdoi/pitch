import { fileIo } from '@kit.CoreFileKit';
import { ArchiveManifest, ArchiveState } from '../../domain/archive/ArchiveModel';
import { validateArchiveManifest } from '../../domain/archive/ArchiveValidation';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';
import { encodeUtf8 } from './RecordingSidecarFormat';
import { ensureDirectory } from '../files/FileSystemSupport';

const MANIFEST_FILE_NAME: string = 'manifest.json';

export interface RenamedArchive {
  manifest: ArchiveManifest;
  manifestPath: string;
  relativeDirectory: string;
}

export interface TrashedArchive {
  manifest: ArchiveManifest;
  originalDirectory: string;
  trashDirectory: string;
  trashRelativeDirectory: string;
  movedAtEpochMs: number;
}

interface TrashDestination {
  directory: string;
  name: string;
}

function managementError(code: AppErrorCode, operation: string, message: string): AppError {
  return {
    code: code,
    operation: operation,
    message: message,
    recoverable: true
  };
}

export function isArchiveUuid(value: string): boolean {
  return /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-[89aAbB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$/.test(value);
}

function copyManifest(source: ArchiveManifest, title: string, state: ArchiveState,
  updatedAtEpochMs: number): ArchiveManifest {
  const copied: ArchiveManifest = {
    schemaVersion: source.schemaVersion,
    id: source.id,
    title: title,
    createdAtEpochMs: source.createdAtEpochMs,
    updatedAtEpochMs: updatedAtEpochMs,
    state: state,
    sourceMode: source.sourceMode,
    sampleRateHz: source.sampleRateHz,
    channelCount: source.channelCount,
    bitDepth: source.bitDepth,
    sampleCount: source.sampleCount,
    durationMs: source.durationMs,
    audioRelativePath: source.audioRelativePath,
    pitchRelativePath: source.pitchRelativePath,
    waveformRelativePath: source.waveformRelativePath,
    audioByteLength: source.audioByteLength,
    pitchComplete: source.pitchComplete
  };
  if (source.audioSha256 !== undefined) {
    copied.audioSha256 = source.audioSha256;
  }
  if (source.scoreId !== undefined) {
    copied.scoreId = source.scoreId;
  }
  return copied;
}

export function buildRenamedManifest(current: ArchiveManifest, title: string,
  updatedAtEpochMs: number): OperationResult<ArchiveManifest> {
  const currentValidation = validateArchiveManifest(current);
  const normalizedTitle: string = title.trim();
  if (!currentValidation.valid || current.state !== ArchiveState.READY ||
    normalizedTitle.length === 0 || normalizedTitle.length > 200 ||
    !Number.isSafeInteger(updatedAtEpochMs) || updatedAtEpochMs < current.updatedAtEpochMs) {
    return failure<ArchiveManifest>(managementError(AppErrorCode.INVALID_INPUT, 'rename',
      '存档标题、时间或原始清单无效'));
  }
  const renamed: ArchiveManifest = copyManifest(current, normalizedTitle, current.state, updatedAtEpochMs);
  const validation = validateArchiveManifest(renamed);
  if (!validation.valid) {
    return failure<ArchiveManifest>(managementError(AppErrorCode.INVALID_INPUT, 'rename',
      '重命名后的存档清单无效：' + validation.reason));
  }
  return success<ArchiveManifest>(renamed);
}

export function buildDeletingManifest(current: ArchiveManifest,
  updatedAtEpochMs: number): OperationResult<ArchiveManifest> {
  const currentValidation = validateArchiveManifest(current);
  if (!currentValidation.valid ||
    (current.state !== ArchiveState.READY && current.state !== ArchiveState.DELETING) ||
    !Number.isSafeInteger(updatedAtEpochMs) ||
    updatedAtEpochMs < current.updatedAtEpochMs) {
    return failure<ArchiveManifest>(managementError(AppErrorCode.INVALID_INPUT, 'moveToTrash',
      '删除时间或原始清单无效'));
  }
  const deleting: ArchiveManifest = copyManifest(
    current, current.title, ArchiveState.DELETING, updatedAtEpochMs);
  const validation = validateArchiveManifest(deleting);
  if (!validation.valid) {
    return failure<ArchiveManifest>(managementError(AppErrorCode.INVALID_INPUT, 'moveToTrash',
      '待删除存档清单无效：' + validation.reason));
  }
  return success<ArchiveManifest>(deleting);
}

export function trashDirectoryName(archiveId: string, movedAtEpochMs: number): string | undefined {
  if (!isArchiveUuid(archiveId) || !Number.isSafeInteger(movedAtEpochMs) || movedAtEpochMs < 0) {
    return undefined;
  }
  return archiveId.toLowerCase() + '-' + movedAtEpochMs.toString();
}

/** Manifest-authoritative rename and recoverable move-to-trash operations. */
export class ArchiveManagementService {
  private readonly filesDirectory: string;

  constructor(filesDirectory: string) {
    this.filesDirectory = filesDirectory;
  }

  rename(archiveId: string, title: string,
    updatedAtEpochMs: number = Date.now()): OperationResult<RenamedArchive> {
    const loaded = this.readManifest(archiveId, 'rename');
    if (!loaded.ok || loaded.value === undefined) {
      return failure<RenamedArchive>(loaded.error === undefined ?
        managementError(AppErrorCode.FILE_IO, 'rename', '无法读取存档清单') : loaded.error);
    }
    const renamed = buildRenamedManifest(loaded.value, title, updatedAtEpochMs);
    if (!renamed.ok || renamed.value === undefined) {
      return failure<RenamedArchive>(renamed.error === undefined ?
        managementError(AppErrorCode.INVALID_INPUT, 'rename', '无法生成重命名清单') : renamed.error);
    }
    const directory: string = this.sessionDirectory(archiveId);
    const manifestPath: string = directory + '/' + MANIFEST_FILE_NAME;
    const writeResult = this.replaceManifestAtomically(manifestPath, renamed.value, updatedAtEpochMs);
    if (!writeResult.ok) {
      return failure<RenamedArchive>(writeResult.error === undefined ?
        managementError(AppErrorCode.FILE_IO, 'rename', '无法更新存档清单') : writeResult.error);
    }
    return success<RenamedArchive>({
      manifest: renamed.value,
      manifestPath: manifestPath,
      relativeDirectory: 'sessions/' + archiveId.toLowerCase()
    });
  }

  /** Call only after the RDB projection has been marked DELETING. */
  moveToTrash(archiveId: string,
    movedAtEpochMs: number = Date.now()): OperationResult<TrashedArchive> {
    const loaded = this.readManifest(archiveId, 'moveToTrash');
    if (!loaded.ok || loaded.value === undefined) {
      return failure<TrashedArchive>(loaded.error === undefined ?
        managementError(AppErrorCode.FILE_IO, 'moveToTrash', '无法读取待删除存档') : loaded.error);
    }
    const deleting = buildDeletingManifest(loaded.value, movedAtEpochMs);
    if (!deleting.ok || deleting.value === undefined) {
      return failure<TrashedArchive>(deleting.error === undefined ?
        managementError(AppErrorCode.INVALID_INPUT, 'moveToTrash', '无法生成删除状态清单') : deleting.error);
    }
    const name: string | undefined = trashDirectoryName(archiveId, movedAtEpochMs);
    if (name === undefined) {
      return failure<TrashedArchive>(managementError(AppErrorCode.INVALID_INPUT, 'moveToTrash',
        '存档 ID 或删除时间无效'));
    }

    const originalDirectory: string = this.sessionDirectory(archiveId);
    const manifestPath: string = originalDirectory + '/' + MANIFEST_FILE_NAME;
    const trashRoot: string = this.filesDirectory + '/recordings/trash';
    const destination: TrashDestination | undefined = this.availableTrashDestination(trashRoot, name);
    if (destination === undefined) {
      return failure<TrashedArchive>(managementError(AppErrorCode.FILE_IO, 'moveToTrash',
        '本地回收目录无法分配唯一存档目录'));
    }
    const writeResult = this.replaceManifestAtomically(manifestPath, deleting.value, movedAtEpochMs);
    if (!writeResult.ok) {
      return failure<TrashedArchive>(writeResult.error === undefined ?
        managementError(AppErrorCode.FILE_IO, 'moveToTrash', '无法标记存档删除状态') : writeResult.error);
    }
    try {
      ensureDirectory(trashRoot);
      fileIo.renameSync(originalDirectory, destination.directory);
      return success<TrashedArchive>({
        manifest: deleting.value,
        originalDirectory: originalDirectory,
        trashDirectory: destination.directory,
        trashRelativeDirectory: 'recordings/trash/' + destination.name,
        movedAtEpochMs: movedAtEpochMs
      });
    } catch (_error) {
      return failure<TrashedArchive>(managementError(AppErrorCode.FILE_IO, 'moveToTrash',
        '存档已标记为删除中，但移动到本地回收目录失败'));
    }
  }

  /** 永久删除：直接移除整个存档目录，不经过回收目录，无法恢复。 */
  deletePermanently(archiveId: string): OperationResult<void> {
    if (!isArchiveUuid(archiveId)) {
      return failure<void>(managementError(AppErrorCode.INVALID_INPUT, 'delete', '存档 ID 无效'));
    }
    const directory: string = this.sessionDirectory(archiveId);
    if (!this.pathExists(directory)) {
      return success<void>(undefined);
    }
    try {
      fileIo.rmdirSync(directory);
      return success<void>(undefined);
    } catch (_error) {
      return failure<void>(managementError(AppErrorCode.FILE_IO, 'delete', '无法删除存档目录'));
    }
  }

  private readManifest(archiveId: string,
    operation: string): OperationResult<ArchiveManifest> {
    if (!isArchiveUuid(archiveId)) {
      return failure<ArchiveManifest>(managementError(AppErrorCode.INVALID_INPUT, operation,
        '存档 ID 无效'));
    }
    const manifestPath: string = this.sessionDirectory(archiveId) + '/' + MANIFEST_FILE_NAME;
    let text: string;
    try {
      text = fileIo.readTextSync(manifestPath);
    } catch (_error) {
      return failure<ArchiveManifest>(managementError(AppErrorCode.FILE_IO, operation,
        '无法读取存档清单'));
    }
    try {
      const parsed: ArchiveManifest = JSON.parse(text) as ArchiveManifest;
      const validation = validateArchiveManifest(parsed);
      if (!validation.valid || parsed.id.toLowerCase() !== archiveId.toLowerCase()) {
        return failure<ArchiveManifest>(managementError(AppErrorCode.FILE_CORRUPT, operation,
          '存档清单损坏或 ID 不匹配'));
      }
      return success<ArchiveManifest>(parsed);
    } catch (_error) {
      return failure<ArchiveManifest>(managementError(AppErrorCode.FILE_CORRUPT, operation,
        '存档清单不是有效 JSON'));
    }
  }

  private replaceManifestAtomically(manifestPath: string, manifest: ArchiveManifest,
    operationEpochMs: number): OperationResult<void> {
    const temporaryPath: string = manifestPath + '.pending-' + operationEpochMs.toString();
    const backupPath: string = manifestPath + '.backup-' + operationEpochMs.toString();
    if (this.pathExists(temporaryPath) || this.pathExists(backupPath)) {
      return failure<void>(managementError(AppErrorCode.FILE_IO, 'replaceManifest',
        '存档清单临时文件已存在'));
    }
    let temporaryCreated: boolean = false;
    let backupCreated: boolean = false;
    try {
      const bytes: Uint8Array = encodeUtf8(JSON.stringify(manifest) + '\n');
      const file: fileIo.File = fileIo.openSync(temporaryPath,
        fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      temporaryCreated = true;
      try {
        let written: number = 0;
        while (written < bytes.byteLength) {
          const remaining: ArrayBuffer = bytes.buffer.slice(bytes.byteOffset + written,
            bytes.byteOffset + bytes.byteLength);
          const count: number = fileIo.writeSync(file.fd, remaining, { length: remaining.byteLength });
          if (count <= 0) {
            throw new Error('No manifest bytes written');
          }
          written += count;
        }
        fileIo.fsyncSync(file.fd);
      } finally {
        fileIo.closeSync(file);
      }
      // HarmonyOS renameSync rejects an existing destination. Keep the old
      // manifest as a rollback copy until the new one has taken its place.
      fileIo.renameSync(manifestPath, backupPath);
      backupCreated = true;
      fileIo.renameSync(temporaryPath, manifestPath);
      temporaryCreated = false;
      try {
        fileIo.unlinkSync(backupPath);
        backupCreated = false;
      } catch (_backupCleanupError) {
        // The replacement already succeeded. Preserve the rollback copy when
        // cleanup is unavailable instead of reporting a false write failure.
      }
      return success<void>(undefined);
    } catch (_error) {
      if (backupCreated && !this.pathExists(manifestPath) && this.pathExists(backupPath)) {
        try {
          fileIo.renameSync(backupPath, manifestPath);
          backupCreated = false;
        } catch (_rollbackError) {
        }
      }
      return failure<void>(managementError(AppErrorCode.FILE_IO, 'replaceManifest',
        '原子更新存档清单失败'));
    } finally {
      if (temporaryCreated && this.pathExists(temporaryPath)) {
        try {
          fileIo.unlinkSync(temporaryPath);
        } catch (_cleanupError) {
        }
      }
      // If replacement succeeded but deleting the backup failed, preserve it
      // as a recoverable copy instead of risking loss of the authoritative file.
    }
  }

  private sessionDirectory(archiveId: string): string {
    return this.filesDirectory + '/sessions/' + archiveId.toLowerCase();
  }

  /** Never overwrite a previous recycle entry, including interrupted-delete remnants. */
  private availableTrashDestination(trashRoot: string, baseName: string): TrashDestination | undefined {
    const maximumAttempts: number = 10000;
    for (let attempt: number = 0; attempt < maximumAttempts; attempt++) {
      const candidateName: string = attempt === 0 ? baseName : baseName + '-' + attempt.toString();
      const candidateDirectory: string = trashRoot + '/' + candidateName;
      if (!this.pathExists(candidateDirectory)) {
        return { directory: candidateDirectory, name: candidateName };
      }
    }
    return undefined;
  }

  private pathExists(path: string): boolean {
    try {
      return fileIo.accessSync(path);
    } catch (_error) {
      return false;
    }
  }
}
