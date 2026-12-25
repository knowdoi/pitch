import { AudioFrame, SessionId } from '../../domain/audio/AudioFrame';
import { AppError, OperationResult } from '../../domain/common/OperationResult';
import { PitchPoint } from '../../domain/pitch/PitchPoint';

export interface CaptureConfig {
  sampleRateHz: number;
  frameSampleCount: number;
}

export interface CaptureHandle {
  sessionId: SessionId;
}

export interface CaptureListener {
  onFrame(frame: AudioFrame): void;
  onPitchPoint(point: PitchPoint): void;
  onFailure(error: AppError): void;
}

export interface AudioCapturePort {
  requestPermission(): Promise<OperationResult<boolean>>;
  start(config: CaptureConfig, listener: CaptureListener): Promise<OperationResult<CaptureHandle>>;
  setPaused(sessionId: SessionId, paused: boolean): Promise<OperationResult<void>>;
  stop(sessionId: SessionId): Promise<OperationResult<void>>;
}
