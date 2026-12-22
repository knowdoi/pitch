import { fileIo } from '@kit.CoreFileKit';
import { SessionId } from '../../domain/audio/AudioFrame';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';
import { encodeUtf8 } from './RecordingSidecarFormat';
import { FinalizedRecordingSidecars } from './RecordingSidecarWriter';
import { FinalizedWorkingWav } from './WorkingWavWriter';
import { ensureDirectory } from '../files/FileSystemSupport';

export enum WorkingRecordingMarkerState {
  ACTIVE = 'ACTIVE',
  FINALIZED = 'FINALIZED'
}

export interface WorkingRecordingMarker {
  schemaVersion: number;
  sessionId: SessionId;
  sampleRateHz: number;
  createdAtEpochMs: number;
  updatedAtEpochMs: number;
  state: WorkingRecordingMarkerState;
}

export function isSafeWorkingRecordingSessionId(sessionId: string): boolean {
  return sessionId.length > 0 && sessionId.length <= 128 &&
    /^[A-Za-z0-9_-]+$/.test(sessionId);
}

export function parseWorkingRecordingMarkerJson(text: string): WorkingRecordingMarker | undefined {
  try {
    const value: Record<string, Object> = JSON.parse(text) as Record<string, Object>;
    const schemaVersion: Object = value['schemaVersion'];
    const sessionId: Object = value['sessionId'];
    const sampleRateHz: Object = value['sampleRateHz'];
    const createdAtEpochMs: Object = value['createdAtEpochMs'];
    const updatedAtEpochMs: Object = value['updatedAtEpochMs'];
    const state: Object = value['state'];
    if (schemaVersion !== 1 || typeof sessionId !== 'string' ||
      !isSafeWorkingRecordingSessionId(sessionId as string) ||
      typeof sampleRateHz !== 'number' || !Number.isInteger(sampleRateHz as number) ||
      (sampleRateHz as number) <= 0 || typeof createdAtEpochMs !== 'number' ||
      !Number.isSafeInteger(createdAtEpochMs as number) || typeof updatedAtEpochMs !== 'number' ||
      !Number.isSafeInteger(updatedAtEpochMs as number) ||
      (state !== WorkingRecordingMarkerState.ACTIVE && state !== WorkingRecordingMarkerState.FINALIZED)) {
      return undefined;
    }
    return {
      schemaVersion: 1,
      sessionId: sessionId as string,
      sampleRateHz: sampleRateHz as number,
      createdAtEpochMs: createdAtEpochMs as number,
      updatedAtEpochMs: updatedAtEpochMs as number,
      state: state as WorkingRecordingMarkerState
    };
  } catch (_error) {
    return undefined;
  }
}

/** Persists capture intent so a later startup can distinguish recoverable work from stale legacy files. */
export class WorkingRecordingMarkerService {
  private readonly workingDirectory: string;

  constructor(workingDirectory: string) {
    this.workingDirectory = workingDirectory;
  }

  begin(sessionId: SessionId, sampleRateHz: number): OperationResult<void> {
    const now: number = Date.now();
    return this.writeMarker({
      schemaVersion: 1,
      sessionId: sessionId,
      sampleRateHz: sampleRateHz,
      createdAtEpochMs: now,
      updatedAtEpochMs: now,
      state: WorkingRecordingMarkerState.ACTIVE
    });
  }

  markFinalized(sessionId: SessionId, sampleRateHz: number): OperationResult<void> {
    const existing: WorkingRecordingMarker | undefined = this.readMarker(sessionId);
    const now: number = Date.now();
    return this.writeMarker({
      schemaVersion: 1,
      sessionId: sessionId,
      sampleRateHz: sampleRateHz,
      createdAtEpochMs: existing === undefined ? now : existing.createdAtEpochMs,
      updatedAtEpochMs: now,
      state: WorkingRecordingMarkerState.FINALIZED
    });
  }

  cleanup(wav: FinalizedWorkingWav, sidecars: FinalizedRecordingSidecars): OperationResult<void> {
    const paths: string[] = [
      wav.filePath,
      sidecars.pitchFilePath,
      sidecars.waveformFilePath,
      this.markerPath(wav.sessionId),
      this.workingDirectory + '/' + wav.sessionId + '.wav',
      this.workingDirectory + '/' + wav.sessionId + '.pitch.jsonl',
      this.workingDirectory + '/' + wav.sessionId + '.waveform.bin',
      this.workingDirectory + '/' + wav.sessionId + '.recovered.wav',
      this.workingDirectory + '/' + wav.sessionId + '.recovered.pitch.jsonl',
      this.workingDirectory + '/' + wav.sessionId + '.recovered.waveform.bin'
    ];
    return this.removePaths(paths);
  }

  cleanupFailedSession(sessionId: SessionId): OperationResult<void> {
    return this.removePaths([
      this.workingDirectory + '/' + sessionId + '.wav',
      this.workingDirectory + '/' + sessionId + '.pitch.jsonl',
      this.workingDirectory + '/' + sessionId + '.waveform.bin',
      this.markerPath(sessionId)
    ]);
  }

  private writeMarker(marker: WorkingRecordingMarker): OperationResult<void> {
    let file: fileIo.File | undefined;
    try {
      ensureDirectory(this.workingDirectory);
      const bytes: Uint8Array = encodeUtf8(JSON.stringify(marker) + '\n');
      file = fileIo.openSync(this.markerPath(marker.sessionId),
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      let written: number = 0;
      while (written < bytes.byteLength) {
        const remaining: ArrayBuffer = bytes.buffer.slice(
          bytes.byteOffset + written, bytes.byteOffset + bytes.byteLength);
        const count: number = fileIo.writeSync(file.fd, remaining, { length: remaining.byteLength });
        if (count <= 0 || count > remaining.byteLength) {
          throw new Error('Marker write was incomplete');
        }
        written += count;
      }
      fileIo.fsyncSync(file.fd);
      return success<void>(undefined);
    } catch (error) {
      const reason: Error = error as Error;
      return failure<void>(this.error('无法写入录音恢复标记：' + reason.message));
    } finally {
      if (file !== undefined) {
        try {
          fileIo.closeSync(file);
        } catch (_closeError) {
        }
      }
    }
  }

  private readMarker(sessionId: SessionId): WorkingRecordingMarker | undefined {
    try {
      const marker: WorkingRecordingMarker | undefined = parseWorkingRecordingMarkerJson(
        fileIo.readTextSync(this.markerPath(sessionId)));
      return marker !== undefined && marker.sessionId === sessionId ? marker : undefined;
    } catch (_error) {
      return undefined;
    }
  }

  private markerPath(sessionId: SessionId): string {
    return this.workingDirectory + '/' + sessionId + '.recovery.json';
  }

  private removePaths(paths: string[]): OperationResult<void> {
    let failed: boolean = false;
    const visited: Set<string> = new Set<string>();
    for (let index: number = 0; index < paths.length; index++) {
      if (visited.has(paths[index])) {
        continue;
      }
      visited.add(paths[index]);
      try {
        if (fileIo.accessSync(paths[index])) {
          fileIo.unlinkSync(paths[index]);
        }
      } catch (_error) {
        failed = true;
      }
    }
    if (failed) {
      return failure<void>(this.error('清理工作录音文件失败，文件已保留供后续恢复'));
    }
    return success<void>(undefined);
  }

  private error(message: string): AppError {
    return {
      code: AppErrorCode.FILE_IO,
      operation: 'workingRecordingMarker',
      message: message,
      recoverable: true
    };
  }
}
