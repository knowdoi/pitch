import { fileIo } from '@kit.CoreFileKit';
import { AudioFrame, isValidAudioFrame, SessionId } from '../../domain/audio/AudioFrame';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';
import { PitchPoint, isValidPitchPoint } from '../../domain/pitch/PitchPoint';
import {
  createWaveformBinHeader,
  encodePitchJsonLine,
  encodeWaveformBucket,
  WAVEFORM_BIN_BUCKET_SIZE,
  WAVEFORM_BIN_HEADER_SIZE
} from './RecordingSidecarFormat';
import { ensureDirectory } from '../files/FileSystemSupport';
import { storageCapacityErrorFromException } from '../files/StorageCapacityGuard';

const MAX_UINT32: number = 0xFFFFFFFF;

export interface FinalizedRecordingSidecars {
  sessionId: SessionId;
  pitchFilePath: string;
  waveformFilePath: string;
  pitchPointCount: number;
  waveformBucketCount: number;
  bucketSampleCount: number;
  totalSampleCount: number;
}

/** Streaming JSONL pitch and min/max waveform writer for one capture session. */
export class RecordingSidecarWriter {
  private readonly sessionId: SessionId;
  private readonly sampleRateHz: number;
  private readonly bucketSampleCount: number;
  private readonly pitchFilePath: string;
  private readonly waveformFilePath: string;
  private readonly pitchFile: fileIo.File;
  private readonly waveformFile: fileIo.File;
  private nextSampleIndex: number = 0;
  private pitchPointCount: number = 0;
  private lastPitchSampleIndex: number = -1;
  private pitchByteOffset: number = 0;
  private waveformBucketCount: number = 0;
  private pendingBucketSamples: number = 0;
  private pendingMinimum: number = 32767;
  private pendingMaximum: number = -32768;
  private closed: boolean = false;

  constructor(sessionId: SessionId, sampleRateHz: number, workingDirectory: string,
    bucketSampleCount?: number) {
    const resolvedBucketSize: number = bucketSampleCount === undefined ?
      Math.max(1, Math.floor(sampleRateHz / 50)) : bucketSampleCount;
    if (sessionId.length === 0 || !Number.isInteger(sampleRateHz) || sampleRateHz <= 0 ||
      sampleRateHz > MAX_UINT32 || !Number.isInteger(resolvedBucketSize) || resolvedBucketSize <= 0 ||
      resolvedBucketSize > MAX_UINT32) {
      throw new Error('Invalid recording sidecar configuration');
    }
    this.sessionId = sessionId;
    this.sampleRateHz = sampleRateHz;
    this.bucketSampleCount = resolvedBucketSize;
    ensureDirectory(workingDirectory);
    this.pitchFilePath = workingDirectory + '/' + sessionId + '.pitch.jsonl';
    this.waveformFilePath = workingDirectory + '/' + sessionId + '.waveform.bin';
    const openedPitch: fileIo.File = fileIo.openSync(this.pitchFilePath,
      fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    let openedWaveform: fileIo.File | undefined;
    try {
      openedWaveform = fileIo.openSync(this.waveformFilePath,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      const header: Uint8Array | undefined = createWaveformBinHeader(
        this.sampleRateHz, this.bucketSampleCount, 0, 0);
      if (header === undefined) {
        throw new Error('Invalid waveform header configuration');
      }
      fileIo.lseek(openedWaveform.fd, 0, fileIo.WhenceType.SEEK_SET);
      const written: number = fileIo.writeSync(openedWaveform.fd, header.buffer,
        { length: WAVEFORM_BIN_HEADER_SIZE });
      if (written !== WAVEFORM_BIN_HEADER_SIZE) {
        throw new Error('Waveform header was not fully written');
      }
    } catch (_error) {
      try {
        fileIo.closeSync(openedPitch);
      } catch (_pitchCloseError) {
      }
      if (openedWaveform !== undefined) {
        try {
          fileIo.closeSync(openedWaveform);
        } catch (_waveformCloseError) {
        }
      }
      throw new Error('Unable to initialize recording sidecar files');
    }
    this.pitchFile = openedPitch;
    this.waveformFile = openedWaveform;
  }

  appendFrame(frame: AudioFrame): OperationResult<void> {
    if (this.closed || !isValidAudioFrame(frame) || frame.sessionId !== this.sessionId ||
      frame.sampleRateHz !== this.sampleRateHz || frame.firstSampleIndex !== this.nextSampleIndex ||
      this.nextSampleIndex + frame.validSampleCount > MAX_UINT32) {
      return failure<void>(this.error(AppErrorCode.INVALID_INPUT, 'appendFrame',
        '波形帧不连续或与当前会话不匹配'));
    }
    try {
      for (let index: number = 0; index < frame.validSampleCount; index++) {
        const sample: number = frame.samples[index];
        if (sample < this.pendingMinimum) {
          this.pendingMinimum = sample;
        }
        if (sample > this.pendingMaximum) {
          this.pendingMaximum = sample;
        }
        this.pendingBucketSamples += 1;
        if (this.pendingBucketSamples === this.bucketSampleCount) {
          this.writePendingBucket();
        }
      }
      this.nextSampleIndex += frame.validSampleCount;
      return success<void>(undefined);
    } catch (err) {
      this.closeQuietly();
      const storageError: AppError | undefined = storageCapacityErrorFromException(
        err, 'appendFrame', '存储空间不足，波形数据已停止写入');
      return failure<void>(storageError === undefined ?
        this.error(AppErrorCode.FILE_IO, 'appendFrame', '写入波形文件失败') : storageError);
    }
  }

  appendPitchPoint(point: PitchPoint): OperationResult<void> {
    if (this.closed || !isValidPitchPoint(point) || point.sessionId !== this.sessionId ||
      point.sampleIndex <= this.lastPitchSampleIndex) {
      return failure<void>(this.error(AppErrorCode.INVALID_INPUT, 'appendPitchPoint',
        '音高点顺序无效或与当前会话不匹配'));
    }
    const bytes: Uint8Array | undefined = encodePitchJsonLine(point);
    if (bytes === undefined) {
      return failure<void>(this.error(AppErrorCode.INVALID_INPUT, 'appendPitchPoint', '音高点无法序列化'));
    }
    try {
      fileIo.lseek(this.pitchFile.fd, this.pitchByteOffset, fileIo.WhenceType.SEEK_SET);
      const written: number = fileIo.writeSync(this.pitchFile.fd, bytes.buffer, { length: bytes.byteLength });
      if (written !== bytes.byteLength) {
        throw new Error('Pitch JSONL line was not fully written');
      }
      this.pitchByteOffset += written;
      this.pitchPointCount += 1;
      this.lastPitchSampleIndex = point.sampleIndex;
      return success<void>(undefined);
    } catch (err) {
      this.closeQuietly();
      const storageError: AppError | undefined = storageCapacityErrorFromException(
        err, 'appendPitchPoint', '存储空间不足，音高数据已停止写入');
      return failure<void>(storageError === undefined ?
        this.error(AppErrorCode.FILE_IO, 'appendPitchPoint', '写入音高文件失败') : storageError);
    }
  }

  finalize(): OperationResult<FinalizedRecordingSidecars> {
    if (this.closed) {
      return failure<FinalizedRecordingSidecars>(this.error(
        AppErrorCode.INVALID_INPUT, 'finalize', '录音侧车文件已经关闭'));
    }
    try {
      if (this.pendingBucketSamples > 0) {
        this.writePendingBucket();
      }
      const header: Uint8Array | undefined = createWaveformBinHeader(
        this.sampleRateHz, this.bucketSampleCount, this.waveformBucketCount, this.nextSampleIndex);
      if (header === undefined) {
        return this.finalizeFailure(AppErrorCode.FILE_CORRUPT, '波形文件头参数无效');
      }
      fileIo.lseek(this.waveformFile.fd, 0, fileIo.WhenceType.SEEK_SET);
      const written: number = fileIo.writeSync(this.waveformFile.fd, header.buffer,
        { length: WAVEFORM_BIN_HEADER_SIZE });
      if (written !== WAVEFORM_BIN_HEADER_SIZE) {
        return this.finalizeFailure(AppErrorCode.FILE_IO, '波形文件头未完整写入');
      }
      fileIo.fsyncSync(this.pitchFile.fd);
      fileIo.fsyncSync(this.waveformFile.fd);
      fileIo.closeSync(this.pitchFile);
      fileIo.closeSync(this.waveformFile);
      this.closed = true;
      const result: FinalizedRecordingSidecars = {
        sessionId: this.sessionId,
        pitchFilePath: this.pitchFilePath,
        waveformFilePath: this.waveformFilePath,
        pitchPointCount: this.pitchPointCount,
        waveformBucketCount: this.waveformBucketCount,
        bucketSampleCount: this.bucketSampleCount,
        totalSampleCount: this.nextSampleIndex
      };
      return success<FinalizedRecordingSidecars>(result);
    } catch (err) {
      this.closeQuietly();
      const storageError: AppError | undefined = storageCapacityErrorFromException(
        err, 'finalize', '存储空间不足，录音侧车收尾失败，原始工作文件已保留');
      return failure<FinalizedRecordingSidecars>(storageError === undefined ? this.error(
        AppErrorCode.FILE_IO, 'finalize', '收尾录音侧车文件失败') : storageError);
    }
  }

  closeIncomplete(): void {
    this.closeQuietly();
  }

  private writePendingBucket(): void {
    const bytes: Uint8Array | undefined = encodeWaveformBucket(this.pendingMinimum, this.pendingMaximum);
    if (bytes === undefined) {
      throw new Error('Invalid waveform bucket');
    }
    const offset: number = WAVEFORM_BIN_HEADER_SIZE + this.waveformBucketCount * WAVEFORM_BIN_BUCKET_SIZE;
    fileIo.lseek(this.waveformFile.fd, offset, fileIo.WhenceType.SEEK_SET);
    const written: number = fileIo.writeSync(this.waveformFile.fd, bytes.buffer,
      { length: WAVEFORM_BIN_BUCKET_SIZE });
    if (written !== WAVEFORM_BIN_BUCKET_SIZE) {
      throw new Error('Waveform bucket was not fully written');
    }
    this.waveformBucketCount += 1;
    this.pendingBucketSamples = 0;
    this.pendingMinimum = 32767;
    this.pendingMaximum = -32768;
  }

  private finalizeFailure(code: AppErrorCode, message: string): OperationResult<FinalizedRecordingSidecars> {
    this.closeQuietly();
    return failure<FinalizedRecordingSidecars>(this.error(code, 'finalize', message));
  }

  private closeQuietly(): void {
    if (this.closed) {
      return;
    }
    try {
      fileIo.closeSync(this.pitchFile);
    } catch (_pitchCloseError) {
    }
    try {
      fileIo.closeSync(this.waveformFile);
    } catch (_waveformCloseError) {
    }
    this.closed = true;
  }

  private error(code: AppErrorCode, operation: string, message: string): AppError {
    return { code: code, operation: operation, message: message, recoverable: true };
  }
}
