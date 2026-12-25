import { common } from '@kit.AbilityKit';
import {
  ArchiveIndexRecord,
  ArchiveSourceMode,
  ArchiveSortField,
  ArchiveState
} from '../domain/archive/ArchiveModel';
import {
  AppError,
  AppErrorCode,
  failure,
  OperationResult,
  success
} from '../domain/common/OperationResult';
import { ArchiveRdbIndex } from '../services/database/ArchiveRdbIndex';
import { projectArchiveIndexRecord } from '../services/database/ArchiveIndexProjection';
import {
  ArchiveCommitService,
  CommittedArchive
} from '../services/archive/ArchiveCommitService';
import { FinalizedRecordingSidecars } from '../services/archive/RecordingSidecarWriter';
import { FinalizedWorkingWav } from '../services/archive/WorkingWavWriter';
import { recordingFiles, RecordingSource } from '../services/archive/RecordingSource';
import { WavDownloadExporter, WavExportReceipt } from '../services/export/WavDownloadExporter';
import {
  ArchiveManagementService,
  TrashedArchive
} from '../services/archive/ArchiveManagementService';
import {
  ArchiveIndexRebuildPort,
  ArchiveRecoveryScan,
  ArchiveRecoveryService
} from '../services/archive/recovery/ArchiveRecoveryService';
import {
  HarmonyWavPlaybackService,
  PlaybackHandle,
  PlaybackListener
} from '../services/playback/HarmonyWavPlaybackService';

export interface ArchiveInitializationSummary {
  recoveredArchiveCount: number;
  recoveryIssueCount: number;
  resumedDeletionCount: number;
}

class ArchiveIndexRebuildAdapter implements ArchiveIndexRebuildPort {
  private readonly index: ArchiveRdbIndex;

  constructor(index: ArchiveRdbIndex) {
    this.index = index;
  }

  rebuild(records: ArchiveIndexRecord[]): Promise<OperationResult<void>> {
    return this.index.rebuild(records);
  }
}

/** Keeps relationalStore access outside ArkUI pages. */
export class ArchiveController {
  private readonly index: ArchiveRdbIndex;
  private readonly commitService: ArchiveCommitService;
  private readonly filesDirectory: string;
  private readonly exporter: WavDownloadExporter;
  private readonly managementService: ArchiveManagementService;
  private readonly recoveryService: ArchiveRecoveryService;
  private readonly recoveryIndexPort: ArchiveIndexRebuildPort;
  private readonly playbackService: HarmonyWavPlaybackService;

  constructor(context: common.UIAbilityContext) {
    this.index = new ArchiveRdbIndex(context);
    this.commitService = new ArchiveCommitService(context.filesDir);
    this.filesDirectory = context.filesDir;
    this.exporter = new WavDownloadExporter(context);
    this.managementService = new ArchiveManagementService(context.filesDir);
    this.recoveryService = new ArchiveRecoveryService(context.filesDir);
    this.recoveryIndexPort = new ArchiveIndexRebuildAdapter(this.index);
    this.playbackService = new HarmonyWavPlaybackService();
  }

  async initialize(): Promise<OperationResult<ArchiveInitializationSummary>> {
    const initialized = await this.index.initialize();
    if (!initialized.ok) {
      return failure<ArchiveInitializationSummary>(initialized.error === undefined ?
        this.error(AppErrorCode.DATABASE, 'initialize', '无法初始化存档索引') : initialized.error);
    }
    const initialScan = this.recoveryService.scan();
    if (!initialScan.ok || initialScan.value === undefined) {
      return failure<ArchiveInitializationSummary>(initialScan.error === undefined ?
        this.error(AppErrorCode.FILE_IO, 'initialize', '无法扫描本地存档') : initialScan.error);
    }
    let resumedDeletionCount: number = 0;
    let deletionRecoveryFailureCount: number = 0;
    for (let index: number = 0; index < initialScan.value.records.length; index++) {
      const record: ArchiveIndexRecord = initialScan.value.records[index];
      if (record.state !== ArchiveState.DELETING) {
        continue;
      }
      const movedAtEpochMs: number = Math.max(Date.now(), record.updatedAtEpochMs);
      const resumed = this.managementService.moveToTrash(record.id, movedAtEpochMs);
      if (resumed.ok) {
        resumedDeletionCount += 1;
      } else {
        deletionRecoveryFailureCount += 1;
      }
    }
    const recovered = await this.recoveryService.rebuildIndex(this.recoveryIndexPort);
    if (!recovered.ok || recovered.value === undefined) {
      return failure<ArchiveInitializationSummary>(recovered.error === undefined ?
        this.error(AppErrorCode.DATABASE, 'initialize', '无法从本地存档恢复索引') : recovered.error);
    }
    const scan: ArchiveRecoveryScan = recovered.value;
    return success<ArchiveInitializationSummary>({
      recoveredArchiveCount: scan.records.length,
      recoveryIssueCount: scan.issues.length + deletionRecoveryFailureCount,
      resumedDeletionCount: resumedDeletionCount
    });
  }

  listReady(text: string = '', sortBy: ArchiveSortField = ArchiveSortField.CREATED_AT,
    descending: boolean = true): Promise<OperationResult<ArchiveIndexRecord[]>> {
    return this.index.list({
      text: text,
      state: ArchiveState.READY,
      sortBy: sortBy,
      descending: descending,
      limit: 200,
      offset: 0
    });
  }

  async saveRecording(wav: FinalizedWorkingWav, sidecars: FinalizedRecordingSidecars,
    title: string, pitchComplete: boolean = true): Promise<OperationResult<CommittedArchive>> {
    const committed = this.commitService.commit({
      workingWav: wav,
      workingSidecars: sidecars,
      title: title,
      sourceMode: ArchiveSourceMode.FREE_RECORDING,
      pitchComplete: pitchComplete
    });
    if (!committed.ok || committed.value === undefined) {
      return failure<CommittedArchive>(committed.error === undefined ?
        this.error(AppErrorCode.FILE_IO, 'saveRecording', '无法提交录音存档') : committed.error);
    }
    const indexResult = await this.index.upsert(projectArchiveIndexRecord(
      committed.value.manifest, committed.value.relativeDirectory));
    if (!indexResult.ok) {
      return failure<CommittedArchive>(indexResult.error === undefined ?
        this.error(AppErrorCode.DATABASE, 'saveRecording', '录音已写入，但无法更新存档索引') :
        indexResult.error);
    }
    return success<CommittedArchive>(committed.value);
  }

  exportWav(record: RecordingSource): Promise<OperationResult<WavExportReceipt>> {
    return this.exporter.exportWav({
      sourcePath: recordingFiles(this.filesDirectory, record).audio,
      title: record.title
    });
  }

  async rename(record: ArchiveIndexRecord,
    title: string): Promise<OperationResult<ArchiveIndexRecord>> {
    const updatedAtEpochMs: number = Math.max(Date.now(), record.updatedAtEpochMs);
    const renamed = this.managementService.rename(record.id, title, updatedAtEpochMs);
    if (!renamed.ok || renamed.value === undefined) {
      return failure<ArchiveIndexRecord>(renamed.error === undefined ?
        this.error(AppErrorCode.FILE_IO, 'rename', '无法重命名存档') : renamed.error);
    }
    const projected: ArchiveIndexRecord = projectArchiveIndexRecord(
      renamed.value.manifest, renamed.value.relativeDirectory);
    const updated = await this.index.updateTitle(projected.id, projected.title, projected.updatedAtEpochMs);
    if (!updated.ok) {
      return failure<ArchiveIndexRecord>(updated.error === undefined ?
        this.error(AppErrorCode.DATABASE, 'rename', '标题已写入 manifest，但索引更新失败') : updated.error);
    }
    if (updated.value !== true) {
      const indexed = await this.index.upsert(projected);
      if (!indexed.ok) {
        return failure<ArchiveIndexRecord>(indexed.error === undefined ?
          this.error(AppErrorCode.DATABASE, 'rename', '标题已写入 manifest，但索引补建失败') : indexed.error);
      }
    }
    return success<ArchiveIndexRecord>(projected);
  }

  async moveToTrash(record: ArchiveIndexRecord): Promise<OperationResult<TrashedArchive>> {
    const movedAtEpochMs: number = Math.max(Date.now(), record.updatedAtEpochMs);
    const marked = await this.index.updateState(record.id, ArchiveState.DELETING, movedAtEpochMs);
    if (!marked.ok || marked.value !== true) {
      return failure<TrashedArchive>(marked.error === undefined ?
        this.error(AppErrorCode.DATABASE, 'moveToTrash', '无法标记待删除存档') : marked.error);
    }
    const moved = this.managementService.moveToTrash(record.id, movedAtEpochMs);
    if (!moved.ok || moved.value === undefined) {
      // Re-project the authoritative manifests immediately when possible. If
      // the manifest was already marked DELETING, it remains recoverable and
      // intentionally hidden from the READY list.
      await this.recoveryService.rebuildIndex(this.recoveryIndexPort);
      return failure<TrashedArchive>(moved.error === undefined ?
        this.error(AppErrorCode.FILE_IO, 'moveToTrash', '无法移动存档到本地回收目录') : moved.error);
    }
    const removed = await this.index.deleteById(record.id);
    if (!removed.ok || removed.value !== true) {
      return failure<TrashedArchive>(removed.error === undefined ?
        this.error(AppErrorCode.DATABASE, 'moveToTrash', '存档已移入回收目录，但索引清理失败') : removed.error);
    }
    return success<TrashedArchive>(moved.value);
  }

  /** 直接删除存档：目录与索引一起清除，不进回收目录、不可恢复。 */
  async deleteForever(record: ArchiveIndexRecord): Promise<OperationResult<void>> {
    const deletedAtEpochMs: number = Math.max(Date.now(), record.updatedAtEpochMs);
    const marked = await this.index.updateState(record.id, ArchiveState.DELETING, deletedAtEpochMs);
    if (!marked.ok || marked.value !== true) {
      return failure<void>(marked.error === undefined ?
        this.error(AppErrorCode.DATABASE, 'delete', '无法标记待删除存档') : marked.error);
    }
    const removedFiles = this.managementService.deletePermanently(record.id);
    if (!removedFiles.ok) {
      await this.recoveryService.rebuildIndex(this.recoveryIndexPort);
      return failure<void>(removedFiles.error === undefined ?
        this.error(AppErrorCode.FILE_IO, 'delete', '无法删除存档目录') : removedFiles.error);
    }
    const removedIndex = await this.index.deleteById(record.id);
    if (!removedIndex.ok || removedIndex.value !== true) {
      return failure<void>(removedIndex.error === undefined ?
        this.error(AppErrorCode.DATABASE, 'delete', '存档已删除，但索引清理失败') : removedIndex.error);
    }
    return success<void>(undefined);
  }

  startPlayback(record: RecordingSource, startSampleIndex: number,
    listener: PlaybackListener): Promise<OperationResult<PlaybackHandle>> {
    return this.playbackService.start(
      recordingFiles(this.filesDirectory, record).audio, startSampleIndex, listener);
  }

  /** 直接播放一个已有 WAV 文件（用于录音暂停时的半成品回放）。 */
  startFilePlayback(filePath: string, startSampleIndex: number,
    listener: PlaybackListener): Promise<OperationResult<PlaybackHandle>> {
    return this.playbackService.start(filePath, startSampleIndex, listener);
  }

  pausePlayback(): Promise<OperationResult<void>> {
    return this.playbackService.pause();
  }

  resumePlayback(): Promise<OperationResult<void>> {
    return this.playbackService.resume();
  }

  stopPlayback(): Promise<OperationResult<void>> {
    return this.playbackService.stop();
  }

  async close(): Promise<void> {
    await this.playbackService.close();
    await this.index.close();
  }

  private error(code: AppErrorCode, operation: string, message: string): AppError {
    return {
      code: code,
      operation: operation,
      message: message,
      recoverable: true
    };
  }
}
