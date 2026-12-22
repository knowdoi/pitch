import { SessionId } from '../audio/AudioFrame';

export enum CaptureState {
  IDLE = 'idle',
  REQUESTING_PERMISSION = 'requestingPermission',
  CAPTURING = 'capturing',
  STOPPING = 'stopping',
  FINALIZED = 'finalized',
  FAILED = 'failed'
}

export enum PlaybackState {
  IDLE = 'idle',
  PLAYING = 'playing',
  PAUSED = 'paused',
  STOPPED = 'stopped',
  FAILED = 'failed'
}

export enum TrainingState {
  IDLE = 'idle',
  RUNNING = 'running',
  STOPPING = 'stopping',
  COMPLETED = 'completed',
  FAILED = 'failed'
}

export interface SessionRef {
  sessionId: SessionId;
  startedAtEpochMs: number;
}

export interface SessionSnapshot {
  capture: CaptureState;
  playback: PlaybackState;
  training: TrainingState;
  activeCaptureId?: SessionId;
  activePlaybackId?: SessionId;
  activeTrainingId?: SessionId;
  lastError?: string;
}
