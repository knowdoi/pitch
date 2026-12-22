export const SCORE_SCHEMA_VERSION: number = 1;

export enum ScoreOrigin {
  BUILT_IN = 'BUILT_IN',
  USER = 'USER'
}

export enum ScoreEventKind {
  NOTE = 'NOTE',
  REST = 'REST',
  CHORD_HINT = 'CHORD_HINT'
}

/** Musical semantics only; UI coordinates are never persisted as note identity. */
export interface ScoreEvent {
  id: string;
  kind: ScoreEventKind;
  startBeat: number;
  durationBeats: number;
  pitchSemitone?: number;
  /** 1-7 for notes and 0 for rests. pitchSemitone remains the playback source of truth. */
  scaleDegree?: number;
  octaveOffset?: number;
  accidental?: number;
  tieFromPrevious?: boolean;
  tupletGroupId?: string;
  dotted?: boolean;
  gracePitchSemitone?: number;
}

export interface Score {
  schemaVersion: number;
  id: string;
  title: string;
  origin: ScoreOrigin;
  sourcePosition?: number;
  bpm: number;
  beatsPerBar: number;
  beatUnit: number;
  keySignature?: string;
  createdAtEpochMs?: number;
  updatedAtEpochMs?: number;
  events: ScoreEvent[];
}

export interface CompiledAudioEvent {
  startMs: number;
  durationMs: number;
  pitches: number[];
  kind: ScoreEventKind;
}

export interface TargetPitchSegment {
  startMs: number;
  endMs: number;
  pitchSemitone: number;
  sourceEventId: string;
}

/** Both accompaniment and target line must be derived from this compilation. */
export interface CompiledScore {
  scoreId: string;
  totalDurationMs: number;
  audioEvents: CompiledAudioEvent[];
  targetSegments: TargetPitchSegment[];
}
