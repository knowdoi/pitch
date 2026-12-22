import { ArchiveManifest, ARCHIVE_SCHEMA_VERSION, ArchiveSourceMode, ArchiveState } from './ArchiveModel';
import { pcm16DataByteLength, pcm16DurationMs } from './Pcm16Wav';

export interface ManifestValidationResult {
  valid: boolean;
  reason: string;
}

function isSafeRelativePath(path: string): boolean {
  if (path.length === 0 || path.charAt(0) === '/' || path.indexOf('\\') >= 0 ||
    path.indexOf(':') >= 0) {
    return false;
  }
  const segments: string[] = path.split('/');
  for (let index: number = 0; index < segments.length; index++) {
    if (segments[index].length === 0 || segments[index] === '.' || segments[index] === '..') {
      return false;
    }
  }
  return true;
}

function invalid(reason: string): ManifestValidationResult {
  const result: ManifestValidationResult = { valid: false, reason: reason };
  return result;
}

function isUuid(value: string): boolean {
  return /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-[89aAbB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$/.test(value);
}

export function validateArchiveManifest(manifest: ArchiveManifest): ManifestValidationResult {
  if (manifest.schemaVersion !== ARCHIVE_SCHEMA_VERSION) {
    return invalid('unsupported-schema');
  }
  if (!isUuid(manifest.id)) {
    return invalid('invalid-id');
  }
  if (manifest.title.trim().length === 0 || manifest.title.length > 200) {
    return invalid('invalid-title');
  }
  if (!Number.isSafeInteger(manifest.createdAtEpochMs) || manifest.createdAtEpochMs < 0 ||
    !Number.isSafeInteger(manifest.updatedAtEpochMs) || manifest.updatedAtEpochMs < manifest.createdAtEpochMs) {
    return invalid('invalid-timestamps');
  }
  if (manifest.state !== ArchiveState.WORKING && manifest.state !== ArchiveState.READY &&
    manifest.state !== ArchiveState.INCOMPLETE && manifest.state !== ArchiveState.DELETING) {
    return invalid('invalid-state');
  }
  if (manifest.sourceMode !== ArchiveSourceMode.FREE_RECORDING &&
    manifest.sourceMode !== ArchiveSourceMode.TRAINING_RECORDING &&
    manifest.sourceMode !== ArchiveSourceMode.IMPORTED_BACKUP) {
    return invalid('invalid-source-mode');
  }
  if (!Number.isInteger(manifest.sampleRateHz) || manifest.sampleRateHz <= 0 ||
    manifest.channelCount !== 1 || manifest.bitDepth !== 16 ||
    !Number.isSafeInteger(manifest.sampleCount) || manifest.sampleCount < 0) {
    return invalid('invalid-audio-format');
  }
  const expectedDataLength: number = pcm16DataByteLength(manifest.sampleCount, manifest.channelCount);
  if (expectedDataLength < 0 || manifest.audioByteLength !== expectedDataLength + 44) {
    return invalid('invalid-audio-byte-length');
  }
  if (manifest.durationMs !== pcm16DurationMs(manifest.sampleCount, manifest.sampleRateHz)) {
    return invalid('invalid-duration');
  }
  if (!isSafeRelativePath(manifest.audioRelativePath) ||
    !isSafeRelativePath(manifest.pitchRelativePath) ||
    !isSafeRelativePath(manifest.waveformRelativePath)) {
    return invalid('unsafe-relative-path');
  }
  if (manifest.audioSha256 !== undefined && !/^[0-9a-fA-F]{64}$/.test(manifest.audioSha256)) {
    return invalid('invalid-audio-sha256');
  }
  if (manifest.scoreId !== undefined && manifest.scoreId.trim().length === 0) {
    return invalid('invalid-score-id');
  }
  const valid: ManifestValidationResult = { valid: true, reason: '' };
  return valid;
}
