import { fileIo } from '@kit.CoreFileKit';
import { ArchiveIndexRecord, ArchiveManifest } from '../../../domain/archive/ArchiveModel';
import { PCM16_WAV_HEADER_SIZE } from '../../../domain/archive/Pcm16Wav';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../../domain/common/OperationResult';
import { projectArchiveIndexRecord } from '../../database/ArchiveIndexProjection';
import {
  ArchiveDirectoryKind,
  classifyArchiveDirectoryName,
  parseArchiveManifestJson,
  validateRecoveredArchiveAudio
} from './ArchiveRecoveryModel';

const MAX_MANIFEST_BYTES: number = 1024 * 1024;

export enum ArchiveRecoveryIssueCode {
  PENDING_COMMIT = 'PENDING_COMMIT',
  RESERVED_DIRECTORY = 'RESERVED_DIRECTORY',
  INVALID_DIRECTORY = 'INVALID_DIRECTORY',
  MISSING_MANIFEST = 'MISSING_MANIFEST',
  INVALID_MANIFEST = 'INVALID_MANIFEST',
  ID_MISMATCH = 'ID_MISMATCH',
  MISSING_SIDECAR = 'MISSING_SIDECAR',
  INVALID_AUDIO = 'INVALID_AUDIO',
  FILE_IO = 'FILE_IO'
}

export interface ArchiveRecoveryIssue {
  directoryName: string;
  code: ArchiveRecoveryIssueCode;
  detail: string;
}

export interface ArchiveRecoveryScan {
  records: ArchiveIndexRecord[];
  issues: ArchiveRecoveryIssue[];
}

export interface ArchiveIndexRebuildPort {
  rebuild(records: ArchiveIndexRecord[]): Promise<OperationResult<void>>;
}

function recoveryError(message: string): AppError {
  return {
    code: AppErrorCode.FILE_IO,
    operation: 'scanArchives',
    message: message,
    recoverable: true
  };
}

/** Scans authoritative manifests and can atomically rebuild the derived RDB index. */
export class ArchiveRecoveryService {
  private readonly filesDirectory: string;

  constructor(filesDirectory: string) {
    this.filesDirectory = filesDirectory;
  }

  scan(): OperationResult<ArchiveRecoveryScan> {
    const sessionsRoot: string = this.filesDirectory + '/sessions';
    if (!this.pathExists(sessionsRoot)) {
      return success<ArchiveRecoveryScan>({ records: [], issues: [] });
    }
    let names: string[];
    try {
      names = fileIo.listFileSync(sessionsRoot);
    } catch (_error) {
      return failure<ArchiveRecoveryScan>(recoveryError('无法扫描本地存档目录'));
    }

    const records: ArchiveIndexRecord[] = [];
    const issues: ArchiveRecoveryIssue[] = [];
    for (let index: number = 0; index < names.length; index++) {
      this.scanEntry(sessionsRoot, names[index], records, issues);
    }
    return success<ArchiveRecoveryScan>({ records: records, issues: issues });
  }

  async rebuildIndex(index: ArchiveIndexRebuildPort): Promise<OperationResult<ArchiveRecoveryScan>> {
    const scanResult = this.scan();
    if (!scanResult.ok || scanResult.value === undefined) {
      return failure<ArchiveRecoveryScan>(scanResult.error === undefined ?
        recoveryError('无法扫描本地存档') : scanResult.error);
    }
    const rebuildResult = await index.rebuild(scanResult.value.records);
    if (!rebuildResult.ok) {
      return failure<ArchiveRecoveryScan>(rebuildResult.error === undefined ?
        recoveryError('无法根据 manifest 重建存档索引') : rebuildResult.error);
    }
    return success<ArchiveRecoveryScan>(scanResult.value);
  }

  private scanEntry(root: string, name: string, records: ArchiveIndexRecord[],
    issues: ArchiveRecoveryIssue[]): void {
    const kind: ArchiveDirectoryKind = classifyArchiveDirectoryName(name);
    if (kind === ArchiveDirectoryKind.PENDING) {
      issues.push(this.issue(name, ArchiveRecoveryIssueCode.PENDING_COMMIT,
        '发现未完成提交目录，已保留等待人工或后续恢复'));
      return;
    }
    if (kind === ArchiveDirectoryKind.RESERVED) {
      issues.push(this.issue(name, ArchiveRecoveryIssueCode.RESERVED_DIRECTORY,
        '保留目录不参与正常存档索引'));
      return;
    }
    if (kind === ArchiveDirectoryKind.INVALID) {
      issues.push(this.issue(name, ArchiveRecoveryIssueCode.INVALID_DIRECTORY,
        '目录名不是合法存档 UUID'));
      return;
    }

    const directory: string = root + '/' + name;
    try {
      const directoryStat = fileIo.statSync(directory);
      if (!directoryStat.isDirectory()) {
        issues.push(this.issue(name, ArchiveRecoveryIssueCode.INVALID_DIRECTORY,
          'UUID 条目不是目录'));
        return;
      }
      const manifestPath: string = directory + '/manifest.json';
      if (!this.pathExists(manifestPath)) {
        issues.push(this.issue(name, ArchiveRecoveryIssueCode.MISSING_MANIFEST,
          '存档目录缺少 manifest.json'));
        return;
      }
      const manifestStat = fileIo.statSync(manifestPath);
      if (!manifestStat.isFile() || manifestStat.size <= 0 || manifestStat.size > MAX_MANIFEST_BYTES) {
        issues.push(this.issue(name, ArchiveRecoveryIssueCode.INVALID_MANIFEST,
          'manifest.json 大小或类型无效'));
        return;
      }
      const manifestResult = parseArchiveManifestJson(fileIo.readTextSync(manifestPath));
      if (!manifestResult.ok || manifestResult.value === undefined) {
        issues.push(this.issue(name, ArchiveRecoveryIssueCode.INVALID_MANIFEST,
          manifestResult.error === undefined ? 'manifest.json 无效' : manifestResult.error.message));
        return;
      }
      const manifest: ArchiveManifest = manifestResult.value;
      if (manifest.id.toLowerCase() !== name.toLowerCase()) {
        issues.push(this.issue(name, ArchiveRecoveryIssueCode.ID_MISMATCH,
          '目录 UUID 与 manifest ID 不一致'));
        return;
      }
      if (!this.validRegularFile(directory + '/' + manifest.pitchRelativePath) ||
        !this.validRegularFile(directory + '/' + manifest.waveformRelativePath)) {
        issues.push(this.issue(name, ArchiveRecoveryIssueCode.MISSING_SIDECAR,
          '存档缺少 pitch.jsonl 或 waveform.bin'));
        return;
      }
      const audioValidation = this.validateAudioFile(directory + '/' + manifest.audioRelativePath, manifest);
      if (!audioValidation.ok) {
        issues.push(this.issue(name, ArchiveRecoveryIssueCode.INVALID_AUDIO,
          audioValidation.error === undefined ? 'audio.wav 无效' : audioValidation.error.message));
        return;
      }
      records.push(projectArchiveIndexRecord(manifest, 'sessions/' + name));
    } catch (_error) {
      issues.push(this.issue(name, ArchiveRecoveryIssueCode.FILE_IO, '读取存档目录失败'));
    }
  }

  private validateAudioFile(path: string, manifest: ArchiveManifest): OperationResult<void> {
    let file: fileIo.File | undefined;
    try {
      const stat = fileIo.statSync(path);
      if (!stat.isFile()) {
        return failure<void>(recoveryError('audio.wav 不是普通文件'));
      }
      file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      const header: Uint8Array = new Uint8Array(PCM16_WAV_HEADER_SIZE);
      const readLength: number = fileIo.readSync(file.fd, header.buffer, { length: PCM16_WAV_HEADER_SIZE });
      if (readLength !== PCM16_WAV_HEADER_SIZE) {
        return failure<void>(recoveryError('audio.wav 文件头不完整'));
      }
      return validateRecoveredArchiveAudio(manifest, header, stat.size);
    } catch (_error) {
      return failure<void>(recoveryError('无法读取 audio.wav'));
    } finally {
      if (file !== undefined) {
        try {
          fileIo.closeSync(file);
        } catch (_closeError) {
        }
      }
    }
  }

  private validRegularFile(path: string): boolean {
    try {
      return fileIo.statSync(path).isFile();
    } catch (_error) {
      return false;
    }
  }

  private pathExists(path: string): boolean {
    try {
      return fileIo.accessSync(path);
    } catch (_error) {
      return false;
    }
  }

  private issue(directoryName: string, code: ArchiveRecoveryIssueCode,
    detail: string): ArchiveRecoveryIssue {
    return { directoryName: directoryName, code: code, detail: detail };
  }
}
