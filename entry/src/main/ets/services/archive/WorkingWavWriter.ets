import { fileIo } from '@kit.CoreFileKit';
import { AudioFrame, SessionId } from '../../domain/audio/AudioFrame';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';
import { createPcm16WavHeader, PCM16_WAV_HEADER_SIZE, readPcm16WavInfo } from '../../domain/archive/Pcm16Wav';
import { ensureDirectory } from '../files/FileSystemSupport';
import { storageCapacityErrorFromException } from '../files/StorageCapacityGuard';

export interface FinalizedWorkingWav {
  sessionId: SessionId;
  filePath: string;
  sampleRateHz: number;
  sampleCount: number;
  durationMs: number;
  totalByteLength: number;
}

/** Sequential PCM16 writer. The working file stays in the application data directory. */
export class WorkingWavWriter {
  private readonly sessionId: SessionId;
  private readonly sampleRateHz: number;
  private readonly filePath: string;
  private readonly file: fileIo.File;
  private sampleCount: number = 0;
  private closed: boolean = false;

  constructor(sessionId: SessionId, sampleRateHz: number, workingDirectory: string) {
    this.sessionId = sessionId;
    this.sampleRateHz = sampleRateHz;
    ensureDirectory(workingDirectory);
    this.filePath = workingDirectory + '/' + sessionId + '.wav';
    this.file = fileIo.openSync(this.filePath,
      fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    const initialHeader = createPcm16WavHeader(sampleRateHz, 1, 0);
    if (initialHeader === undefined) {
      fileIo.closeSync(this.file);
      this.closed = true;
      throw new Error('Invalid PCM16 WAV configuration');
    }
    fileIo.lseek(this.file.fd, 0, fileIo.WhenceType.SEEK_SET);
    fileIo.writeSync(this.file.fd, initialHeader.buffer, { length: PCM16_WAV_HEADER_SIZE });
  }

  append(frame: AudioFrame): OperationResult<void> {
    if (this.closed || frame.sessionId !== this.sessionId || frame.sampleRateHz !== this.sampleRateHz ||
      frame.channelCount !== 1 || frame.firstSampleIndex !== this.sampleCount ||
      frame.validSampleCount <= 0 || frame.validSampleCount > frame.samples.length) {
      return failure<void>(this.error(AppErrorCode.INVALID_INPUT, 'append', '录音帧不连续或与当前会话不匹配'));
    }
    try {
      const bytes: ArrayBuffer = frame.samples.buffer.slice(frame.samples.byteOffset,
        frame.samples.byteOffset + frame.validSampleCount * 2);
      fileIo.lseek(this.file.fd, PCM16_WAV_HEADER_SIZE + this.sampleCount * 2, fileIo.WhenceType.SEEK_SET);
      const written: number = fileIo.writeSync(this.file.fd, bytes, { length: frame.validSampleCount * 2 });
      if (written !== frame.validSampleCount * 2) {
        return failure<void>(this.error(AppErrorCode.FILE_IO, 'append', '录音数据未完整写入'));
      }
      this.sampleCount += frame.validSampleCount;
      return success<void>(undefined);
    } catch (err) {
      const storageError: AppError | undefined = storageCapacityErrorFromException(
        err, 'append', '存储空间不足，录音数据已停止写入');
      return failure<void>(storageError === undefined ?
        this.error(AppErrorCode.FILE_IO, 'append', '写入录音文件失败') : storageError);
    }
  }

  /**
   * 把当前已写入的采样数回填到文件头并 fsync，让进行中的工作文件也能被播放器读取；
   * 文件保持打开状态，之后仍可继续 append。
   */
  snapshot(): OperationResult<FinalizedWorkingWav> {
    if (this.closed) {
      return failure<FinalizedWorkingWav>(this.error(AppErrorCode.INVALID_INPUT, 'snapshot', '录音文件已经关闭'));
    }
    try {
      const header = createPcm16WavHeader(this.sampleRateHz, 1, this.sampleCount);
      if (header === undefined) {
        return failure<FinalizedWorkingWav>(this.error(AppErrorCode.FILE_IO, 'snapshot', '无法生成 WAV 文件头'));
      }
      fileIo.lseek(this.file.fd, 0, fileIo.WhenceType.SEEK_SET);
      const headerBytes: number = fileIo.writeSync(this.file.fd, header.buffer, { length: PCM16_WAV_HEADER_SIZE });
      if (headerBytes !== PCM16_WAV_HEADER_SIZE) {
        return failure<FinalizedWorkingWav>(this.error(AppErrorCode.FILE_IO, 'snapshot', 'WAV 文件头未完整写入'));
      }
      fileIo.fsyncSync(this.file.fd);
      const totalByteLength: number = fileIo.statSync(this.file.fd).size;
      const info = readPcm16WavInfo(header, totalByteLength);
      if (info === undefined) {
        return failure<FinalizedWorkingWav>(this.error(AppErrorCode.FILE_CORRUPT, 'snapshot', 'WAV 快照校验失败'));
      }
      const result: FinalizedWorkingWav = {
        sessionId: this.sessionId,
        filePath: this.filePath,
        sampleRateHz: this.sampleRateHz,
        sampleCount: this.sampleCount,
        durationMs: info.durationMs,
        totalByteLength: totalByteLength
      };
      return success<FinalizedWorkingWav>(result);
    } catch (err) {
      return failure<FinalizedWorkingWav>(this.error(AppErrorCode.FILE_IO, 'snapshot', '写入 WAV 快照失败'));
    }
  }

  finalize(): OperationResult<FinalizedWorkingWav> {
    if (this.closed) {
      return failure<FinalizedWorkingWav>(this.error(AppErrorCode.INVALID_INPUT, 'finalize', '录音文件已经关闭'));
    }
    try {
      const header = createPcm16WavHeader(this.sampleRateHz, 1, this.sampleCount);
      if (header === undefined) {
        return this.finalizeFailure(AppErrorCode.FILE_IO, '无法生成 WAV 文件头');
      }
      fileIo.lseek(this.file.fd, 0, fileIo.WhenceType.SEEK_SET);
      const headerBytes: number = fileIo.writeSync(this.file.fd, header.buffer, { length: PCM16_WAV_HEADER_SIZE });
      if (headerBytes !== PCM16_WAV_HEADER_SIZE) {
        return this.finalizeFailure(AppErrorCode.FILE_IO, 'WAV 文件头未完整写入');
      }
      fileIo.fsyncSync(this.file.fd);
      const totalByteLength: number = fileIo.statSync(this.file.fd).size;
      const info = readPcm16WavInfo(header, totalByteLength);
      if (info === undefined || info.sampleCount !== this.sampleCount) {
        return this.finalizeFailure(AppErrorCode.FILE_CORRUPT, 'WAV 收尾校验失败');
      }
      fileIo.closeSync(this.file);
      this.closed = true;
      const result: FinalizedWorkingWav = {
        sessionId: this.sessionId,
        filePath: this.filePath,
        sampleRateHz: this.sampleRateHz,
        sampleCount: this.sampleCount,
        durationMs: info.durationMs,
        totalByteLength: totalByteLength
      };
      return success<FinalizedWorkingWav>(result);
    } catch (err) {
      this.closeQuietly();
      const storageError: AppError | undefined = storageCapacityErrorFromException(
        err, 'finalize', '存储空间不足，录音收尾失败，原始工作文件已保留');
      return failure<FinalizedWorkingWav>(storageError === undefined ?
        this.error(AppErrorCode.FILE_IO, 'finalize', '收尾录音文件失败') : storageError);
    }
  }

  closeIncomplete(): void {
    this.closeQuietly();
  }

  private closeQuietly(): void {
    if (this.closed) {
      return;
    }
    try {
      fileIo.closeSync(this.file);
    } catch (err) {
    }
    this.closed = true;
  }

  private finalizeFailure(code: AppErrorCode, message: string): OperationResult<FinalizedWorkingWav> {
    this.closeQuietly();
    return failure<FinalizedWorkingWav>(this.error(code, 'finalize', message));
  }

  private error(code: AppErrorCode, operation: string, message: string): AppError {
    return { code: code, operation: operation, message: message, recoverable: true };
  }
}
