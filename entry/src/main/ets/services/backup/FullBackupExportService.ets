import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { BusinessError, zlib } from '@kit.BasicServicesKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import {
  BACKUP_FORMAT_NAME,
  BACKUP_MANIFEST_PATH,
  BACKUP_SCHEMA_VERSION,
  BackupPayloadEntry,
  BackupPayloadKind,
  FullBackupManifest,
  validateFullBackupManifest
} from '../../domain/backup/BackupModel';
import { ArchiveIndexRecord, ArchiveState } from '../../domain/archive/ArchiveModel';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';
import { encodeUserSettingsJson } from '../../domain/settings/SettingsModel';
import { ArchiveRecoveryService } from '../archive/recovery/ArchiveRecoveryService';
import { HarmonySettingsRepository } from '../settings/HarmonySettingsRepository';
import {
  backupPathExists,
  copyBackupFile,
  ensureBackupDirectory,
  joinBackupPath,
  removeBackupPathQuietly,
  writeBackupTextFile
} from './BackupFileSupport';
import { sha256File } from './FileSha256';
import { FullBackupExportReceipt, FullBackupProgressListener } from './FullBackupTypes';

const ARCHIVE_FILE_NAMES: string[] = ['manifest.json', 'audio.wav', 'pitch.jsonl', 'waveform.bin'];

function archivePayloadKind(fileName: string): BackupPayloadKind {
  if (fileName === 'manifest.json') {
    return BackupPayloadKind.ARCHIVE_MANIFEST;
  }
  if (fileName === 'audio.wav') {
    return BackupPayloadKind.ARCHIVE_AUDIO;
  }
  if (fileName === 'pitch.jsonl') {
    return BackupPayloadKind.ARCHIVE_PITCH;
  }
  return BackupPayloadKind.ARCHIVE_WAVEFORM;
}

/** Creates a self-describing ZIP without ever including the rebuildable RDB database. */
export class FullBackupExportService {
  private readonly context: common.UIAbilityContext;
  private readonly settingsRepository: HarmonySettingsRepository;
  private exporting: boolean = false;

  constructor(context: common.UIAbilityContext) {
    this.context = context;
    this.settingsRepository = new HarmonySettingsRepository(context);
  }

  async exportBackup(listener?: FullBackupProgressListener): Promise<OperationResult<FullBackupExportReceipt>> {
    if (this.exporting) {
      return failure<FullBackupExportReceipt>(this.error(AppErrorCode.DEVICE_BUSY, 'exportBackup',
        '已有完整备份正在导出，请稍候'));
    }
    this.exporting = true;
    const operationId: string = util.generateRandomUUID();
    const stagingDirectory: string = this.context.tempDir + '/full-backup-stage-' + operationId;
    const zipPath: string = this.context.tempDir + '/full-backup-' + operationId + '.zip';
    try {
      this.notify(listener, '正在收集本地存档…');
      ensureBackupDirectory(stagingDirectory);
      const entries: BackupPayloadEntry[] = [];
      const recovery = new ArchiveRecoveryService(this.context.filesDir).scan();
      if (!recovery.ok || recovery.value === undefined) {
        return failure<FullBackupExportReceipt>(recovery.error === undefined ?
          this.error(AppErrorCode.FILE_IO, 'exportBackup', '无法扫描本地存档') : recovery.error);
      }
      const readyRecords: ArchiveIndexRecord[] = recovery.value.records
        .filter((record: ArchiveIndexRecord): boolean => record.state === ArchiveState.READY)
        .sort((left: ArchiveIndexRecord, right: ArchiveIndexRecord): number => left.id.localeCompare(right.id));
      for (let recordIndex: number = 0; recordIndex < readyRecords.length; recordIndex++) {
        const record: ArchiveIndexRecord = readyRecords[recordIndex];
        this.notify(listener, '正在打包存档 ' + (recordIndex + 1).toString() + '/' +
          readyRecords.length.toString() + '…');
        for (let fileIndex: number = 0; fileIndex < ARCHIVE_FILE_NAMES.length; fileIndex++) {
          const fileName: string = ARCHIVE_FILE_NAMES[fileIndex];
          const relativePath: string = 'sessions/' + record.id.toLowerCase() + '/' + fileName;
          await this.stagePayload(this.context.filesDir + '/' + relativePath,
            stagingDirectory, relativePath, archivePayloadKind(fileName), entries);
        }
      }

      this.notify(listener, '正在收集自编曲与设置…');
      const scoreCount: number = await this.stageUserScores(stagingDirectory, entries);
      const settingsResult = await this.settingsRepository.read();
      if (!settingsResult.ok || settingsResult.value === undefined) {
        return failure<FullBackupExportReceipt>(settingsResult.error === undefined ?
          this.error(AppErrorCode.FILE_IO, 'exportBackup', '无法读取待备份设置') : settingsResult.error);
      }
      const settingsJson: string | undefined = encodeUserSettingsJson(settingsResult.value);
      if (settingsJson === undefined) {
        return failure<FullBackupExportReceipt>(this.error(AppErrorCode.FILE_CORRUPT, 'exportBackup',
          '当前设置无法序列化'));
      }
      const settingsRelativePath: string = 'settings/settings.json';
      const settingsPath: string = joinBackupPath(stagingDirectory, settingsRelativePath);
      ensureBackupDirectory(stagingDirectory + '/settings');
      writeBackupTextFile(settingsPath, settingsJson + '\n');
      await this.appendEntry(settingsPath, settingsRelativePath, BackupPayloadKind.SETTINGS, entries);

      entries.sort((left: BackupPayloadEntry, right: BackupPayloadEntry): number =>
        left.path.localeCompare(right.path));
      const manifest: FullBackupManifest = {
        format: BACKUP_FORMAT_NAME,
        schemaVersion: BACKUP_SCHEMA_VERSION,
        createdAtEpochMs: Date.now(),
        entries: entries
      };
      const validation = validateFullBackupManifest(manifest);
      if (!validation.valid) {
        return failure<FullBackupExportReceipt>(this.error(AppErrorCode.FILE_CORRUPT, 'exportBackup',
          '生成的备份清单无效：' + validation.reason));
      }
      writeBackupTextFile(joinBackupPath(stagingDirectory, BACKUP_MANIFEST_PATH),
        JSON.stringify(manifest) + '\n');

      this.notify(listener, '正在压缩完整备份…');
      const options: zlib.Options = {
        level: zlib.CompressLevel.COMPRESS_LEVEL_DEFAULT_COMPRESSION,
        memLevel: zlib.MemLevel.MEM_LEVEL_DEFAULT,
        strategy: zlib.CompressStrategy.COMPRESS_STRATEGY_DEFAULT_STRATEGY,
        keepTopLevelFolder: false
      };
      await zlib.compressFile(stagingDirectory, zipPath, options);
      const zipStat = fileIo.statSync(zipPath);
      if (!zipStat.isFile() || zipStat.size <= 0) {
        return failure<FullBackupExportReceipt>(this.error(AppErrorCode.FILE_IO, 'exportBackup',
          '完整备份 ZIP 生成失败'));
      }

      this.notify(listener, '请选择完整备份保存位置…');
      const fileName: string = this.backupFileName(manifest.createdAtEpochMs);
      const saveOptions = new picker.DocumentSaveOptions();
      saveOptions.newFileNames = [fileName];
      saveOptions.fileSuffixChoices = ['ZIP 备份|.zip'];
      const uris: string[] = await new picker.DocumentViewPicker(this.context).save(saveOptions);
      if (uris.length === 0 || uris[0].length === 0) {
        return failure<FullBackupExportReceipt>(this.error(AppErrorCode.CANCELLED, 'exportBackup',
          '已取消完整备份导出'));
      }
      const copied: number = copyBackupFile(zipPath, uris[0]);
      if (copied !== zipStat.size) {
        return failure<FullBackupExportReceipt>(this.error(AppErrorCode.FILE_IO, 'exportBackup',
          '写入目标位置的 ZIP 长度不一致'));
      }
      let payloadByteLength: number = 0;
      for (let index: number = 0; index < entries.length; index++) {
        payloadByteLength += entries[index].byteLength;
      }
      return success<FullBackupExportReceipt>({
        fileName: fileName,
        archiveCount: readyRecords.length,
        scoreCount: scoreCount,
        payloadByteLength: payloadByteLength,
        zipByteLength: zipStat.size
      });
    } catch (err) {
      return failure<FullBackupExportReceipt>(this.fromException('exportBackup', '导出完整备份失败', err));
    } finally {
      removeBackupPathQuietly(stagingDirectory);
      removeBackupPathQuietly(zipPath);
      this.exporting = false;
    }
  }

  private async stageUserScores(stagingDirectory: string, entries: BackupPayloadEntry[]): Promise<number> {
    const sourceRoot: string = this.context.filesDir + '/scores';
    if (!backupPathExists(sourceRoot)) {
      return 0;
    }
    const names: string[] = fileIo.listFileSync(sourceRoot).sort();
    let count: number = 0;
    for (let index: number = 0; index < names.length; index++) {
      const name: string = names[index];
      if (!/^[^/\\]+\.json$/.test(name)) {
        continue;
      }
      const sourcePath: string = sourceRoot + '/' + name;
      const stat = fileIo.lstatSync(sourcePath);
      if (!stat.isFile() || stat.isSymbolicLink()) {
        continue;
      }
      await this.stagePayload(sourcePath, stagingDirectory, 'scores/' + name,
        BackupPayloadKind.USER_SCORE, entries);
      count += 1;
    }
    return count;
  }

  private async stagePayload(sourcePath: string, stagingDirectory: string, relativePath: string,
    kind: BackupPayloadKind, entries: BackupPayloadEntry[]): Promise<void> {
    const separator: number = relativePath.lastIndexOf('/');
    if (separator > 0) {
      ensureBackupDirectory(joinBackupPath(stagingDirectory, relativePath.substring(0, separator)));
    }
    const destinationPath: string = joinBackupPath(stagingDirectory, relativePath);
    const copied: number = copyBackupFile(sourcePath, destinationPath);
    const sourceSize: number = fileIo.statSync(sourcePath).size;
    if (copied !== sourceSize) {
      throw new Error('Backup payload copy length mismatch');
    }
    await this.appendEntry(destinationPath, relativePath, kind, entries);
  }

  private async appendEntry(path: string, relativePath: string, kind: BackupPayloadKind,
    entries: BackupPayloadEntry[]): Promise<void> {
    const digest = await sha256File(path);
    entries.push({
      path: relativePath,
      kind: kind,
      byteLength: digest.byteLength,
      sha256: digest.sha256
    });
  }

  private backupFileName(epochMs: number): string {
    const date: Date = new Date(epochMs);
    const two = (value: number): string => value < 10 ? '0' + value.toString() : value.toString();
    return '知唱完整备份-' + date.getFullYear().toString() + two(date.getMonth() + 1) +
      two(date.getDate()) + '-' + two(date.getHours()) + two(date.getMinutes()) + two(date.getSeconds()) + '.zip';
  }

  private notify(listener: FullBackupProgressListener | undefined, message: string): void {
    if (listener !== undefined) {
      listener.onProgress(message);
    }
  }

  private fromException(operation: string, fallback: string, err: Object): AppError {
    const businessError: BusinessError = err as BusinessError;
    if (businessError.code === 201 || businessError.code === 13900012) {
      return this.error(AppErrorCode.PERMISSION_DENIED, operation, '没有权限读写完整备份位置', businessError.code);
    }
    if (businessError.code === 13900024 || businessError.code === 13900025 ||
      businessError.code === 13900041) {
      return this.error(AppErrorCode.STORAGE_FULL, operation, '存储空间不足，无法生成完整备份',
        businessError.code);
    }
    const detail: string = businessError.message === undefined || businessError.message.length === 0 ?
      '' : '：' + businessError.message;
    return this.error(AppErrorCode.FILE_IO, operation, fallback + detail, businessError.code);
  }

  private error(code: AppErrorCode, operation: string, message: string, causeCode?: number): AppError {
    const error: AppError = { code: code, operation: operation, message: message, recoverable: true };
    if (causeCode !== undefined) {
      error.causeCode = causeCode;
    }
    return error;
  }
}
