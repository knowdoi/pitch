export const BACKUP_FORMAT_NAME: string = 'ZHICHANG_FULL_BACKUP';
export const BACKUP_SCHEMA_VERSION: number = 1;
export const BACKUP_MANIFEST_PATH: string = 'backup-manifest.json';

export const DEFAULT_MAX_BACKUP_COMPRESSED_BYTES: number = 2 * 1024 * 1024 * 1024;
export const DEFAULT_MAX_BACKUP_EXPANDED_BYTES: number = 8 * 1024 * 1024 * 1024;
export const DEFAULT_MAX_BACKUP_ENTRY_BYTES: number = 2 * 1024 * 1024 * 1024;
export const DEFAULT_MAX_BACKUP_ENTRY_COUNT: number = 10000;
export const DEFAULT_MAX_BACKUP_PATH_LENGTH: number = 240;

export enum BackupPayloadKind {
  ARCHIVE_MANIFEST = 'ARCHIVE_MANIFEST',
  ARCHIVE_AUDIO = 'ARCHIVE_AUDIO',
  ARCHIVE_PITCH = 'ARCHIVE_PITCH',
  ARCHIVE_WAVEFORM = 'ARCHIVE_WAVEFORM',
  USER_SCORE = 'USER_SCORE',
  SETTINGS = 'SETTINGS'
}

export interface BackupPayloadEntry {
  path: string;
  kind: BackupPayloadKind;
  byteLength: number;
  sha256: string;
}

export interface FullBackupManifest {
  format: string;
  schemaVersion: number;
  createdAtEpochMs: number;
  entries: BackupPayloadEntry[];
}

export interface BackupSecurityLimits {
  maxCompressedBytes: number;
  maxExpandedBytes: number;
  maxEntryBytes: number;
  maxEntryCount: number;
  maxPathLength: number;
}

export interface BackupImportOptions {
  restoreSettings: boolean;
}

export interface BackupArchiveIdMapping {
  sourceArchiveId: string;
  targetArchiveId: string;
}

export interface BackupImportPlan {
  archiveMappings: BackupArchiveIdMapping[];
  restoreSettings: boolean;
  settingsEntryPath?: string;
}

export interface BackupValidation {
  valid: boolean;
  reason: string;
}

export function defaultBackupSecurityLimits(): BackupSecurityLimits {
  return {
    maxCompressedBytes: DEFAULT_MAX_BACKUP_COMPRESSED_BYTES,
    maxExpandedBytes: DEFAULT_MAX_BACKUP_EXPANDED_BYTES,
    maxEntryBytes: DEFAULT_MAX_BACKUP_ENTRY_BYTES,
    maxEntryCount: DEFAULT_MAX_BACKUP_ENTRY_COUNT,
    maxPathLength: DEFAULT_MAX_BACKUP_PATH_LENGTH
  };
}

/** Settings are never restored unless the user explicitly opts in. */
export function defaultBackupImportOptions(): BackupImportOptions {
  return { restoreSettings: false };
}

export function isBackupUuid(value: string): boolean {
  return /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-[89aAbB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$/.test(value);
}

export function isSafeBackupRelativePath(path: string,
  maxPathLength: number = DEFAULT_MAX_BACKUP_PATH_LENGTH): boolean {
  if (path.length === 0 || path.length > maxPathLength || path.indexOf('\0') >= 0 ||
    path.startsWith('/') || path.startsWith('\\') || path.indexOf('\\') >= 0 ||
    /^[a-zA-Z]:/.test(path)) {
    return false;
  }
  const parts: string[] = path.split('/');
  for (let index: number = 0; index < parts.length; index++) {
    const part: string = parts[index];
    if (part.length === 0 || part === '.' || part === '..') {
      return false;
    }
  }
  return true;
}

export function isDatabaseBackupPath(path: string): boolean {
  const lower: string = path.toLowerCase();
  const parts: string[] = lower.split('/');
  for (let index: number = 0; index < parts.length; index++) {
    if (parts[index] === 'database' || parts[index] === 'databases' || parts[index] === 'rdb') {
      return true;
    }
  }
  return lower.endsWith('.db') || lower.endsWith('.db-shm') || lower.endsWith('.db-wal') ||
    lower.endsWith('.sqlite') || lower.endsWith('.sqlite3') || lower.endsWith('.rdb');
}

function validKind(kind: BackupPayloadKind): boolean {
  return kind === BackupPayloadKind.ARCHIVE_MANIFEST || kind === BackupPayloadKind.ARCHIVE_AUDIO ||
    kind === BackupPayloadKind.ARCHIVE_PITCH || kind === BackupPayloadKind.ARCHIVE_WAVEFORM ||
    kind === BackupPayloadKind.USER_SCORE || kind === BackupPayloadKind.SETTINGS;
}

function expectedArchiveKind(fileName: string): BackupPayloadKind | undefined {
  if (fileName === 'manifest.json') {
    return BackupPayloadKind.ARCHIVE_MANIFEST;
  }
  if (fileName === 'audio.wav') {
    return BackupPayloadKind.ARCHIVE_AUDIO;
  }
  if (fileName === 'pitch.jsonl') {
    return BackupPayloadKind.ARCHIVE_PITCH;
  }
  if (fileName === 'waveform.bin') {
    return BackupPayloadKind.ARCHIVE_WAVEFORM;
  }
  return undefined;
}

export function validateFullBackupManifest(manifest: FullBackupManifest,
  limits: BackupSecurityLimits = defaultBackupSecurityLimits()): BackupValidation {
  if (manifest.format !== BACKUP_FORMAT_NAME || manifest.schemaVersion !== BACKUP_SCHEMA_VERSION ||
    !Number.isSafeInteger(manifest.createdAtEpochMs) || manifest.createdAtEpochMs < 0 ||
    !Array.isArray(manifest.entries) || manifest.entries.length > limits.maxEntryCount) {
    return { valid: false, reason: '备份格式、版本、时间或成员数量无效' };
  }

  const paths: Set<string> = new Set<string>();
  const archiveMasks: Map<string, number> = new Map<string, number>();
  let totalBytes: number = 0;
  let settingsCount: number = 0;
  for (let index: number = 0; index < manifest.entries.length; index++) {
    const entry: BackupPayloadEntry = manifest.entries[index];
    const foldedPath: string = entry.path.toLowerCase();
    if (!isSafeBackupRelativePath(entry.path, limits.maxPathLength) || isDatabaseBackupPath(entry.path) ||
      paths.has(foldedPath) || !validKind(entry.kind) || !Number.isSafeInteger(entry.byteLength) ||
      entry.byteLength < 0 || entry.byteLength > limits.maxEntryBytes ||
      !/^[0-9a-fA-F]{64}$/.test(entry.sha256)) {
      return { valid: false, reason: '备份成员路径、类型、大小或摘要无效' };
    }
    paths.add(foldedPath);
    totalBytes += entry.byteLength;
    if (!Number.isSafeInteger(totalBytes) || totalBytes > limits.maxExpandedBytes) {
      return { valid: false, reason: '备份展开大小超过安全上限' };
    }

    const parts: string[] = entry.path.split('/');
    if (entry.kind === BackupPayloadKind.SETTINGS) {
      settingsCount += 1;
      if (entry.path !== 'settings/settings.json' || settingsCount > 1) {
        return { valid: false, reason: '备份设置成员位置或数量无效' };
      }
      continue;
    }
    if (entry.kind === BackupPayloadKind.USER_SCORE) {
      if (parts.length !== 2 || parts[0] !== 'scores' || !parts[1].endsWith('.json')) {
        return { valid: false, reason: '自编曲成员路径无效' };
      }
      continue;
    }
    if (parts.length !== 3 || parts[0] !== 'sessions' || !isBackupUuid(parts[1])) {
      return { valid: false, reason: '录音存档成员路径无效' };
    }
    const expected: BackupPayloadKind | undefined = expectedArchiveKind(parts[2]);
    if (expected === undefined || expected !== entry.kind) {
      return { valid: false, reason: '录音存档成员文件名与类型不匹配' };
    }
    let mask: number = archiveMasks.get(parts[1].toLowerCase()) === undefined ? 0 :
      archiveMasks.get(parts[1].toLowerCase()) as number;
    if (entry.kind === BackupPayloadKind.ARCHIVE_MANIFEST) {
      mask |= 1;
    } else if (entry.kind === BackupPayloadKind.ARCHIVE_AUDIO) {
      mask |= 2;
    } else if (entry.kind === BackupPayloadKind.ARCHIVE_PITCH) {
      mask |= 4;
    } else if (entry.kind === BackupPayloadKind.ARCHIVE_WAVEFORM) {
      mask |= 8;
    }
    archiveMasks.set(parts[1].toLowerCase(), mask);
  }

  const archiveIds: string[] = Array.from(archiveMasks.keys());
  for (let index: number = 0; index < archiveIds.length; index++) {
    if (archiveMasks.get(archiveIds[index]) !== 15) {
      return { valid: false, reason: '录音存档成员不完整' };
    }
  }
  return { valid: true, reason: '' };
}

export function sourceArchiveIds(manifest: FullBackupManifest): string[] {
  const values: Set<string> = new Set<string>();
  for (let index: number = 0; index < manifest.entries.length; index++) {
    const parts: string[] = manifest.entries[index].path.split('/');
    if (parts.length === 3 && parts[0] === 'sessions' && isBackupUuid(parts[1])) {
      values.add(parts[1].toLowerCase());
    }
  }
  return Array.from(values.values()).sort();
}

export function buildBackupImportPlan(manifest: FullBackupManifest, targetArchiveIds: string[],
  options: BackupImportOptions = defaultBackupImportOptions()): BackupImportPlan | undefined {
  const validation: BackupValidation = validateFullBackupManifest(manifest);
  const sources: string[] = sourceArchiveIds(manifest);
  if (!validation.valid || sources.length !== targetArchiveIds.length) {
    return undefined;
  }
  const targetSet: Set<string> = new Set<string>();
  const mappings: BackupArchiveIdMapping[] = [];
  for (let index: number = 0; index < sources.length; index++) {
    const target: string = targetArchiveIds[index].toLowerCase();
    if (!isBackupUuid(target) || target === sources[index] || targetSet.has(target)) {
      return undefined;
    }
    targetSet.add(target);
    mappings.push({ sourceArchiveId: sources[index], targetArchiveId: target });
  }
  const plan: BackupImportPlan = {
    archiveMappings: mappings,
    restoreSettings: options.restoreSettings
  };
  if (options.restoreSettings) {
    for (let index: number = 0; index < manifest.entries.length; index++) {
      if (manifest.entries[index].kind === BackupPayloadKind.SETTINGS) {
        plan.settingsEntryPath = manifest.entries[index].path;
        break;
      }
    }
  }
  return plan;
}
