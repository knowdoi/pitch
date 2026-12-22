import {
  ArchiveManifest,
  ArchiveSourceMode,
  ArchiveState
} from '../../../domain/archive/ArchiveModel';
import { validateArchiveManifest } from '../../../domain/archive/ArchiveValidation';
import { PCM16_WAV_HEADER_SIZE, readPcm16WavInfo } from '../../../domain/archive/Pcm16Wav';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../../domain/common/OperationResult';

export enum ArchiveDirectoryKind {
  ARCHIVE = 'ARCHIVE',
  PENDING = 'PENDING',
  RESERVED = 'RESERVED',
  INVALID = 'INVALID'
}

function recoveryError(code: AppErrorCode, operation: string, message: string): AppError {
  return {
    code: code,
    operation: operation,
    message: message,
    recoverable: true
  };
}

function isRecord(value: Object): boolean {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function isUuid(value: string): boolean {
  return /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-[89aAbB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$/.test(value);
}

export function classifyArchiveDirectoryName(name: string): ArchiveDirectoryKind {
  if (name.startsWith('.pending-')) {
    return ArchiveDirectoryKind.PENDING;
  }
  const lower: string = name.toLowerCase();
  if (name.startsWith('.') || lower === 'trash' || lower === 'recycle' ||
    lower === 'recovery' || lower === 'lost+found') {
    return ArchiveDirectoryKind.RESERVED;
  }
  return isUuid(name) ? ArchiveDirectoryKind.ARCHIVE : ArchiveDirectoryKind.INVALID;
}

/** Parses unknown JSON without letting missing or mistyped fields reach manifest validation. */
export function parseArchiveManifestJson(jsonText: string): OperationResult<ArchiveManifest> {
  let value: Record<string, Object>;
  try {
    value = JSON.parse(jsonText) as Record<string, Object>;
  } catch (_error) {
    return failure<ArchiveManifest>(recoveryError(AppErrorCode.FILE_CORRUPT, 'parseManifest',
      'manifest.json 不是合法 JSON'));
  }
  if (!isRecord(value)) {
    return failure<ArchiveManifest>(recoveryError(AppErrorCode.FILE_CORRUPT, 'parseManifest',
      'manifest.json 根节点必须是对象'));
  }

  const schemaVersion: Object = value['schemaVersion'];
  const id: Object = value['id'];
  const title: Object = value['title'];
  const createdAtEpochMs: Object = value['createdAtEpochMs'];
  const updatedAtEpochMs: Object = value['updatedAtEpochMs'];
  const state: Object = value['state'];
  const sourceMode: Object = value['sourceMode'];
  const sampleRateHz: Object = value['sampleRateHz'];
  const channelCount: Object = value['channelCount'];
  const bitDepth: Object = value['bitDepth'];
  const sampleCount: Object = value['sampleCount'];
  const durationMs: Object = value['durationMs'];
  const audioRelativePath: Object = value['audioRelativePath'];
  const pitchRelativePath: Object = value['pitchRelativePath'];
  const waveformRelativePath: Object = value['waveformRelativePath'];
  const audioByteLength: Object = value['audioByteLength'];
  const pitchComplete: Object = value['pitchComplete'];
  if (typeof schemaVersion !== 'number' || typeof id !== 'string' || typeof title !== 'string' ||
    typeof createdAtEpochMs !== 'number' || typeof updatedAtEpochMs !== 'number' ||
    typeof state !== 'string' || typeof sourceMode !== 'string' || typeof sampleRateHz !== 'number' ||
    typeof channelCount !== 'number' || typeof bitDepth !== 'number' || typeof sampleCount !== 'number' ||
    typeof durationMs !== 'number' || typeof audioRelativePath !== 'string' ||
    typeof pitchRelativePath !== 'string' || typeof waveformRelativePath !== 'string' ||
    typeof audioByteLength !== 'number' || typeof pitchComplete !== 'boolean') {
    return failure<ArchiveManifest>(recoveryError(AppErrorCode.FILE_CORRUPT, 'parseManifest',
      'manifest.json 缺少必要字段或字段类型错误'));
  }

  const manifest: ArchiveManifest = {
    schemaVersion: schemaVersion as number,
    id: id as string,
    title: title as string,
    createdAtEpochMs: createdAtEpochMs as number,
    updatedAtEpochMs: updatedAtEpochMs as number,
    state: state as ArchiveState,
    sourceMode: sourceMode as ArchiveSourceMode,
    sampleRateHz: sampleRateHz as number,
    channelCount: channelCount as number,
    bitDepth: bitDepth as number,
    sampleCount: sampleCount as number,
    durationMs: durationMs as number,
    audioRelativePath: audioRelativePath as string,
    pitchRelativePath: pitchRelativePath as string,
    waveformRelativePath: waveformRelativePath as string,
    audioByteLength: audioByteLength as number,
    pitchComplete: pitchComplete as boolean
  };
  const scoreId: Object = value['scoreId'];
  if (scoreId !== undefined) {
    if (typeof scoreId !== 'string') {
      return failure<ArchiveManifest>(recoveryError(AppErrorCode.FILE_CORRUPT, 'parseManifest',
        'manifest.json 的 scoreId 类型错误'));
    }
    manifest.scoreId = scoreId as string;
  }
  const audioSha256: Object = value['audioSha256'];
  if (audioSha256 !== undefined) {
    if (typeof audioSha256 !== 'string') {
      return failure<ArchiveManifest>(recoveryError(AppErrorCode.FILE_CORRUPT, 'parseManifest',
        'manifest.json 的 audioSha256 类型错误'));
    }
    manifest.audioSha256 = audioSha256 as string;
  }

  const validation = validateArchiveManifest(manifest);
  if (!validation.valid) {
    return failure<ArchiveManifest>(recoveryError(AppErrorCode.FILE_CORRUPT, 'parseManifest',
      'manifest.json 校验失败：' + validation.reason));
  }
  if (manifest.audioRelativePath !== 'audio.wav' || manifest.pitchRelativePath !== 'pitch.jsonl' ||
    manifest.waveformRelativePath !== 'waveform.bin') {
    return failure<ArchiveManifest>(recoveryError(AppErrorCode.FILE_CORRUPT, 'parseManifest',
      '存档文件名不符合当前版本约定'));
  }
  return success<ArchiveManifest>(manifest);
}

export function validateRecoveredArchiveAudio(manifest: ArchiveManifest, header: Uint8Array,
  totalByteLength: number): OperationResult<void> {
  if (header.length < PCM16_WAV_HEADER_SIZE || totalByteLength !== manifest.audioByteLength) {
    return failure<void>(recoveryError(AppErrorCode.FILE_CORRUPT, 'validateRecoveredAudio',
      'audio.wav 长度与 manifest 不一致'));
  }
  const info = readPcm16WavInfo(header, totalByteLength);
  if (info === undefined || info.sampleRateHz !== manifest.sampleRateHz ||
    info.channelCount !== manifest.channelCount || info.sampleCount !== manifest.sampleCount ||
    info.durationMs !== manifest.durationMs || manifest.bitDepth !== 16) {
    return failure<void>(recoveryError(AppErrorCode.FILE_CORRUPT, 'validateRecoveredAudio',
      'audio.wav 文件头与 manifest 不一致'));
  }
  return success<void>(undefined);
}
