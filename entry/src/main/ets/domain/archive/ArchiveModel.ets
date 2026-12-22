import { SessionId } from '../audio/AudioFrame';

export const ARCHIVE_SCHEMA_VERSION: number = 1;

export enum ArchiveState {
  WORKING = 'WORKING',
  READY = 'READY',
  INCOMPLETE = 'INCOMPLETE',
  DELETING = 'DELETING'
}

export enum ArchiveSourceMode {
  FREE_RECORDING = 'FREE_RECORDING',
  TRAINING_RECORDING = 'TRAINING_RECORDING',
  IMPORTED_BACKUP = 'IMPORTED_BACKUP'
}

export enum ArchiveSortField {
  CREATED_AT = 'createdAt',
  UPDATED_AT = 'updatedAt',
  TITLE = 'title',
  DURATION = 'duration'
}

/** Authoritative per-archive metadata; database rows are rebuildable indexes. */
export interface ArchiveManifest {
  schemaVersion: number;
  id: SessionId;
  title: string;
  createdAtEpochMs: number;
  updatedAtEpochMs: number;
  state: ArchiveState;
  sourceMode: ArchiveSourceMode;
  sampleRateHz: number;
  channelCount: number;
  bitDepth: number;
  sampleCount: number;
  durationMs: number;
  audioRelativePath: string;
  pitchRelativePath: string;
  waveformRelativePath: string;
  audioByteLength: number;
  audioSha256?: string;
  scoreId?: string;
  pitchComplete: boolean;
}

/** SQLite/RDB projection. It may always be rebuilt from a valid manifest. */
export interface ArchiveIndexRecord {
  id: SessionId;
  title: string;
  createdAtEpochMs: number;
  updatedAtEpochMs: number;
  durationMs: number;
  sampleRateHz: number;
  channelCount: number;
  bitDepth: number;
  sampleCount: number;
  sourceMode: ArchiveSourceMode;
  scoreId?: string;
  relativeDirectory: string;
  audioByteLength: number;
  audioSha256?: string;
  state: ArchiveState;
}

export interface ArchiveQuery {
  text?: string;
  sourceMode?: ArchiveSourceMode;
  scoreId?: string;
  sortBy: ArchiveSortField;
  descending: boolean;
  limit: number;
  offset: number;
}
