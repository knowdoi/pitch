import { OperationResult } from '../../domain/common/OperationResult';
import { SessionId } from '../../domain/audio/AudioFrame';

export interface PlaybackPosition {
  sessionId: SessionId;
  sampleIndex: number;
  totalSampleCount: number;
}

export interface PlaybackListener {
  onPosition(position: PlaybackPosition): void;
  onCompleted(sessionId: SessionId): void;
  onFailure(sessionId: SessionId, message: string): void;
}

export interface AudioPlaybackPort {
  play(sessionId: SessionId, fromSampleIndex: number, listener: PlaybackListener): Promise<OperationResult<void>>;
  pause(sessionId: SessionId): Promise<OperationResult<void>>;
  stop(sessionId: SessionId): Promise<OperationResult<void>>;
  seek(sessionId: SessionId, sampleIndex: number): Promise<OperationResult<void>>;
}
