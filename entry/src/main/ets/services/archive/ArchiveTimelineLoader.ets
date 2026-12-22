import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { ArchiveIndexRecord } from '../../domain/archive/ArchiveModel';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';
import { PitchPoint } from '../../domain/pitch/PitchPoint';
import { TimelineWaveformBucket } from '../../domain/timeline/TimelineModel';
import {
  readWaveformBinHeader,
  readWaveformBucket,
  WAVEFORM_BIN_BUCKET_SIZE,
  WAVEFORM_BIN_HEADER_SIZE,
  WaveformBinHeader
} from './RecordingSidecarFormat';

const PITCH_READ_BUFFER_BYTES: number = 64 * 1024;
const MAX_PITCH_LINE_CHARS: number = 16 * 1024;
const MAX_PITCH_FILE_BYTES: number = 64 * 1024 * 1024;
const MAX_PITCH_POINT_COUNT: number = 500000;
const MAX_WAVEFORM_BUCKET_COUNT: number = 1000000;

export interface LoadedArchiveTimeline {
  pitchPoints: PitchPoint[];
  waveformBuckets: TimelineWaveformBucket[];
  sampleRateHz: number;
  totalSampleCount: number;
}

export interface ParsedPitchLine {
  point: PitchPoint;
  sampleIndex: number;
}

export function parseArchivePitchLine(line: string, totalSampleCount: number,
  lastSampleIndex: number): ParsedPitchLine | undefined {
  try {
    const value: Record<string, Object> = JSON.parse(line) as Record<string, Object>;
    if (value === null || typeof value !== 'object' || Array.isArray(value)) {
      return undefined;
    }
    const version: Object = value['version'];
    const sessionId: Object = value['sessionId'];
    const sampleIndex: Object = value['sampleIndex'];
    const hz: Object = value['hz'];
    const confidence: Object = value['confidence'];
    if (version !== 1 || typeof sessionId !== 'string' || (sessionId as string).length === 0 ||
      typeof sampleIndex !== 'number' || !Number.isSafeInteger(sampleIndex as number) ||
      (sampleIndex as number) < lastSampleIndex || (sampleIndex as number) > totalSampleCount ||
      typeof hz !== 'number' || !Number.isFinite(hz as number) || (hz as number) <= 0 ||
      typeof confidence !== 'number' || !Number.isFinite(confidence as number) ||
      (confidence as number) < 0 || (confidence as number) > 1) {
      return undefined;
    }
    const point: PitchPoint = {
      sessionId: sessionId as string,
      sampleIndex: sampleIndex as number,
      hz: hz as number,
      confidence: confidence as number
    };
    return { point: point, sampleIndex: point.sampleIndex };
  } catch (_error) {
    return undefined;
  }
}

/** Loads validated recording sidecars for interactive archive playback. */
export class ArchiveTimelineLoader {
  private readonly filesDirectory: string;

  constructor(filesDirectory: string) {
    this.filesDirectory = filesDirectory;
  }

  load(record: ArchiveIndexRecord): OperationResult<LoadedArchiveTimeline> {
    if (record.sampleRateHz <= 0 || record.sampleCount < 0 || record.relativeDirectory.length === 0) {
      return failure<LoadedArchiveTimeline>(this.error(AppErrorCode.INVALID_INPUT, 'loadTimeline',
        '存档时间轴元数据无效'));
    }
    const archiveDirectory: string = this.filesDirectory + '/' + record.relativeDirectory;
    const waveformResult = this.loadWaveform(
      archiveDirectory + '/waveform.bin', record.sampleRateHz, record.sampleCount);
    if (!waveformResult.ok || waveformResult.value === undefined) {
      return failure<LoadedArchiveTimeline>(waveformResult.error === undefined ?
        this.error(AppErrorCode.FILE_CORRUPT, 'loadTimeline', '无法读取存档波形') : waveformResult.error);
    }
    const pitchResult = this.loadPitch(archiveDirectory + '/pitch.jsonl', record.sampleCount);
    if (!pitchResult.ok || pitchResult.value === undefined) {
      return failure<LoadedArchiveTimeline>(pitchResult.error === undefined ?
        this.error(AppErrorCode.FILE_CORRUPT, 'loadTimeline', '无法读取存档音高轨迹') : pitchResult.error);
    }
    return success<LoadedArchiveTimeline>({
      pitchPoints: pitchResult.value,
      waveformBuckets: waveformResult.value,
      sampleRateHz: record.sampleRateHz,
      totalSampleCount: record.sampleCount
    });
  }

  private loadWaveform(path: string, expectedSampleRateHz: number,
    expectedSampleCount: number): OperationResult<TimelineWaveformBucket[]> {
    try {
      const size: number = fileIo.statSync(path).size;
      if (size < WAVEFORM_BIN_HEADER_SIZE) {
        return failure<TimelineWaveformBucket[]>(this.error(
          AppErrorCode.FILE_CORRUPT, 'loadWaveform', 'waveform.bin 文件过短'));
      }
      const headerBytes: Uint8Array = this.readFileRangeExactly(path, 0, WAVEFORM_BIN_HEADER_SIZE);
      const header: WaveformBinHeader | undefined = readWaveformBinHeader(headerBytes);
      const expectedBucketCount: number = header === undefined || expectedSampleCount === 0 ? 0 :
        Math.ceil(expectedSampleCount / header.bucketSampleCount);
      if (header === undefined || header.sampleRateHz !== expectedSampleRateHz ||
        header.totalSampleCount !== expectedSampleCount ||
        header.bucketCount !== expectedBucketCount ||
        size !== WAVEFORM_BIN_HEADER_SIZE + header.bucketCount * WAVEFORM_BIN_BUCKET_SIZE) {
        return failure<TimelineWaveformBucket[]>(this.error(
          AppErrorCode.FILE_CORRUPT, 'loadWaveform', 'waveform.bin 与存档元数据不一致'));
      }
      if (header.bucketCount > MAX_WAVEFORM_BUCKET_COUNT) {
        return failure<TimelineWaveformBucket[]>(this.error(
          AppErrorCode.UNSUPPORTED_FORMAT, 'loadWaveform', '录音波形过长，无法一次性加载时间轴'));
      }
      const bytes: Uint8Array = this.readFileRangeExactly(path, 0, size);
      const buckets: TimelineWaveformBucket[] = [];
      for (let index: number = 0; index < header.bucketCount; index++) {
        const decoded = readWaveformBucket(
          bytes, WAVEFORM_BIN_HEADER_SIZE + index * WAVEFORM_BIN_BUCKET_SIZE);
        const firstSampleIndex: number = index * header.bucketSampleCount;
        const remainingSamples: number = expectedSampleCount - firstSampleIndex;
        const sampleCount: number = Math.min(header.bucketSampleCount, remainingSamples);
        if (decoded === undefined || decoded.minimum > decoded.maximum || sampleCount <= 0) {
          return failure<TimelineWaveformBucket[]>(this.error(
            AppErrorCode.FILE_CORRUPT, 'loadWaveform', 'waveform.bin 波形桶无效'));
        }
        buckets.push({
          firstSampleIndex: firstSampleIndex,
          sampleCount: sampleCount,
          minAmplitude: decoded.minimum,
          maxAmplitude: decoded.maximum
        });
      }
      return success<TimelineWaveformBucket[]>(buckets);
    } catch (_error) {
      return failure<TimelineWaveformBucket[]>(this.error(
        AppErrorCode.FILE_IO, 'loadWaveform', '无法读取存档波形文件'));
    }
  }

  private loadPitch(path: string, totalSampleCount: number): OperationResult<PitchPoint[]> {
    let file: fileIo.File | undefined;
    try {
      const size: number = fileIo.statSync(path).size;
      if (size < 0 || size > MAX_PITCH_FILE_BYTES) {
        return failure<PitchPoint[]>(this.error(
          AppErrorCode.UNSUPPORTED_FORMAT, 'loadPitch', '音高轨迹文件过大，无法一次性加载'));
      }
      file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      const decoder = util.TextDecoder.create('utf-8', { fatal: true, ignoreBOM: true });
      const buffer: ArrayBuffer = new ArrayBuffer(PITCH_READ_BUFFER_BYTES);
      const points: PitchPoint[] = [];
      let pending: string = '';
      let lastSampleIndex: number = -1;
      while (true) {
        const readLength: number = fileIo.readSync(file.fd, buffer, { length: PITCH_READ_BUFFER_BYTES });
        if (readLength < 0 || readLength > PITCH_READ_BUFFER_BYTES) {
          return failure<PitchPoint[]>(this.error(
            AppErrorCode.FILE_CORRUPT, 'loadPitch', 'pitch.jsonl 读取长度无效'));
        }
        const chunk: Uint8Array = readLength === 0 ? new Uint8Array(0) :
          new Uint8Array(buffer.slice(0, readLength));
        pending += decoder.decodeToString(chunk, { stream: readLength !== 0 });
        let separator: number = pending.indexOf('\n');
        while (separator >= 0) {
          let line: string = pending.substring(0, separator);
          if (line.endsWith('\r')) {
            line = line.substring(0, line.length - 1);
          }
          pending = pending.substring(separator + 1);
          if (line.length > 0) {
            const parsed: ParsedPitchLine | undefined = parseArchivePitchLine(
              line, totalSampleCount, lastSampleIndex);
            if (parsed === undefined) {
              return failure<PitchPoint[]>(this.error(
                AppErrorCode.FILE_CORRUPT, 'loadPitch', 'pitch.jsonl 包含无效记录'));
            }
            points.push(parsed.point);
            lastSampleIndex = parsed.sampleIndex;
            if (points.length > MAX_PITCH_POINT_COUNT) {
              return failure<PitchPoint[]>(this.error(
                AppErrorCode.UNSUPPORTED_FORMAT, 'loadPitch', '音高轨迹点过多，无法一次性加载'));
            }
          }
          separator = pending.indexOf('\n');
        }
        if (pending.length > MAX_PITCH_LINE_CHARS) {
          return failure<PitchPoint[]>(this.error(
            AppErrorCode.FILE_CORRUPT, 'loadPitch', 'pitch.jsonl 单行过长'));
        }
        if (readLength === 0) {
          break;
        }
      }
      if (pending.length > 0) {
        const parsed: ParsedPitchLine | undefined = parseArchivePitchLine(
          pending, totalSampleCount, lastSampleIndex);
        if (parsed === undefined) {
          return failure<PitchPoint[]>(this.error(
            AppErrorCode.FILE_CORRUPT, 'loadPitch', 'pitch.jsonl 末行无效'));
        }
        points.push(parsed.point);
      }
      return success<PitchPoint[]>(points);
    } catch (_error) {
      return failure<PitchPoint[]>(this.error(
        AppErrorCode.FILE_CORRUPT, 'loadPitch', '无法解析存档音高轨迹'));
    } finally {
      if (file !== undefined) {
        try {
          fileIo.closeSync(file);
        } catch (_closeError) {
        }
      }
    }
  }

  private readFileRangeExactly(path: string, offset: number, length: number): Uint8Array {
    let file: fileIo.File | undefined;
    try {
      file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      fileIo.lseek(file.fd, offset, fileIo.WhenceType.SEEK_SET);
      const result: Uint8Array = new Uint8Array(length);
      let totalRead: number = 0;
      while (totalRead < length) {
        const remaining: number = length - totalRead;
        const target: ArrayBuffer = new ArrayBuffer(remaining);
        const readLength: number = fileIo.readSync(file.fd, target, { length: remaining });
        if (readLength <= 0 || readLength > remaining) {
          throw new Error('Timeline sidecar is truncated');
        }
        result.set(new Uint8Array(target, 0, readLength), totalRead);
        totalRead += readLength;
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

  private error(code: AppErrorCode, operation: string, message: string): AppError {
    return {
      code: code,
      operation: operation,
      message: message,
      recoverable: true
    };
  }
}
