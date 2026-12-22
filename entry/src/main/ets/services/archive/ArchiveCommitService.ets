import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import {
  ArchiveManifest,
  ARCHIVE_SCHEMA_VERSION,
  ArchiveSourceMode,
  ArchiveState
} from '../../domain/archive/ArchiveModel';
import { validateArchiveManifest } from '../../domain/archive/ArchiveValidation';
import { PCM16_WAV_HEADER_SIZE, readPcm16WavInfo } from '../../domain/archive/Pcm16Wav';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';
import { FinalizedWorkingWav } from './WorkingWavWriter';
import { FinalizedRecordingSidecars } from './RecordingSidecarWriter';
import {
  readWaveformBinHeader,
  encodeUtf8,
  WAVEFORM_BIN_BUCKET_SIZE,
  WAVEFORM_BIN_HEADER_SIZE
} from './RecordingSidecarFormat';
import { ensureDirectory } from '../files/FileSystemSupport';
import {
  ARCHIVE_COMMIT_RESERVE_BYTES,
  StorageCapacityGuard,
  storageCapacityErrorFromException
} from '../files/StorageCapacityGuard';

const AUDIO_FILE_NAME: string = 'audio.wav';
const PITCH_FILE_NAME: string = 'pitch.jsonl';
const WAVEFORM_FILE_NAME: string = 'waveform.bin';
const MANIFEST_FILE_NAME: string = 'manifest.json';

export interface ArchiveCommitRequest {
  workingWav: FinalizedWorkingWav;
  workingSidecars: FinalizedRecordingSidecars;
  title: string;
  sourceMode: ArchiveSourceMode;
  pitchComplete: boolean;
  scoreId?: string;
  audioSha256?: string;
  createdAtEpochMs?: number;
  archiveId?: string;
}

export interface CommittedArchive {
  manifest: ArchiveManifest;
  archiveDirectory: string;
  relativeDirectory: string;
  manifestPath: string;
}

export type ArchiveIdFactory = () => string;
export type EpochMsFactory = () => number;

function commitError(code: AppErrorCode, operation: string, message: string): AppError {
  const error: AppError = {
    code: code,
    operation: operation,
    message: message,
    recoverable: true
  };
  return error;
}

/** Builds and validates the authoritative manifest before any filesystem mutation. */
export function buildArchiveManifest(request: ArchiveCommitRequest, archiveId: string,
  createdAtEpochMs: number): OperationResult<ArchiveManifest> {
  const title: string = request.title.trim();
  const manifest: ArchiveManifest = {
    schemaVersion: ARCHIVE_SCHEMA_VERSION,
    id: archiveId,
    title: title,
    createdAtEpochMs: createdAtEpochMs,
    updatedAtEpochMs: createdAtEpochMs,
    state: ArchiveState.READY,
    sourceMode: request.sourceMode,
    sampleRateHz: request.workingWav.sampleRateHz,
    channelCount: 1,
    bitDepth: 16,
    sampleCount: request.workingWav.sampleCount,
    durationMs: request.workingWav.durationMs,
    audioRelativePath: AUDIO_FILE_NAME,
    pitchRelativePath: PITCH_FILE_NAME,
    waveformRelativePath: WAVEFORM_FILE_NAME,
    audioByteLength: request.workingWav.totalByteLength,
    pitchComplete: request.pitchComplete
  };
  if (request.scoreId !== undefined) {
    manifest.scoreId = request.scoreId.trim();
  }
  if (request.audioSha256 !== undefined) {
    manifest.audioSha256 = request.audioSha256;
  }
  const validation = validateArchiveManifest(manifest);
  if (!validation.valid) {
    return failure<ArchiveManifest>(commitError(AppErrorCode.INVALID_INPUT, 'buildManifest',
      '存档元数据无效：' + validation.reason));
  }
  return success<ArchiveManifest>(manifest);
}

/**
 * Commits one recording by renaming a fully-written pending directory.
 * The working WAV is copied, never moved or deleted, so a failed commit remains recoverable.
 */
export class ArchiveCommitService {
  private readonly filesDirectory: string;
  private readonly idFactory: ArchiveIdFactory;
  private readonly epochMsFactory: EpochMsFactory;
  private readonly storageCapacity: StorageCapacityGuard;

  constructor(filesDirectory: string,
    idFactory: ArchiveIdFactory = (): string => util.generateRandomUUID(),
    epochMsFactory: EpochMsFactory = (): number => Date.now(),
    storageCapacity?: StorageCapacityGuard) {
    this.filesDirectory = filesDirectory;
    this.idFactory = idFactory;
    this.epochMsFactory = epochMsFactory;
    this.storageCapacity = storageCapacity === undefined ?
      new StorageCapacityGuard(filesDirectory) : storageCapacity;
  }

  commit(request: ArchiveCommitRequest): OperationResult<CommittedArchive> {
    const archiveId: string = request.archiveId === undefined ? this.idFactory() : request.archiveId;
    const createdAtEpochMs: number = request.createdAtEpochMs === undefined ?
      this.epochMsFactory() : request.createdAtEpochMs;
    const manifestResult = buildArchiveManifest(request, archiveId, createdAtEpochMs);
    if (!manifestResult.ok || manifestResult.value === undefined) {
      return failure<CommittedArchive>(manifestResult.error === undefined ?
        commitError(AppErrorCode.INVALID_INPUT, 'commit', '无法生成存档清单') : manifestResult.error);
    }
    const manifest: ArchiveManifest = manifestResult.value;
    const sourceValidation = this.validateWav(request.workingWav.filePath, request.workingWav);
    if (!sourceValidation.ok) {
      return failure<CommittedArchive>(sourceValidation.error === undefined ?
        commitError(AppErrorCode.FILE_CORRUPT, 'commit', '工作录音文件校验失败') : sourceValidation.error);
    }
    const sidecarValidation = this.validateSidecars(request.workingSidecars, request.workingWav);
    if (!sidecarValidation.ok) {
      return failure<CommittedArchive>(sidecarValidation.error === undefined ?
        commitError(AppErrorCode.FILE_CORRUPT, 'commit', '工作录音侧车文件校验失败') : sidecarValidation.error);
    }

    const archivesRoot: string = this.filesDirectory + '/sessions';
    const pendingDirectory: string = archivesRoot + '/.pending-' + archiveId;
    const archiveDirectory: string = archivesRoot + '/' + archiveId;
    const relativeDirectory: string = 'sessions/' + archiveId;
    if (this.pathExists(pendingDirectory) || this.pathExists(archiveDirectory)) {
      return failure<CommittedArchive>(commitError(AppErrorCode.FILE_IO, 'commit',
        '目标存档目录已经存在'));
    }
    let requiredBytes: number;
    try {
      requiredBytes = request.workingWav.totalByteLength +
        fileIo.statSync(request.workingSidecars.pitchFilePath).size +
        fileIo.statSync(request.workingSidecars.waveformFilePath).size + 4096;
    } catch (_error) {
      return failure<CommittedArchive>(commitError(AppErrorCode.FILE_IO, 'commit',
        '无法计算存档所需空间'));
    }
    const capacity = this.storageCapacity.check(requiredBytes, ARCHIVE_COMMIT_RESERVE_BYTES,
      'commit', '存储空间不足，工作录音已保留，请释放空间后重试保存');
    if (!capacity.ok) {
      return failure<CommittedArchive>(capacity.error === undefined ?
        commitError(AppErrorCode.STORAGE_FULL, 'commit', '存储空间不足，工作录音已保留') : capacity.error);
    }

    let pendingCreated: boolean = false;
    let committed: boolean = false;
    try {
      ensureDirectory(archivesRoot);
      ensureDirectory(pendingDirectory);
      pendingCreated = true;

      const audioPath: string = pendingDirectory + '/' + AUDIO_FILE_NAME;
      const pitchPath: string = pendingDirectory + '/' + PITCH_FILE_NAME;
      const waveformPath: string = pendingDirectory + '/' + WAVEFORM_FILE_NAME;
      const manifestPath: string = pendingDirectory + '/' + MANIFEST_FILE_NAME;
      this.copyAndSync(request.workingWav.filePath, audioPath);
      const copiedValidation = this.validateWav(audioPath, request.workingWav);
      if (!copiedValidation.ok) {
        return failure<CommittedArchive>(copiedValidation.error === undefined ?
          commitError(AppErrorCode.FILE_CORRUPT, 'commit', '复制后的录音文件校验失败') : copiedValidation.error);
      }
      this.copyAndSync(request.workingSidecars.pitchFilePath, pitchPath);
      this.copyAndSync(request.workingSidecars.waveformFilePath, waveformPath);
      const copiedSidecars: FinalizedRecordingSidecars = {
        sessionId: request.workingSidecars.sessionId,
        pitchFilePath: pitchPath,
        waveformFilePath: waveformPath,
        pitchPointCount: request.workingSidecars.pitchPointCount,
        waveformBucketCount: request.workingSidecars.waveformBucketCount,
        bucketSampleCount: request.workingSidecars.bucketSampleCount,
        totalSampleCount: request.workingSidecars.totalSampleCount
      };
      const copiedSidecarValidation = this.validateSidecars(copiedSidecars, request.workingWav);
      if (!copiedSidecarValidation.ok) {
        return failure<CommittedArchive>(copiedSidecarValidation.error === undefined ?
          commitError(AppErrorCode.FILE_CORRUPT, 'commit', '复制后的侧车文件校验失败') :
          copiedSidecarValidation.error);
      }
      this.writeTextFile(manifestPath, JSON.stringify(manifest) + '\n');

      const committedValue: CommittedArchive = {
        manifest: manifest,
        archiveDirectory: archiveDirectory,
        relativeDirectory: relativeDirectory,
        manifestPath: archiveDirectory + '/' + MANIFEST_FILE_NAME
      };
      fileIo.renameSync(pendingDirectory, archiveDirectory);
      committed = true;
      return success<CommittedArchive>(committedValue);
    } catch (err) {
      const storageError: AppError | undefined = storageCapacityErrorFromException(
        err, 'commit', '存储空间不足，工作录音已保留，请释放空间后重试保存');
      return failure<CommittedArchive>(storageError === undefined ?
        commitError(AppErrorCode.FILE_IO, 'commit', '提交应用内录音存档失败') : storageError);
    } finally {
      if (pendingCreated && !committed) {
        this.cleanupPendingDirectory(pendingDirectory);
      }
    }
  }

  private validateWav(path: string, expected: FinalizedWorkingWav): OperationResult<void> {
    let file: fileIo.File | undefined;
    try {
      const totalByteLength: number = fileIo.statSync(path).size;
      if (totalByteLength !== expected.totalByteLength) {
        return failure<void>(commitError(AppErrorCode.FILE_CORRUPT, 'validateWav',
          'WAV 文件长度与录音元数据不一致'));
      }
      file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      const header: Uint8Array = new Uint8Array(PCM16_WAV_HEADER_SIZE);
      const readLength: number = fileIo.readSync(file.fd, header.buffer, { length: PCM16_WAV_HEADER_SIZE });
      const info = readPcm16WavInfo(header, totalByteLength);
      if (readLength !== PCM16_WAV_HEADER_SIZE || info === undefined ||
        info.sampleRateHz !== expected.sampleRateHz || info.channelCount !== 1 ||
        info.sampleCount !== expected.sampleCount ||
        info.durationMs !== expected.durationMs) {
        return failure<void>(commitError(AppErrorCode.FILE_CORRUPT, 'validateWav',
          'WAV 文件头或音频长度无效'));
      }
      return success<void>(undefined);
    } catch (err) {
      return failure<void>(commitError(AppErrorCode.FILE_IO, 'validateWav',
        '无法读取工作录音文件'));
    } finally {
      if (file !== undefined) {
        try {
          fileIo.closeSync(file);
        } catch (_closeError) {
        }
      }
    }
  }

  private validateSidecars(sidecars: FinalizedRecordingSidecars,
    wav: FinalizedWorkingWav): OperationResult<void> {
    let waveformFile: fileIo.File | undefined;
    try {
      if (sidecars.sessionId !== wav.sessionId || sidecars.totalSampleCount !== wav.sampleCount ||
        sidecars.bucketSampleCount <= 0 || sidecars.waveformBucketCount < 0) {
        return failure<void>(commitError(AppErrorCode.FILE_CORRUPT, 'validateSidecars',
          '侧车元数据与 WAV 不一致'));
      }
      fileIo.statSync(sidecars.pitchFilePath);
      const waveformLength: number = fileIo.statSync(sidecars.waveformFilePath).size;
      const expectedLength: number = WAVEFORM_BIN_HEADER_SIZE +
        sidecars.waveformBucketCount * WAVEFORM_BIN_BUCKET_SIZE;
      if (waveformLength !== expectedLength) {
        return failure<void>(commitError(AppErrorCode.FILE_CORRUPT, 'validateSidecars',
          '波形文件长度无效'));
      }
      waveformFile = fileIo.openSync(sidecars.waveformFilePath, fileIo.OpenMode.READ_ONLY);
      const headerBytes: Uint8Array = new Uint8Array(WAVEFORM_BIN_HEADER_SIZE);
      const readLength: number = fileIo.readSync(waveformFile.fd, headerBytes.buffer,
        { length: WAVEFORM_BIN_HEADER_SIZE });
      const header = readWaveformBinHeader(headerBytes);
      if (readLength !== WAVEFORM_BIN_HEADER_SIZE || header === undefined ||
        header.sampleRateHz !== wav.sampleRateHz ||
        header.bucketSampleCount !== sidecars.bucketSampleCount ||
        header.bucketCount !== sidecars.waveformBucketCount ||
        header.totalSampleCount !== sidecars.totalSampleCount) {
        return failure<void>(commitError(AppErrorCode.FILE_CORRUPT, 'validateSidecars',
          '波形文件头无效'));
      }
      return success<void>(undefined);
    } catch (_error) {
      return failure<void>(commitError(AppErrorCode.FILE_IO, 'validateSidecars',
        '无法读取录音侧车文件'));
    } finally {
      if (waveformFile !== undefined) {
        try {
          fileIo.closeSync(waveformFile);
        } catch (_closeError) {
        }
      }
    }
  }

  private copyAndSync(sourcePath: string, targetPath: string): void {
    fileIo.copyFileSync(sourcePath, targetPath);
    const target: fileIo.File = fileIo.openSync(targetPath, fileIo.OpenMode.READ_WRITE);
    try {
      fileIo.fsyncSync(target.fd);
    } finally {
      fileIo.closeSync(target);
    }
  }

  private writeTextFile(path: string, value: string): void {
    this.writeBinaryFile(path, encodeUtf8(value));
  }

  private writeBinaryFile(path: string, value: Uint8Array): void {
    const file: fileIo.File = fileIo.openSync(path,
      fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      let written: number = 0;
      while (written < value.byteLength) {
        const remaining: ArrayBuffer = value.buffer.slice(value.byteOffset + written,
          value.byteOffset + value.byteLength);
        const count: number = fileIo.writeSync(file.fd, remaining, { length: remaining.byteLength });
        if (count <= 0) {
          throw new Error('No bytes written');
        }
        written += count;
      }
      fileIo.fsyncSync(file.fd);
    } finally {
      fileIo.closeSync(file);
    }
  }

  private pathExists(path: string): boolean {
    try {
      return fileIo.accessSync(path);
    } catch (_error) {
      return false;
    }
  }

  private cleanupPendingDirectory(directory: string): void {
    const files: string[] = [AUDIO_FILE_NAME, PITCH_FILE_NAME, WAVEFORM_FILE_NAME, MANIFEST_FILE_NAME];
    for (let index: number = 0; index < files.length; index++) {
      const path: string = directory + '/' + files[index];
      if (this.pathExists(path)) {
        try {
          fileIo.unlinkSync(path);
        } catch (_unlinkError) {
        }
      }
    }
    if (this.pathExists(directory)) {
      try {
        fileIo.rmdirSync(directory);
      } catch (_rmdirError) {
      }
    }
  }
}
