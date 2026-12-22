import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { PCM16_WAV_HEADER_SIZE, createPcm16WavHeader, pcm16DurationMs,
  recoverablePcm16SampleCount } from '../../domain/archive/Pcm16Wav';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';
import { parseArchivePitchLine, ParsedPitchLine } from './ArchiveTimelineLoader';
import { FinalizedRecordingSidecars } from './RecordingSidecarWriter';
import {
  createWaveformBinHeader,
  encodePitchJsonLine,
  encodeWaveformBucket,
  WAVEFORM_BIN_HEADER_SIZE
} from './RecordingSidecarFormat';
import { FinalizedWorkingWav } from './WorkingWavWriter';
import {
  parseWorkingRecordingMarkerJson,
  WorkingRecordingMarker,
  WorkingRecordingMarkerState
} from './WorkingRecordingMarkerService';

const MARKER_SUFFIX: string = '.recovery.json';
const READ_BUFFER_BYTES: number = 64 * 1024;
const MAX_PITCH_BYTES: number = 64 * 1024 * 1024;

export interface RecoveredWorkingRecording {
  wav: FinalizedWorkingWav;
  sidecars: FinalizedRecordingSidecars;
  pitchComplete: boolean;
  recoveredAtEpochMs: number;
}

export interface WorkingRecordingRecoveryScan {
  recordings: RecoveredWorkingRecording[];
  issueCount: number;
}

interface PitchRecoveryResult {
  pointCount: number;
  complete: boolean;
}

export function resolveRecoverableWorkingSampleCount(totalByteLength: number): number {
  return recoverablePcm16SampleCount(totalByteLength, 1);
}

/** Recovers marker-backed working recordings without modifying the original interrupted files. */
export class WorkingRecordingRecoveryService {
  private readonly workingDirectory: string;

  constructor(workingDirectory: string) {
    this.workingDirectory = workingDirectory;
  }

  scanAndRecover(): OperationResult<WorkingRecordingRecoveryScan> {
    if (!this.pathExists(this.workingDirectory)) {
      return success<WorkingRecordingRecoveryScan>({ recordings: [], issueCount: 0 });
    }
    let names: string[];
    try {
      names = fileIo.listFileSync(this.workingDirectory);
    } catch (_error) {
      return failure<WorkingRecordingRecoveryScan>(this.error('无法扫描中断录音工作目录'));
    }
    const recordings: RecoveredWorkingRecording[] = [];
    let issueCount: number = 0;
    for (let index: number = 0; index < names.length; index++) {
      if (!names[index].endsWith(MARKER_SUFFIX)) {
        continue;
      }
      const markerPath: string = this.workingDirectory + '/' + names[index];
      let marker: WorkingRecordingMarker | undefined;
      try {
        marker = parseWorkingRecordingMarkerJson(fileIo.readTextSync(markerPath));
      } catch (_error) {
        marker = undefined;
      }
      if (marker === undefined) {
        issueCount += 1;
        continue;
      }
      const markerSessionId: string = names[index].substring(0, names[index].length - MARKER_SUFFIX.length);
      if (marker.sessionId !== markerSessionId) {
        issueCount += 1;
        continue;
      }
      const recovered = this.recover(marker);
      if (!recovered.ok || recovered.value === undefined) {
        issueCount += 1;
        continue;
      }
      recordings.push(recovered.value);
    }
    recordings.sort((left: RecoveredWorkingRecording, right: RecoveredWorkingRecording): number =>
      right.recoveredAtEpochMs - left.recoveredAtEpochMs);
    return success<WorkingRecordingRecoveryScan>({ recordings: recordings, issueCount: issueCount });
  }

  private recover(marker: WorkingRecordingMarker): OperationResult<RecoveredWorkingRecording> {
    const sourceWavPath: string = this.workingDirectory + '/' + marker.sessionId + '.wav';
    const sourcePitchPath: string = this.workingDirectory + '/' + marker.sessionId + '.pitch.jsonl';
    if (!this.pathExists(sourceWavPath) || !this.pathExists(sourcePitchPath)) {
      return failure<RecoveredWorkingRecording>(this.error('中断录音缺少 WAV 或音高侧车'));
    }
    try {
      const totalByteLength: number = fileIo.statSync(sourceWavPath).size;
      const sampleCount: number = resolveRecoverableWorkingSampleCount(totalByteLength);
      if (sampleCount <= 0) {
        return failure<RecoveredWorkingRecording>(this.error('中断录音没有可恢复的完整 PCM16 样本'));
      }
      const recoveredWavPath: string = this.workingDirectory + '/' + marker.sessionId + '.recovered.wav';
      const recoveredPitchPath: string = this.workingDirectory + '/' + marker.sessionId + '.recovered.pitch.jsonl';
      const recoveredWaveformPath: string = this.workingDirectory + '/' + marker.sessionId +
        '.recovered.waveform.bin';
      this.removeGeneratedFileIfExists(recoveredWavPath);
      this.removeGeneratedFileIfExists(recoveredPitchPath);
      this.removeGeneratedFileIfExists(recoveredWaveformPath);
      this.copyAndRepairWav(sourceWavPath, recoveredWavPath, marker.sampleRateHz, sampleCount);
      const pitch: PitchRecoveryResult = this.recoverPitch(
        sourcePitchPath, recoveredPitchPath, sampleCount);
      const sidecars: FinalizedRecordingSidecars = this.rebuildWaveform(
        recoveredWavPath, recoveredPitchPath, recoveredWaveformPath,
        marker.sessionId, marker.sampleRateHz, sampleCount, pitch.pointCount);
      const wav: FinalizedWorkingWav = {
        sessionId: marker.sessionId,
        filePath: recoveredWavPath,
        sampleRateHz: marker.sampleRateHz,
        sampleCount: sampleCount,
        durationMs: pcm16DurationMs(sampleCount, marker.sampleRateHz),
        totalByteLength: totalByteLength
      };
      return success<RecoveredWorkingRecording>({
        wav: wav,
        sidecars: sidecars,
        pitchComplete: marker.state === WorkingRecordingMarkerState.FINALIZED && pitch.complete,
        recoveredAtEpochMs: marker.updatedAtEpochMs
      });
    } catch (_error) {
      return failure<RecoveredWorkingRecording>(this.error('修复中断录音失败，原始工作文件已保留'));
    }
  }

  private copyAndRepairWav(sourcePath: string, targetPath: string, sampleRateHz: number,
    sampleCount: number): void {
    fileIo.copyFileSync(sourcePath, targetPath);
    let file: fileIo.File | undefined;
    try {
      const header: Uint8Array | undefined = createPcm16WavHeader(sampleRateHz, 1, sampleCount);
      if (header === undefined) {
        throw new Error('Unable to build recovered WAV header');
      }
      file = fileIo.openSync(targetPath, fileIo.OpenMode.READ_WRITE);
      fileIo.lseek(file.fd, 0, fileIo.WhenceType.SEEK_SET);
      this.writeExactly(file.fd, header);
      fileIo.fsyncSync(file.fd);
    } finally {
      if (file !== undefined) {
        try {
          fileIo.closeSync(file);
        } catch (_closeError) {
        }
      }
    }
  }

  private recoverPitch(sourcePath: string, targetPath: string,
    sampleCount: number): PitchRecoveryResult {
    const size: number = fileIo.statSync(sourcePath).size;
    if (size < 0 || size > MAX_PITCH_BYTES) {
      throw new Error('Interrupted pitch file is too large');
    }
    const bytes: Uint8Array = this.readFileExactly(sourcePath, size);
    const decoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
    const text: string = decoder.decodeToString(bytes);
    const lines: string[] = text.split('\n');
    let target: fileIo.File | undefined;
    let count: number = 0;
    let lastSampleIndex: number = -1;
    let complete: boolean = true;
    try {
      target = fileIo.openSync(targetPath,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      for (let index: number = 0; index < lines.length; index++) {
        let line: string = lines[index];
        if (line.endsWith('\r')) {
          line = line.substring(0, line.length - 1);
        }
        if (line.length === 0) {
          continue;
        }
        const parsed: ParsedPitchLine | undefined = parseArchivePitchLine(
          line, sampleCount, lastSampleIndex);
        if (parsed === undefined) {
          complete = false;
          break;
        }
        const encoded: Uint8Array | undefined = encodePitchJsonLine(parsed.point);
        if (encoded === undefined) {
          complete = false;
          break;
        }
        this.writeExactly(target.fd, encoded);
        lastSampleIndex = parsed.sampleIndex;
        count += 1;
      }
      fileIo.fsyncSync(target.fd);
      return { pointCount: count, complete: complete };
    } finally {
      if (target !== undefined) {
        try {
          fileIo.closeSync(target);
        } catch (_closeError) {
        }
      }
    }
  }

  private rebuildWaveform(wavPath: string, pitchPath: string, waveformPath: string,
    sessionId: string, sampleRateHz: number, sampleCount: number,
    pitchPointCount: number): FinalizedRecordingSidecars {
    const bucketSampleCount: number = Math.max(1, Math.floor(sampleRateHz / 50));
    let wav: fileIo.File | undefined;
    let waveform: fileIo.File | undefined;
    let bucketCount: number = 0;
    let bucketSamples: number = 0;
    let minimum: number = 32767;
    let maximum: number = -32768;
    try {
      wav = fileIo.openSync(wavPath, fileIo.OpenMode.READ_ONLY);
      waveform = fileIo.openSync(waveformPath,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      const initialHeader: Uint8Array | undefined = createWaveformBinHeader(
        sampleRateHz, bucketSampleCount, 0, 0);
      if (initialHeader === undefined) {
        throw new Error('Unable to create waveform header');
      }
      this.writeExactly(waveform.fd, initialHeader);
      fileIo.lseek(wav.fd, PCM16_WAV_HEADER_SIZE, fileIo.WhenceType.SEEK_SET);
      const buffer: ArrayBuffer = new ArrayBuffer(READ_BUFFER_BYTES);
      let consumedSamples: number = 0;
      while (consumedSamples < sampleCount) {
        const requestedBytes: number = Math.min(READ_BUFFER_BYTES, (sampleCount - consumedSamples) * 2);
        const readLength: number = fileIo.readSync(wav.fd, buffer, { length: requestedBytes });
        if (readLength <= 0 || readLength > requestedBytes || readLength % 2 !== 0) {
          throw new Error('Recovered WAV data is truncated');
        }
        const view: DataView = new DataView(buffer, 0, readLength);
        for (let offset: number = 0; offset < readLength; offset += 2) {
          const sample: number = view.getInt16(offset, true);
          minimum = Math.min(minimum, sample);
          maximum = Math.max(maximum, sample);
          bucketSamples += 1;
          consumedSamples += 1;
          if (bucketSamples === bucketSampleCount) {
            this.writeWaveformBucket(waveform.fd, minimum, maximum);
            bucketCount += 1;
            bucketSamples = 0;
            minimum = 32767;
            maximum = -32768;
          }
        }
      }
      if (bucketSamples > 0) {
        this.writeWaveformBucket(waveform.fd, minimum, maximum);
        bucketCount += 1;
      }
      const header: Uint8Array | undefined = createWaveformBinHeader(
        sampleRateHz, bucketSampleCount, bucketCount, sampleCount);
      if (header === undefined) {
        throw new Error('Unable to finalize waveform header');
      }
      fileIo.lseek(waveform.fd, 0, fileIo.WhenceType.SEEK_SET);
      this.writeExactly(waveform.fd, header);
      fileIo.fsyncSync(waveform.fd);
      return {
        sessionId: sessionId,
        pitchFilePath: pitchPath,
        waveformFilePath: waveformPath,
        pitchPointCount: pitchPointCount,
        waveformBucketCount: bucketCount,
        bucketSampleCount: bucketSampleCount,
        totalSampleCount: sampleCount
      };
    } finally {
      if (wav !== undefined) {
        try {
          fileIo.closeSync(wav);
        } catch (_wavCloseError) {
        }
      }
      if (waveform !== undefined) {
        try {
          fileIo.closeSync(waveform);
        } catch (_waveformCloseError) {
        }
      }
    }
  }

  private writeWaveformBucket(fd: number, minimum: number, maximum: number): void {
    const bytes: Uint8Array | undefined = encodeWaveformBucket(minimum, maximum);
    if (bytes === undefined) {
      throw new Error('Unable to encode recovered waveform bucket');
    }
    this.writeExactly(fd, bytes);
  }

  private writeExactly(fd: number, bytes: Uint8Array): void {
    let written: number = 0;
    while (written < bytes.byteLength) {
      const remaining: ArrayBuffer = bytes.buffer.slice(
        bytes.byteOffset + written, bytes.byteOffset + bytes.byteLength);
      const count: number = fileIo.writeSync(fd, remaining, { length: remaining.byteLength });
      if (count <= 0 || count > remaining.byteLength) {
        throw new Error('Recovered file write was incomplete');
      }
      written += count;
    }
  }

  private readFileExactly(path: string, length: number): Uint8Array {
    let file: fileIo.File | undefined;
    try {
      file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      const result: Uint8Array = new Uint8Array(length);
      let totalRead: number = 0;
      while (totalRead < length) {
        const remaining: number = length - totalRead;
        const target: ArrayBuffer = new ArrayBuffer(remaining);
        const count: number = fileIo.readSync(file.fd, target, { length: remaining });
        if (count <= 0 || count > remaining) {
          throw new Error('Interrupted pitch file is truncated');
        }
        result.set(new Uint8Array(target, 0, count), totalRead);
        totalRead += count;
      }
      return result;
    } finally {
      if (file !== undefined) {
        try {
          fileIo.closeSync(file);
        } catch (_closeError) {
        }
      }
    }
  }

  private pathExists(path: string): boolean {
    try {
      return fileIo.accessSync(path);
    } catch (_error) {
      return false;
    }
  }

  private removeGeneratedFileIfExists(path: string): void {
    if (!this.pathExists(path)) {
      return;
    }
    fileIo.unlinkSync(path);
  }

  private error(message: string): AppError {
    return {
      code: AppErrorCode.FILE_CORRUPT,
      operation: 'recoverWorkingRecording',
      message: message,
      recoverable: true
    };
  }
}
