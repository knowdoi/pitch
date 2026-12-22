import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { BusinessError, zlib } from '@kit.BasicServicesKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import {
  BACKUP_MANIFEST_PATH,
  BackupArchiveIdMapping,
  BackupImportOptions,
  BackupImportPlan,
  BackupPayloadEntry,
  BackupPayloadKind,
  BackupSecurityLimits,
  buildBackupImportPlan,
  defaultBackupSecurityLimits,
  FullBackupManifest,
  validateFullBackupManifest
} from '../../domain/backup/BackupModel';
import {
  ArchiveIndexRecord,
  ArchiveManifest,
  ArchiveSourceMode,
  ArchiveState
} from '../../domain/archive/ArchiveModel';
import { validateArchiveManifest } from '../../domain/archive/ArchiveValidation';
import { PCM16_WAV_HEADER_SIZE } from '../../domain/archive/Pcm16Wav';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';
import { decodeUserScoreJson, encodeUserScoreJson } from '../../domain/score/MusicEditorModel';
import { Score } from '../../domain/score/ScoreModel';
import {
  decodeUserSettingsJson,
  DecodedUserSettings,
  SettingsDecodeKind
} from '../../domain/settings/SettingsModel';
import { UserSettings } from '../contracts/SettingsPort';
import {
  ArchiveIndexRebuildPort,
  ArchiveRecoveryService
} from '../archive/recovery/ArchiveRecoveryService';
import {
  parseArchiveManifestJson,
  validateRecoveredArchiveAudio
} from '../archive/recovery/ArchiveRecoveryModel';
import {
  readWaveformBinHeader,
  WAVEFORM_BIN_BUCKET_SIZE,
  WAVEFORM_BIN_HEADER_SIZE
} from '../archive/RecordingSidecarFormat';
import { ArchiveRdbIndex } from '../database/ArchiveRdbIndex';
import { HarmonySettingsRepository } from '../settings/HarmonySettingsRepository';
import {
  backupPathExists,
  copyBackupFile,
  ensureBackupDirectory,
  joinBackupPath,
  readBackupFileRange,
  removeBackupPathQuietly,
  writeBackupTextFile
} from './BackupFileSupport';
import { sha256File } from './FileSha256';
import { FullBackupImportReceipt, FullBackupProgressListener } from './FullBackupTypes';
import {
  inspectZipCentralDirectory,
  locateZipCentralDirectory,
  SafeZipEntry,
  ZipDirectoryLocation,
  ZipSafetyInspection,
  zipTailReadLength
} from './ZipSafetyInspector';

const MAX_BACKUP_MANIFEST_BYTES: number = 8 * 1024 * 1024;
const MAX_ARCHIVE_MANIFEST_BYTES: number = 1024 * 1024;
const MAX_USER_SCORE_BYTES: number = 16 * 1024 * 1024;
const MAX_PITCH_LINE_CHARS: number = 1024 * 1024;
const PITCH_READ_BUFFER_BYTES: number = 256 * 1024;
const MAX_SCORE_COLLISION_ATTEMPTS: number = 10000;

interface PreparedScoreImport {
  sourcePath: string;
  targetPath: string;
}

class ImportIndexAdapter implements ArchiveIndexRebuildPort {
  private readonly index: ArchiveRdbIndex;

  constructor(index: ArchiveRdbIndex) {
    this.index = index;
  }

  rebuild(records: ArchiveIndexRecord[]): Promise<OperationResult<void>> {
    return this.index.rebuild(records);
  }
}

/** Imports only after ZIP metadata, all hashes, and every archive sidecar have passed validation. */
export class FullBackupImportService {
  private readonly context: common.UIAbilityContext;
  private readonly settingsRepository: HarmonySettingsRepository;
  private importing: boolean = false;

  constructor(context: common.UIAbilityContext) {
    this.context = context;
    this.settingsRepository = new HarmonySettingsRepository(context);
  }

  async importBackup(options: BackupImportOptions,
    listener?: FullBackupProgressListener): Promise<OperationResult<FullBackupImportReceipt>> {
    if (this.importing) {
      return failure<FullBackupImportReceipt>(this.error(AppErrorCode.DEVICE_BUSY, 'importBackup',
        '已有完整备份正在导入，请稍候'));
    }
    this.importing = true;
    const limits: BackupSecurityLimits = defaultBackupSecurityLimits();
    const operationId: string = util.generateRandomUUID();
    const zipPath: string = this.context.tempDir + '/full-backup-import-' + operationId + '.zip';
    const extractionRoot: string = this.context.tempDir + '/full-backup-extract-' + operationId;
    const preparedRoot: string = this.context.tempDir + '/full-backup-prepared-' + operationId;
    const committedArchivePaths: string[] = [];
    const committedScorePaths: string[] = [];
    let mutationStarted: boolean = false;
    let archiveIndex: ArchiveRdbIndex | undefined;
    try {
      this.notify(listener, '请选择要导入的完整备份 ZIP…');
      const selectOptions = new picker.DocumentSelectOptions();
      selectOptions.maxSelectNumber = 1;
      selectOptions.fileSuffixFilters = ['ZIP 备份|.zip'];
      const uris: string[] = await new picker.DocumentViewPicker(this.context).select(selectOptions);
      if (uris.length === 0 || uris[0].length === 0) {
        return failure<FullBackupImportReceipt>(this.error(AppErrorCode.CANCELLED, 'importBackup',
          '已取消完整备份导入'));
      }

      this.notify(listener, '正在复制并预检 ZIP…');
      copyBackupFile(uris[0], zipPath, limits.maxCompressedBytes);
      const zipStat = fileIo.statSync(zipPath);
      if (!zipStat.isFile() || zipStat.size <= 0 || zipStat.size > limits.maxCompressedBytes) {
        return failure<FullBackupImportReceipt>(this.error(AppErrorCode.UNSUPPORTED_FORMAT, 'importBackup',
          'ZIP 文件为空或超过安全上限'));
      }
      const inspection: ZipSafetyInspection | undefined = this.preflightZip(zipPath, zipStat.size, limits);
      if (inspection === undefined || !inspection.safe) {
        const reason: string = inspection === undefined ? 'ZIP 尾部或中央目录无效' : inspection.reason;
        return failure<FullBackupImportReceipt>(this.error(AppErrorCode.UNSUPPORTED_FORMAT, 'importBackup',
          '拒绝导入不安全的 ZIP：' + reason));
      }

      this.notify(listener, '正在隔离目录中解压…');
      ensureBackupDirectory(extractionRoot);
      await zlib.decompressFile(zipPath, extractionRoot, {
        pathSeparatorStrategy: zlib.PathSeparatorStrategy.PATH_SEPARATOR_STRATEGY_DEFAULT
      });
      const actualFiles: string[] = [];
      this.collectRelativeFiles(extractionRoot, '', actualFiles);
      actualFiles.sort();
      const centralFiles: string[] = inspection.entries
        .filter((entry: SafeZipEntry): boolean => !entry.directory)
        .map((entry: SafeZipEntry): string => entry.path)
        .sort();
      if (!this.samePaths(actualFiles, centralFiles)) {
        return failure<FullBackupImportReceipt>(this.error(AppErrorCode.FILE_CORRUPT, 'importBackup',
          '解压后的成员与 ZIP 中央目录不一致'));
      }

      this.notify(listener, '正在校验备份清单与摘要…');
      const backupManifestPath: string = joinBackupPath(extractionRoot, BACKUP_MANIFEST_PATH);
      if (!backupPathExists(backupManifestPath) ||
        fileIo.statSync(backupManifestPath).size > MAX_BACKUP_MANIFEST_BYTES) {
        return failure<FullBackupImportReceipt>(this.error(AppErrorCode.FILE_CORRUPT, 'importBackup',
          'backup-manifest.json 缺失或过大'));
      }
      const manifest: FullBackupManifest | undefined = this.readFullBackupManifest(backupManifestPath);
      if (manifest === undefined) {
        return failure<FullBackupImportReceipt>(this.error(AppErrorCode.FILE_CORRUPT, 'importBackup',
          'backup-manifest.json 不是受支持的完整备份清单'));
      }
      const manifestValidation = validateFullBackupManifest(manifest, limits);
      if (!manifestValidation.valid) {
        return failure<FullBackupImportReceipt>(this.error(AppErrorCode.UNSUPPORTED_FORMAT, 'importBackup',
          '完整备份清单校验失败：' + manifestValidation.reason));
      }
      const expectedFiles: string[] = [BACKUP_MANIFEST_PATH];
      for (let index: number = 0; index < manifest.entries.length; index++) {
        expectedFiles.push(manifest.entries[index].path);
      }
      expectedFiles.sort();
      if (!this.samePaths(expectedFiles, centralFiles) ||
        !this.directoriesMatchExpectedFiles(inspection.entries, expectedFiles)) {
        return failure<FullBackupImportReceipt>(this.error(AppErrorCode.FILE_CORRUPT, 'importBackup',
          'ZIP 实际成员与完整备份清单不一致'));
      }
      const payloadByPath: Map<string, BackupPayloadEntry> = new Map<string, BackupPayloadEntry>();
      for (let index: number = 0; index < manifest.entries.length; index++) {
        const entry: BackupPayloadEntry = manifest.entries[index];
        const payloadPath: string = joinBackupPath(extractionRoot, entry.path);
        const stat = fileIo.lstatSync(payloadPath);
        if (!stat.isFile() || stat.isSymbolicLink() || stat.size !== entry.byteLength) {
          return failure<FullBackupImportReceipt>(this.error(AppErrorCode.FILE_CORRUPT, 'importBackup',
            '备份成员长度或文件类型无效：' + entry.path));
        }
        const digest = await sha256File(payloadPath);
        if (digest.byteLength !== entry.byteLength || digest.sha256 !== entry.sha256.toLowerCase()) {
          return failure<FullBackupImportReceipt>(this.error(AppErrorCode.FILE_CORRUPT, 'importBackup',
            '备份成员摘要不匹配：' + entry.path));
        }
        payloadByPath.set(entry.path, entry);
      }

      this.notify(listener, '正在校验录音、音高和波形侧车…');
      const sourceIds: string[] = this.sourceArchiveIds(manifest);
      const sourceManifests: Map<string, ArchiveManifest> = new Map<string, ArchiveManifest>();
      for (let index: number = 0; index < sourceIds.length; index++) {
        const sourceId: string = sourceIds[index];
        const archiveValidation = await this.validateArchivePayload(
          extractionRoot, sourceId, payloadByPath);
        if (!archiveValidation.ok || archiveValidation.value === undefined) {
          return failure<FullBackupImportReceipt>(archiveValidation.error === undefined ?
            this.error(AppErrorCode.FILE_CORRUPT, 'importBackup', '备份存档校验失败') : archiveValidation.error);
        }
        sourceManifests.set(sourceId, archiveValidation.value);
      }
      const scoreEntries: BackupPayloadEntry[] = manifest.entries.filter(
        (entry: BackupPayloadEntry): boolean => entry.kind === BackupPayloadKind.USER_SCORE);
      for (let index: number = 0; index < scoreEntries.length; index++) {
        if (!this.validateUserScore(joinBackupPath(extractionRoot, scoreEntries[index].path))) {
          return failure<FullBackupImportReceipt>(this.error(AppErrorCode.FILE_CORRUPT, 'importBackup',
            '自编曲 JSON 无效：' + scoreEntries[index].path));
        }
      }
      let restoredSettings: UserSettings | undefined;
      if (options.restoreSettings) {
        const settingsEntry: BackupPayloadEntry | undefined = manifest.entries.find(
          (entry: BackupPayloadEntry): boolean => entry.kind === BackupPayloadKind.SETTINGS);
        if (settingsEntry === undefined) {
          return failure<FullBackupImportReceipt>(this.error(AppErrorCode.FILE_CORRUPT, 'importBackup',
            '备份中没有可恢复的设置'));
        }
        restoredSettings = this.readRestorableSettings(joinBackupPath(extractionRoot, settingsEntry.path));
        if (restoredSettings === undefined) {
          return failure<FullBackupImportReceipt>(this.error(AppErrorCode.UNSUPPORTED_FORMAT, 'importBackup',
            '备份设置版本或内容无效'));
        }
      }

      const targetIds: string[] = this.allocateTargetArchiveIds(sourceIds.length);
      const plan: BackupImportPlan | undefined = buildBackupImportPlan(manifest, targetIds, options);
      if (plan === undefined) {
        return failure<FullBackupImportReceipt>(this.error(AppErrorCode.INVALID_INPUT, 'importBackup',
          '无法为导入存档分配新 ID'));
      }
      ensureBackupDirectory(preparedRoot);
      this.prepareArchives(extractionRoot, preparedRoot, plan, sourceManifests);
      const preparedScores: PreparedScoreImport[] = this.prepareScores(
        extractionRoot, preparedRoot, scoreEntries);

      this.notify(listener, '正在提交已校验的本地数据…');
      mutationStarted = true;
      ensureBackupDirectory(this.context.filesDir + '/sessions');
      for (let index: number = 0; index < plan.archiveMappings.length; index++) {
        const mapping: BackupArchiveIdMapping = plan.archiveMappings[index];
        const preparedPath: string = preparedRoot + '/sessions/' + mapping.targetArchiveId;
        const targetPath: string = this.context.filesDir + '/sessions/' + mapping.targetArchiveId;
        fileIo.renameSync(preparedPath, targetPath);
        committedArchivePaths.push(targetPath);
      }
      if (preparedScores.length > 0) {
        ensureBackupDirectory(this.context.filesDir + '/scores');
      }
      for (let index: number = 0; index < preparedScores.length; index++) {
        fileIo.renameSync(preparedScores[index].sourcePath, preparedScores[index].targetPath);
        committedScorePaths.push(preparedScores[index].targetPath);
      }

      archiveIndex = new ArchiveRdbIndex(this.context);
      const initialized = await archiveIndex.initialize();
      if (!initialized.ok) {
        await this.rollback(committedArchivePaths, committedScorePaths, archiveIndex);
        mutationStarted = false;
        return failure<FullBackupImportReceipt>(initialized.error === undefined ?
          this.error(AppErrorCode.DATABASE, 'importBackup', '无法初始化存档索引') : initialized.error);
      }
      const recovery = new ArchiveRecoveryService(this.context.filesDir);
      const rebuilt = await recovery.rebuildIndex(new ImportIndexAdapter(archiveIndex));
      if (!rebuilt.ok) {
        await this.rollback(committedArchivePaths, committedScorePaths, archiveIndex);
        mutationStarted = false;
        return failure<FullBackupImportReceipt>(rebuilt.error === undefined ?
          this.error(AppErrorCode.DATABASE, 'importBackup', '导入后无法重建存档索引') : rebuilt.error);
      }
      if (restoredSettings !== undefined) {
        const settingsResult = await this.settingsRepository.replaceAtomically(restoredSettings);
        if (!settingsResult.ok) {
          await this.rollback(committedArchivePaths, committedScorePaths, archiveIndex);
          mutationStarted = false;
          return failure<FullBackupImportReceipt>(settingsResult.error === undefined ?
            this.error(AppErrorCode.FILE_IO, 'importBackup', '无法恢复备份设置') : settingsResult.error);
        }
      }
      mutationStarted = false;
      return success<FullBackupImportReceipt>({
        archiveCount: plan.archiveMappings.length,
        scoreCount: preparedScores.length,
        settingsRestored: restoredSettings !== undefined
      });
    } catch (err) {
      if (mutationStarted) {
        await this.rollback(committedArchivePaths, committedScorePaths, archiveIndex);
      }
      return failure<FullBackupImportReceipt>(this.fromException('importBackup', '导入完整备份失败', err));
    } finally {
      if (archiveIndex !== undefined) {
        try {
          await archiveIndex.close();
        } catch (_error) {
        }
      }
      removeBackupPathQuietly(preparedRoot);
      removeBackupPathQuietly(extractionRoot);
      removeBackupPathQuietly(zipPath);
      this.importing = false;
    }
  }

  private preflightZip(zipPath: string, byteLength: number,
    limits: BackupSecurityLimits): ZipSafetyInspection | undefined {
    const tailLength: number = zipTailReadLength(byteLength);
    if (tailLength === 0) {
      return undefined;
    }
    const tailOffset: number = byteLength - tailLength;
    const tail: Uint8Array = readBackupFileRange(zipPath, tailOffset, tailLength);
    const location: ZipDirectoryLocation | undefined = locateZipCentralDirectory(
      tail, byteLength, tailOffset, limits);
    if (location === undefined) {
      return undefined;
    }
    const directory: Uint8Array = readBackupFileRange(
      zipPath, location.directoryOffset, location.directorySize);
    return inspectZipCentralDirectory(directory, location, limits);
  }

  private readFullBackupManifest(path: string): FullBackupManifest | undefined {
    try {
      const value: FullBackupManifest = JSON.parse(fileIo.readTextSync(path)) as FullBackupManifest;
      if (value === null || typeof value !== 'object') {
        return undefined;
      }
      return value;
    } catch (_error) {
      return undefined;
    }
  }

  private sourceArchiveIds(manifest: FullBackupManifest): string[] {
    const ids: Set<string> = new Set<string>();
    for (let index: number = 0; index < manifest.entries.length; index++) {
      const entry: BackupPayloadEntry = manifest.entries[index];
      if (entry.kind !== BackupPayloadKind.ARCHIVE_MANIFEST) {
        continue;
      }
      ids.add(entry.path.split('/')[1].toLowerCase());
    }
    return Array.from(ids.values()).sort();
  }

  private async validateArchivePayload(extractionRoot: string, sourceId: string,
    payloadByPath: Map<string, BackupPayloadEntry>): Promise<OperationResult<ArchiveManifest>> {
    const relativeRoot: string = 'sessions/' + sourceId;
    const manifestPath: string = joinBackupPath(extractionRoot, relativeRoot + '/manifest.json');
    if (fileIo.statSync(manifestPath).size > MAX_ARCHIVE_MANIFEST_BYTES) {
      return failure<ArchiveManifest>(this.error(AppErrorCode.FILE_CORRUPT, 'validateArchive',
        '存档 manifest.json 过大'));
    }
    const parsed = parseArchiveManifestJson(fileIo.readTextSync(manifestPath));
    if (!parsed.ok || parsed.value === undefined || parsed.value.id.toLowerCase() !== sourceId ||
      parsed.value.state !== ArchiveState.READY) {
      return failure<ArchiveManifest>(parsed.error === undefined ?
        this.error(AppErrorCode.FILE_CORRUPT, 'validateArchive', '存档清单状态或 ID 无效') : parsed.error);
    }
    const manifest: ArchiveManifest = parsed.value;
    const audioPath: string = joinBackupPath(extractionRoot, relativeRoot + '/audio.wav');
    const audioSize: number = fileIo.statSync(audioPath).size;
    const audioHeader: Uint8Array = readBackupFileRange(audioPath, 0, PCM16_WAV_HEADER_SIZE);
    const audioValidation = validateRecoveredArchiveAudio(manifest, audioHeader, audioSize);
    if (!audioValidation.ok) {
      return failure<ArchiveManifest>(audioValidation.error === undefined ?
        this.error(AppErrorCode.FILE_CORRUPT, 'validateArchive', 'WAV 与存档清单不一致') :
        audioValidation.error);
    }
    const audioEntry: BackupPayloadEntry | undefined = payloadByPath.get(relativeRoot + '/audio.wav');
    if (manifest.audioSha256 !== undefined &&
      (audioEntry === undefined || manifest.audioSha256.toLowerCase() !== audioEntry.sha256.toLowerCase())) {
      return failure<ArchiveManifest>(this.error(AppErrorCode.FILE_CORRUPT, 'validateArchive',
        'WAV 摘要与存档清单不一致'));
    }

    const waveformPath: string = joinBackupPath(extractionRoot, relativeRoot + '/waveform.bin');
    const waveformSize: number = fileIo.statSync(waveformPath).size;
    if (waveformSize < WAVEFORM_BIN_HEADER_SIZE) {
      return failure<ArchiveManifest>(this.error(AppErrorCode.FILE_CORRUPT, 'validateArchive',
        'waveform.bin 文件过短'));
    }
    const waveformHeader = readWaveformBinHeader(
      readBackupFileRange(waveformPath, 0, WAVEFORM_BIN_HEADER_SIZE));
    if (waveformHeader === undefined || waveformHeader.sampleRateHz !== manifest.sampleRateHz ||
      waveformHeader.totalSampleCount !== manifest.sampleCount ||
      waveformSize !== WAVEFORM_BIN_HEADER_SIZE + waveformHeader.bucketCount * WAVEFORM_BIN_BUCKET_SIZE) {
      return failure<ArchiveManifest>(this.error(AppErrorCode.FILE_CORRUPT, 'validateArchive',
        'waveform.bin 与存档清单不一致'));
    }
    const pitchPath: string = joinBackupPath(extractionRoot, relativeRoot + '/pitch.jsonl');
    if (!this.validatePitchJsonl(pitchPath, manifest.sampleCount)) {
      return failure<ArchiveManifest>(this.error(AppErrorCode.FILE_CORRUPT, 'validateArchive',
        'pitch.jsonl 内容无效'));
    }
    return success<ArchiveManifest>(manifest);
  }

  private validatePitchJsonl(path: string, sampleCount: number): boolean {
    let file: fileIo.File | undefined;
    try {
      file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      const decoder = util.TextDecoder.create('utf-8', { fatal: true, ignoreBOM: true });
      const buffer: ArrayBuffer = new ArrayBuffer(PITCH_READ_BUFFER_BYTES);
      let pending: string = '';
      let lastSampleIndex: number = -1;
      while (true) {
        const readLength: number = fileIo.readSync(file.fd, buffer, { length: PITCH_READ_BUFFER_BYTES });
        if (readLength < 0 || readLength > PITCH_READ_BUFFER_BYTES) {
          return false;
        }
        const chunk: Uint8Array = readLength === 0 ? new Uint8Array(0) :
          new Uint8Array(buffer.slice(0, readLength));
        pending += decoder.decodeToString(chunk, { stream: readLength !== 0 });
        let separator: number = pending.indexOf('\n');
        while (separator >= 0) {
          let line: string = pending.substring(0, separator);
          if (line.endsWith('\r')) {
            line = line.substring(0, line.length - 1);
          }
          pending = pending.substring(separator + 1);
          if (line.length > 0) {
            const sampleIndex: number | undefined = this.validatePitchLine(line, sampleCount, lastSampleIndex);
            if (sampleIndex === undefined) {
              return false;
            }
            lastSampleIndex = sampleIndex;
          }
          separator = pending.indexOf('\n');
        }
        if (pending.length > MAX_PITCH_LINE_CHARS) {
          return false;
        }
        if (readLength === 0) {
          break;
        }
      }
      if (pending.length > 0) {
        const sampleIndex: number | undefined = this.validatePitchLine(pending, sampleCount, lastSampleIndex);
        if (sampleIndex === undefined) {
          return false;
        }
      }
      return true;
    } catch (_error) {
      return false;
    } finally {
      if (file !== undefined) {
        try {
          fileIo.closeSync(file);
        } catch (_error) {
        }
      }
    }
  }

  private validatePitchLine(line: string, sampleCount: number,
    lastSampleIndex: number): number | undefined {
    try {
      const value: Record<string, Object> = JSON.parse(line) as Record<string, Object>;
      if (value === null || typeof value !== 'object' || Array.isArray(value)) {
        return undefined;
      }
      const version: Object = value['version'];
      const sessionId: Object = value['sessionId'];
      const sampleIndex: Object = value['sampleIndex'];
      const hz: Object = value['hz'];
      const confidence: Object = value['confidence'];
      if (version !== 1 || typeof sessionId !== 'string' || (sessionId as string).length === 0 ||
        typeof sampleIndex !== 'number' || !Number.isSafeInteger(sampleIndex as number) ||
        (sampleIndex as number) < lastSampleIndex || (sampleIndex as number) > sampleCount ||
        typeof hz !== 'number' || !Number.isFinite(hz as number) || (hz as number) <= 0 ||
        typeof confidence !== 'number' || !Number.isFinite(confidence as number) ||
        (confidence as number) < 0 || (confidence as number) > 1) {
        return undefined;
      }
      return sampleIndex as number;
    } catch (_error) {
      return undefined;
    }
  }

  private validateUserScore(path: string): boolean {
    try {
      const stat = fileIo.statSync(path);
      if (!stat.isFile() || stat.size <= 0 || stat.size > MAX_USER_SCORE_BYTES) {
        return false;
      }
      return decodeUserScoreJson(fileIo.readTextSync(path)).ok;
    } catch (_error) {
      return false;
    }
  }

  private readRestorableSettings(path: string): UserSettings | undefined {
    try {
      const decoded: DecodedUserSettings = decodeUserSettingsJson(fileIo.readTextSync(path));
      if (decoded.kind === SettingsDecodeKind.DEFAULTED ||
        decoded.kind === SettingsDecodeKind.FUTURE_VERSION) {
        return undefined;
      }
      return decoded.settings;
    } catch (_error) {
      return undefined;
    }
  }

  private allocateTargetArchiveIds(count: number): string[] {
    const values: string[] = [];
    const allocated: Set<string> = new Set<string>();
    while (values.length < count) {
      const candidate: string = util.generateRandomUUID().toLowerCase();
      if (allocated.has(candidate) || backupPathExists(this.context.filesDir + '/sessions/' + candidate)) {
        continue;
      }
      allocated.add(candidate);
      values.push(candidate);
    }
    return values;
  }

  private prepareArchives(extractionRoot: string, preparedRoot: string, plan: BackupImportPlan,
    sourceManifests: Map<string, ArchiveManifest>): void {
    const sessionsRoot: string = preparedRoot + '/sessions';
    ensureBackupDirectory(sessionsRoot);
    const importedAt: number = Date.now();
    for (let index: number = 0; index < plan.archiveMappings.length; index++) {
      const mapping: BackupArchiveIdMapping = plan.archiveMappings[index];
      const sourceManifest: ArchiveManifest | undefined = sourceManifests.get(mapping.sourceArchiveId);
      if (sourceManifest === undefined) {
        throw new Error('Validated source manifest is missing');
      }
      const targetDirectory: string = sessionsRoot + '/' + mapping.targetArchiveId;
      ensureBackupDirectory(targetDirectory);
      const sourceDirectory: string = extractionRoot + '/sessions/' + mapping.sourceArchiveId;
      this.copyAndVerifyLength(sourceDirectory + '/audio.wav', targetDirectory + '/audio.wav');
      this.copyAndVerifyLength(sourceDirectory + '/pitch.jsonl', targetDirectory + '/pitch.jsonl');
      this.copyAndVerifyLength(sourceDirectory + '/waveform.bin', targetDirectory + '/waveform.bin');
      const rewritten: ArchiveManifest = this.rewriteImportedManifest(
        sourceManifest, mapping.targetArchiveId, importedAt);
      writeBackupTextFile(targetDirectory + '/manifest.json', JSON.stringify(rewritten) + '\n');
    }
  }

  private rewriteImportedManifest(source: ArchiveManifest, targetId: string,
    importedAt: number): ArchiveManifest {
    const manifest: ArchiveManifest = {
      schemaVersion: source.schemaVersion,
      id: targetId,
      title: source.title,
      createdAtEpochMs: source.createdAtEpochMs,
      updatedAtEpochMs: Math.max(importedAt, source.createdAtEpochMs),
      state: ArchiveState.READY,
      sourceMode: ArchiveSourceMode.IMPORTED_BACKUP,
      sampleRateHz: source.sampleRateHz,
      channelCount: source.channelCount,
      bitDepth: source.bitDepth,
      sampleCount: source.sampleCount,
      durationMs: source.durationMs,
      audioRelativePath: source.audioRelativePath,
      pitchRelativePath: source.pitchRelativePath,
      waveformRelativePath: source.waveformRelativePath,
      audioByteLength: source.audioByteLength,
      pitchComplete: source.pitchComplete
    };
    if (source.audioSha256 !== undefined) {
      manifest.audioSha256 = source.audioSha256;
    }
    if (source.scoreId !== undefined) {
      manifest.scoreId = source.scoreId;
    }
    const validation = validateArchiveManifest(manifest);
    if (!validation.valid) {
      throw new Error('Rewritten imported manifest is invalid: ' + validation.reason);
    }
    return manifest;
  }

  private prepareScores(extractionRoot: string, preparedRoot: string,
    entries: BackupPayloadEntry[]): PreparedScoreImport[] {
    if (entries.length === 0) {
      return [];
    }
    const preparedScoresRoot: string = preparedRoot + '/scores';
    ensureBackupDirectory(preparedScoresRoot);
    const reservedTargets: Set<string> = new Set<string>();
    const prepared: PreparedScoreImport[] = [];
    for (let index: number = 0; index < entries.length; index++) {
      const sourcePath: string = joinBackupPath(extractionRoot, entries[index].path);
      const decoded = decodeUserScoreJson(fileIo.readTextSync(sourcePath));
      if (!decoded.ok || decoded.value === undefined) {
        throw new Error('Validated user score became unreadable');
      }
      const score: Score = decoded.value;
      score.id = this.allocateImportedScoreId(reservedTargets);
      score.createdAtEpochMs = Date.now();
      score.updatedAtEpochMs = score.createdAtEpochMs;
      const tupletIds: Map<string, string> = new Map<string, string>();
      for (let eventIndex: number = 0; eventIndex < score.events.length; eventIndex++) {
        score.events[eventIndex].id = util.generateRandomUUID().toLowerCase();
        const oldTupletId: string | undefined = score.events[eventIndex].tupletGroupId;
        if (oldTupletId !== undefined) {
          let newTupletId: string | undefined = tupletIds.get(oldTupletId);
          if (newTupletId === undefined) {
            newTupletId = util.generateRandomUUID().toLowerCase();
            tupletIds.set(oldTupletId, newTupletId);
          }
          score.events[eventIndex].tupletGroupId = newTupletId;
        }
      }
      const encoded: string | undefined = encodeUserScoreJson(score);
      if (encoded === undefined) {
        throw new Error('Unable to rewrite imported user score');
      }
      const targetPath: string = this.context.filesDir + '/scores/' + score.id + '.json';
      const preparedPath: string = preparedScoresRoot + '/' + index.toString() + '.json';
      writeBackupTextFile(preparedPath, encoded + '\n');
      prepared.push({ sourcePath: preparedPath, targetPath: targetPath });
    }
    return prepared;
  }

  private allocateImportedScoreId(reservedTargets: Set<string>): string {
    for (let attempt: number = 0; attempt < MAX_SCORE_COLLISION_ATTEMPTS; attempt++) {
      const id: string = util.generateRandomUUID().toLowerCase();
      const targetPath: string = this.context.filesDir + '/scores/' + id + '.json';
      if (!reservedTargets.has(id) && !backupPathExists(targetPath)) {
        reservedTargets.add(id);
        return id;
      }
    }
    throw new Error('Unable to allocate imported score id');
  }

  private allocateScoreTargetPath(fileName: string, reservedTargets: Set<string>): string {
    const scoreRoot: string = this.context.filesDir + '/scores';
    const extensionIndex: number = fileName.toLowerCase().lastIndexOf('.json');
    const stem: string = extensionIndex > 0 ? fileName.substring(0, extensionIndex) : fileName;
    for (let attempt: number = 0; attempt < MAX_SCORE_COLLISION_ATTEMPTS; attempt++) {
      const candidateName: string = attempt === 0 ? fileName :
        stem + '-imported-' + attempt.toString() + '.json';
      const targetPath: string = scoreRoot + '/' + candidateName;
      const folded: string = targetPath.toLowerCase();
      if (!reservedTargets.has(folded) && !backupPathExists(targetPath)) {
        reservedTargets.add(folded);
        return targetPath;
      }
    }
    throw new Error('Unable to allocate imported score file name');
  }

  private copyAndVerifyLength(sourcePath: string, targetPath: string): void {
    const expected: number = fileIo.statSync(sourcePath).size;
    const copied: number = copyBackupFile(sourcePath, targetPath);
    if (copied !== expected || fileIo.statSync(targetPath).size !== expected) {
      throw new Error('Prepared backup payload length mismatch');
    }
  }

  private collectRelativeFiles(root: string, relativeDirectory: string, output: string[]): void {
    const absoluteDirectory: string = relativeDirectory.length === 0 ? root :
      joinBackupPath(root, relativeDirectory);
    const names: string[] = fileIo.listFileSync(absoluteDirectory).sort();
    for (let index: number = 0; index < names.length; index++) {
      const relativePath: string = relativeDirectory.length === 0 ? names[index] :
        relativeDirectory + '/' + names[index];
      const absolutePath: string = joinBackupPath(root, relativePath);
      const stat = fileIo.lstatSync(absolutePath);
      if (stat.isSymbolicLink()) {
        throw new Error('Extracted backup contains a symbolic link');
      }
      if (stat.isDirectory()) {
        this.collectRelativeFiles(root, relativePath, output);
      } else if (stat.isFile()) {
        output.push(relativePath);
      } else {
        throw new Error('Extracted backup contains an unsupported file type');
      }
    }
  }

  private samePaths(left: string[], right: string[]): boolean {
    if (left.length !== right.length) {
      return false;
    }
    for (let index: number = 0; index < left.length; index++) {
      if (left[index] !== right[index]) {
        return false;
      }
    }
    return true;
  }

  private directoriesMatchExpectedFiles(entries: SafeZipEntry[], expectedFiles: string[]): boolean {
    for (let entryIndex: number = 0; entryIndex < entries.length; entryIndex++) {
      const entry: SafeZipEntry = entries[entryIndex];
      if (!entry.directory) {
        continue;
      }
      const prefix: string = entry.path + '/';
      let used: boolean = false;
      for (let fileIndex: number = 0; fileIndex < expectedFiles.length; fileIndex++) {
        if (expectedFiles[fileIndex].startsWith(prefix)) {
          used = true;
          break;
        }
      }
      if (!used) {
        return false;
      }
    }
    return true;
  }

  private async rollback(archivePaths: string[], scorePaths: string[],
    archiveIndex?: ArchiveRdbIndex): Promise<void> {
    for (let index: number = scorePaths.length - 1; index >= 0; index--) {
      removeBackupPathQuietly(scorePaths[index]);
    }
    for (let index: number = archivePaths.length - 1; index >= 0; index--) {
      removeBackupPathQuietly(archivePaths[index]);
    }
    if (archiveIndex !== undefined) {
      try {
        await new ArchiveRecoveryService(this.context.filesDir)
          .rebuildIndex(new ImportIndexAdapter(archiveIndex));
      } catch (_error) {
      }
    }
  }

  private notify(listener: FullBackupProgressListener | undefined, message: string): void {
    if (listener !== undefined) {
      listener.onProgress(message);
    }
  }

  private fromException(operation: string, fallback: string, err: Object): AppError {
    const businessError: BusinessError = err as BusinessError;
    if (businessError.code === 201 || businessError.code === 13900012) {
      return this.error(AppErrorCode.PERMISSION_DENIED, operation,
        '没有权限读取或写入完整备份', businessError.code);
    }
    if (businessError.code === 13900024 || businessError.code === 13900025 ||
      businessError.code === 13900041) {
      return this.error(AppErrorCode.STORAGE_FULL, operation,
        '存储空间不足，无法导入完整备份', businessError.code);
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
