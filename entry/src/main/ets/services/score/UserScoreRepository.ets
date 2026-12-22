import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';
import {
  cloneScore,
  createEmptyUserScore,
  decodeUserScoreJson,
  encodeUserScoreJson,
  validateUserScore
} from '../../domain/score/MusicEditorModel';
import { Score } from '../../domain/score/ScoreModel';
import { ensureDirectory } from '../files/FileSystemSupport';

const MAX_SCORE_FILE_BYTES: number = 16 * 1024 * 1024;

function encodeUtf8(text: string): Uint8Array {
  return new util.TextEncoder().encodeInto(text);
}

/** Owns application-data JSON files under filesDir/scores. */
export class UserScoreRepository {
  private readonly rootDirectory: string;

  constructor(context: common.Context) {
    this.rootDirectory = context.filesDir + '/scores';
  }

  create(title: string = '未命名曲谱'): Score {
    return createEmptyUserScore(util.generateRandomUUID().toLowerCase(), title, Date.now());
  }

  list(): OperationResult<Score[]> {
    try {
      if (!this.pathExists(this.rootDirectory)) {
        return success<Score[]>([]);
      }
      const names: string[] = fileIo.listFileSync(this.rootDirectory).sort();
      const scores: Score[] = [];
      for (let index: number = 0; index < names.length; index++) {
        if (!/^[^/\\]+\.json$/.test(names[index])) {
          continue;
        }
        const path: string = this.rootDirectory + '/' + names[index];
        const stat = fileIo.lstatSync(path);
        if (!stat.isFile() || stat.isSymbolicLink() || stat.size <= 0 || stat.size > MAX_SCORE_FILE_BYTES) {
          continue;
        }
        const decoded = decodeUserScoreJson(fileIo.readTextSync(path));
        if (decoded.ok && decoded.value !== undefined) {
          scores.push(decoded.value);
        }
      }
      scores.sort((left: Score, right: Score): number => {
        const leftUpdated: number = left.updatedAtEpochMs === undefined ? 0 : left.updatedAtEpochMs;
        const rightUpdated: number = right.updatedAtEpochMs === undefined ? 0 : right.updatedAtEpochMs;
        if (leftUpdated !== rightUpdated) {
          return rightUpdated - leftUpdated;
        }
        return left.title.localeCompare(right.title);
      });
      return success<Score[]>(scores);
    } catch (err) {
      return failure<Score[]>(this.fromException('list', '无法读取自编曲列表', err));
    }
  }

  load(id: string): OperationResult<Score> {
    if (!this.validId(id)) {
      return failure<Score>(this.error(AppErrorCode.INVALID_INPUT, 'load', '曲谱 ID 无效'));
    }
    try {
      const path: string = this.scorePath(id);
      if (!this.pathExists(path)) {
        return failure<Score>(this.error(AppErrorCode.FILE_IO, 'load', '曲谱文件不存在'));
      }
      const stat = fileIo.statSync(path);
      if (!stat.isFile() || stat.size <= 0 || stat.size > MAX_SCORE_FILE_BYTES) {
        return failure<Score>(this.error(AppErrorCode.FILE_CORRUPT, 'load', '曲谱文件为空或过大'));
      }
      const decoded = decodeUserScoreJson(fileIo.readTextSync(path));
      if (!decoded.ok || decoded.value === undefined) {
        return failure<Score>(decoded.error === undefined ?
          this.error(AppErrorCode.FILE_CORRUPT, 'load', '曲谱文件无效') : decoded.error);
      }
      return success<Score>(decoded.value);
    } catch (err) {
      return failure<Score>(this.fromException('load', '无法打开自编曲', err));
    }
  }

  save(source: Score): OperationResult<Score> {
    const score: Score = cloneScore(source);
    score.updatedAtEpochMs = Date.now();
    if (score.createdAtEpochMs === undefined) {
      score.createdAtEpochMs = score.updatedAtEpochMs;
    }
    const validation = validateUserScore(score, true);
    const encoded: string | undefined = encodeUserScoreJson(score);
    if (!validation.ok || encoded === undefined || !this.validId(score.id)) {
      return failure<Score>(validation.error === undefined ?
        this.error(AppErrorCode.INVALID_INPUT, 'save', '曲谱内容无效') : validation.error);
    }
    try {
      this.ensureRoot();
      this.replaceAtomically(this.scorePath(score.id), encoded + '\n');
      return success<Score>(score);
    } catch (err) {
      return failure<Score>(this.fromException('save', '无法保存自编曲', err));
    }
  }

  saveCopy(source: Score, title?: string): OperationResult<Score> {
    const copy: Score = cloneScore(source);
    copy.id = util.generateRandomUUID().toLowerCase();
    copy.title = title === undefined || title.trim().length === 0 ? source.title + ' 副本' : title.trim();
    copy.createdAtEpochMs = Date.now();
    copy.updatedAtEpochMs = copy.createdAtEpochMs;
    for (let index: number = 0; index < copy.events.length; index++) {
      copy.events[index].id = util.generateRandomUUID().toLowerCase();
      if (copy.events[index].tupletGroupId !== undefined) {
        copy.events[index].tupletGroupId = 'copy-' + copy.id + '-' + index.toString();
      }
    }
    return this.save(copy);
  }

  delete(id: string): OperationResult<void> {
    if (!this.validId(id)) {
      return failure<void>(this.error(AppErrorCode.INVALID_INPUT, 'delete', '曲谱 ID 无效'));
    }
    try {
      const path: string = this.scorePath(id);
      if (this.pathExists(path)) {
        fileIo.unlinkSync(path);
      }
      return success<void>(undefined);
    } catch (err) {
      return failure<void>(this.fromException('delete', '无法删除自编曲', err));
    }
  }

  private replaceAtomically(path: string, text: string): void {
    const token: string = util.generateRandomUUID().toLowerCase();
    const temporaryPath: string = path + '.tmp-' + token;
    const backupPath: string = path + '.bak-' + token;
    let temporaryExists: boolean = false;
    let backupExists: boolean = false;
    try {
      const bytes: Uint8Array = encodeUtf8(text);
      const file: fileIo.File = fileIo.openSync(temporaryPath,
        fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      temporaryExists = true;
      try {
        let written: number = 0;
        while (written < bytes.byteLength) {
          const remaining: ArrayBuffer = bytes.buffer.slice(bytes.byteOffset + written,
            bytes.byteOffset + bytes.byteLength);
          const count: number = fileIo.writeSync(file.fd, remaining, { length: remaining.byteLength });
          if (count <= 0) {
            throw new Error('No score bytes written');
          }
          written += count;
        }
        fileIo.fsyncSync(file.fd);
      } finally {
        fileIo.closeSync(file);
      }
      if (this.pathExists(path)) {
        fileIo.renameSync(path, backupPath);
        backupExists = true;
      }
      fileIo.renameSync(temporaryPath, path);
      temporaryExists = false;
      if (backupExists) {
        fileIo.unlinkSync(backupPath);
        backupExists = false;
      }
    } catch (err) {
      if (backupExists && !this.pathExists(path) && this.pathExists(backupPath)) {
        try {
          fileIo.renameSync(backupPath, path);
          backupExists = false;
        } catch (_rollbackError) {
        }
      }
      const businessError: BusinessError = err as BusinessError;
      throw new Error('Atomic score replacement failed: ' + businessError.message);
    } finally {
      if (temporaryExists && this.pathExists(temporaryPath)) {
        try {
          fileIo.unlinkSync(temporaryPath);
        } catch (_error) {
        }
      }
      if (backupExists && this.pathExists(backupPath) && this.pathExists(path)) {
        try {
          fileIo.unlinkSync(backupPath);
        } catch (_error) {
        }
      }
    }
  }

  private ensureRoot(): void {
    if (!this.pathExists(this.rootDirectory)) {
      ensureDirectory(this.rootDirectory);
    }
  }

  private scorePath(id: string): string {
    return this.rootDirectory + '/' + id.toLowerCase() + '.json';
  }

  private validId(id: string): boolean {
    return /^[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}$/.test(id);
  }

  private pathExists(path: string): boolean {
    try {
      fileIo.statSync(path);
      return true;
    } catch (_error) {
      return false;
    }
  }

  private fromException(operation: string, message: string, err: Object): AppError {
    const businessError: BusinessError = err as BusinessError;
    return this.error(AppErrorCode.FILE_IO, operation, message, businessError.code);
  }

  private error(code: AppErrorCode, operation: string, message: string,
    causeCode?: number): AppError {
    const result: AppError = {
      code: code,
      operation: 'UserScoreRepository.' + operation,
      message: message,
      recoverable: true
    };
    if (causeCode !== undefined) {
      result.causeCode = causeCode;
    }
    return result;
  }
}
