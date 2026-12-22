import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { ArchiveController } from '../controllers/ArchiveController';
import {
  FinalizedCaptureSession,
  SessionController,
  SessionControllerListener
} from '../controllers/SessionController';
import { AudioFrame } from '../domain/audio/AudioFrame';
import { ArchiveIndexRecord, ArchiveSortField } from '../domain/archive/ArchiveModel';
import { AppError, AppErrorCode, OperationResult } from '../domain/common/OperationResult';
import { PitchPoint } from '../domain/pitch/PitchPoint';
import { Score, ScoreEvent, ScoreEventKind, TargetPitchSegment } from '../domain/score/ScoreModel';
import {
  applyTriplet,
  cloneScore,
  cloneScoreEvent,
  createEmptyUserScore,
  insertEvents,
  makeEditorEvent,
  normalizeScoreTimeline,
  pitchForDegree,
  replaceSelection,
  ScoreSelection,
  ScoreUndoStack,
  validateUserScore
} from '../domain/score/MusicEditorModel';
import { PracticeScore } from '../domain/score/PracticeScoreModel';
import {
  buildPracticePlan,
  buildUserScorePracticePlan,
  PracticePlan,
  PracticePlanOptions,
  PracticeSequenceDirection
} from '../domain/score/PracticePlan';
import { cloneUserSettings, createDefaultUserSettings } from '../domain/settings/SettingsModel';
import {
  buildTimelineTicks,
  clipPitchPoints,
  clipWaveformBuckets,
  frequencyToPitchCoordinate,
  panPitchRange,
  panViewportStartSample,
  pitchCoordinateToY,
  resolveFollowStartSample,
  resolvePitchRange,
  sampleIndexToX,
  TimelineTick,
  TimelinePitchRange,
  TimelineViewport,
  TimelineWaveformBucket,
  visibleEndSample,
  zoomSamplesPerPixel
} from '../domain/timeline/TimelineModel';
import { frequencyToScientificNoteName } from '../services/audio/PitchFormatter';
import {
  HarmonyPianoEngine,
  PianoLoadListener,
  PianoStreamHandle
} from '../services/piano/HarmonyPianoEngine';
import { buildPianoKeys, PianoKey } from '../services/piano/PianoKeyMap';
import { midiToScientificNoteName } from '../services/piano/PianoKeyMap';
import { loadBuiltInScores } from '../services/score/BuiltInScoreResourceLoader';
import { UserScoreRepository } from '../services/score/UserScoreRepository';
import {
  HarmonyTrainingScheduler,
  TrainingProgress,
  TrainingSchedulerListener
} from '../services/training/HarmonyTrainingScheduler';
import { UserSettings } from '../services/contracts/SettingsPort';
import { HarmonySettingsRepository } from '../services/settings/HarmonySettingsRepository';
import { HarmonyOnboardingRepository } from '../services/settings/HarmonyOnboardingRepository';
import { FullBackupExportService } from '../services/backup/FullBackupExportService';
import { FullBackupImportService } from '../services/backup/FullBackupImportService';
import {
  ArchiveTimelineLoader,
  LoadedArchiveTimeline
} from '../services/archive/ArchiveTimelineLoader';
import {
  FullBackupExportReceipt,
  FullBackupImportReceipt,
  FullBackupProgressListener
} from '../services/backup/FullBackupTypes';
import {
  PlaybackListener,
  PlaybackProgress
} from '../services/playback/HarmonyWavPlaybackService';
import { AppRoute } from '../store/AppState';
import { ABILITY_BACKGROUND_EVENT, ABILITY_DESTROY_EVENT } from '../store/LifecycleEvents';
import { CaptureHandle } from '../services/contracts/AudioCapturePort';

const CAPTURE_FRAME_SAMPLE_COUNT: number = 1024;

class WorkbenchSessionListener implements SessionControllerListener {
  private readonly frameHandler: (frame: AudioFrame) => void;
  private readonly pitchHandler: (point: PitchPoint) => void;
  private readonly failureHandler: (error: AppError) => void;

  constructor(frameHandler: (frame: AudioFrame) => void, pitchHandler: (point: PitchPoint) => void,
    failureHandler: (error: AppError) => void) {
    this.frameHandler = frameHandler;
    this.pitchHandler = pitchHandler;
    this.failureHandler = failureHandler;
  }

  onFrame(frame: AudioFrame): void {
    this.frameHandler(frame);
  }

  onPitchPoint(point: PitchPoint): void {
    this.pitchHandler(point);
  }

  onFailure(error: AppError): void {
    this.failureHandler(error);
  }
}

class ArchivePlaybackListener implements PlaybackListener {
  private readonly progressHandler: (progress: PlaybackProgress) => void;
  private readonly endedHandler: (token: number) => void;
  private readonly failureHandler: (error: AppError) => void;

  constructor(progressHandler: (progress: PlaybackProgress) => void,
    endedHandler: (token: number) => void, failureHandler: (error: AppError) => void) {
    this.progressHandler = progressHandler;
    this.endedHandler = endedHandler;
    this.failureHandler = failureHandler;
  }

  onProgress(progress: PlaybackProgress): void {
    this.progressHandler(progress);
  }

  onEnded(token: number): void {
    this.endedHandler(token);
  }

  onFailure(error: AppError): void {
    this.failureHandler(error);
  }
}

class PianoResourceLoadListener implements PianoLoadListener {
  private readonly progressHandler: (loadedCount: number, totalCount: number, noteName: string) => void;

  constructor(progressHandler: (loadedCount: number, totalCount: number, noteName: string) => void) {
    this.progressHandler = progressHandler;
  }

  onProgress(loadedCount: number, totalCount: number, noteName: string): void {
    this.progressHandler(loadedCount, totalCount, noteName);
  }
}

class BackupProgressUiListener implements FullBackupProgressListener {
  private readonly handler: (message: string) => void;

  constructor(handler: (message: string) => void) {
    this.handler = handler;
  }

  onProgress(message: string): void {
    this.handler(message);
  }
}

class TrainingUiListener implements TrainingSchedulerListener {
  private readonly progressHandler: (progress: TrainingProgress) => void;
  private readonly endedHandler: (sessionId: string) => void;
  private readonly failureHandler: (error: AppError) => void;

  constructor(progressHandler: (progress: TrainingProgress) => void,
    endedHandler: (sessionId: string) => void, failureHandler: (error: AppError) => void) {
    this.progressHandler = progressHandler;
    this.endedHandler = endedHandler;
    this.failureHandler = failureHandler;
  }

  onProgress(progress: TrainingProgress): void {
    this.progressHandler(progress);
  }

  onEnded(sessionId: string): void {
    this.endedHandler(sessionId);
  }

  onFailure(error: AppError): void {
    this.failureHandler(error);
  }
}

@Entry
@Component
struct Index {
  @State private route: AppRoute = AppRoute.WORKBENCH;
  @State private captureStatus: string = '就绪';
  @State private capturing: boolean = false;
  @State private captureTransitioning: boolean = false;
  @State private pitchHz: number = 0;
  @State private noteName: string = '--';
  @State private confidence: number = 0;
  @State private elapsedMs: number = 0;
  @State private frameCount: number = 0;
  @State private errorMessage: string = '';
  @State private archiveItems: ArchiveIndexRecord[] = [];
  @State private archiveLoading: boolean = false;
  @State private hasUnsavedRecording: boolean = false;
  @State private savingArchive: boolean = false;
  @State private exportingArchiveId: string = '';
  @State private archiveNotice: string = '';
  @State private archiveSearchText: string = '';
  @State private archiveSortField: ArchiveSortField = ArchiveSortField.CREATED_AT;
  @State private archiveDescending: boolean = true;
  @State private renamingArchiveId: string = '';
  @State private renameDraft: string = '';
  @State private archiveOperationId: string = '';
  @State private deleteConfirmArchiveId: string = '';
  @State private playbackArchiveId: string = '';
  @State private playbackActive: boolean = false;
  @State private playbackPaused: boolean = false;
  @State private playbackPositionMs: number = 0;
  @State private playbackDurationMs: number = 0;
  @State private playbackSampleIndex: number = 0;
  @State private playbackToken: number = 0;
  @State private pianoLoading: boolean = false;
  @State private pianoReady: boolean = false;
  @State private pianoLoadedCount: number = 0;
  @State private pianoTranspose: number = 0;
  @State private pianoLastNote: string = '--';
  @State private pianoActiveStreams: number = 0;
  @State private pianoNotice: string = '进入跟练页后加载本地 88 键音源';
  @State private practiceScores: PracticeScore[] = [];
  @State private practiceSelectedIndex: number = 0;
  @State private practiceGroupCount: number = 3;
  @State private practiceDirection: PracticeSequenceDirection = PracticeSequenceDirection.ASCENDING;
  @State private practiceBpm: number = 90;
  @State private practiceBaseTranspose: number = 0;
  @State private practiceTargetOctave: number = 0;
  @State private practiceShowLabels: boolean = true;
  @State private practiceActive: boolean = false;
  @State private practicePositionMs: number = 0;
  @State private practiceDurationMs: number = 0;
  @State private practiceCurrentGroup: number = 0;
  @State private practiceTargetText: string = '--';
  @State private practiceNotice: string = '请选择曲目并设置跟练参数';
  @State private userSettings: UserSettings = createDefaultUserSettings();
  @State private settingsLoading: boolean = false;
  @State private settingsNotice: string = '';
  @State private restoreSettingsConfirm: boolean = false;
  @State private backupBusy: boolean = false;
  @State private backupProgress: string = '';
  @State private restoreBackupSettings: boolean = false;
  @State private timelineFollowCursor: boolean = true;
  @State private timelineViewportNotice: string = '跟随 · 10.0 秒';
  @State private archiveTimelineLoading: boolean = false;
  @State private archiveTimelineNotice: string = '';
  @State private timelineArchiveTitle: string = '';
  @State private timelineArchiveId: string = '';
  @State private editorScore: Score = createEmptyUserScore('draft', '未命名曲谱', 0);
  @State private editorScores: Score[] = [];
  @State private editorSelectionStart: number = -1;
  @State private editorSelectionEnd: number = -1;
  @State private editorDurationBeats: number = 1;
  @State private editorDirty: boolean = false;
  @State private editorNotice: string = '新建或打开一份自编曲';
  @State private editorDeleteConfirm: boolean = false;
  @State private editorLeaveConfirm: boolean = false;
  @State private editorPreviewActive: boolean = false;
  @State private practiceUserScoreTitle: string = '';
  @State private onboardingVisible: boolean = false;
  @State private microphonePurposeVisible: boolean = false;
  @State private microphonePurposeAccepted: boolean = false;
  private controller?: SessionController;
  private hostContext?: common.UIAbilityContext;
  private archiveController?: ArchiveController;
  private pianoEngine?: HarmonyPianoEngine;
  private trainingScheduler?: HarmonyTrainingScheduler;
  private currentPracticePlan?: PracticePlan;
  private practiceSessionId: string = '';
  private practiceDrawScheduled: boolean = false;
  private settingsRepository?: HarmonySettingsRepository;
  private onboardingRepository?: HarmonyOnboardingRepository;
  private backupExportService?: FullBackupExportService;
  private backupImportService?: FullBackupImportService;
  private archiveTimelineLoader?: ArchiveTimelineLoader;
  private userScoreRepository?: UserScoreRepository;
  private settingsWritePending: boolean = false;
  private settingsWriteQueued: boolean = false;
  private pendingCapture?: FinalizedCaptureSession;
  private recoveredCaptureQueue: FinalizedCaptureSession[] = [];
  private editorClipboard: ScoreEvent[] = [];
  private readonly editorUndoStack: ScoreUndoStack = new ScoreUndoStack();
  private editorPendingAction: string = '';
  private editorPendingScoreId: string = '';
  private editorPendingRoute: AppRoute = AppRoute.EDITOR;
  private practiceUserScore?: Score;
  private captureStartTask?: Promise<OperationResult<CaptureHandle>>;
  private captureStopTask?: Promise<void>;
  private lifecycleStopTask?: Promise<void>;
  private readonly abilityBackgroundHandler: () => void = (): void => {
    this.safeStopForLifecycle('应用进入后台');
  };
  private readonly abilityDestroyHandler: () => void = (): void => {
    this.safeStopForLifecycle('应用窗口已关闭');
  };
  private readonly pianoKeys: PianoKey[] = buildPianoKeys();
  private readonly selectableKeys: string[] = [
    'C4', 'C#4', 'D4', 'D#4', 'E4', 'F4', 'F#4', 'G4', 'G#4', 'A4', 'A#4', 'B4'
  ];
  private readonly editorKeys: string[] = [
    'C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'
  ];
  private readonly editorDurations: number[] = [4, 2, 1, 0.5, 0.25];
  private readonly editorBeatUnits: number[] = [2, 4, 8, 16];
  private readonly timelineContextSettings: RenderingContextSettings = new RenderingContextSettings(true);
  private readonly timelineContext: CanvasRenderingContext2D =
    new CanvasRenderingContext2D(this.timelineContextSettings);
  private readonly practiceContextSettings: RenderingContextSettings = new RenderingContextSettings(true);
  private readonly practiceContext: CanvasRenderingContext2D =
    new CanvasRenderingContext2D(this.practiceContextSettings);
  private timelinePitchPoints: PitchPoint[] = [];
  private timelineWaveformBuckets: TimelineWaveformBucket[] = [];
  private timelineCursorSampleIndex: number = 0;
  private timelineTotalSampleCount: number = 0;
  private timelineSampleRateHz: number = 22050;
  private timelineDrawScheduled: boolean = false;
  private timelineStartSampleIndex: number = 0;
  private timelineVisibleSampleCount: number = 220500;
  private timelineMinPitchCoordinate: number = 13;
  private timelineMaxPitchCoordinate: number = 85;
  private timelineAutoPitch: boolean = true;
  private timelinePanStartSampleIndex: number = 0;
  private timelinePanStartMinPitch: number = 13;
  private timelinePanStartMaxPitch: number = 85;
  private timelinePinchStartSamplesPerPixel: number = 0;
  private timelinePinchAnchorSample: number = 0;

  aboutToAppear(): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.hostContext = context;
    context.eventHub.on(ABILITY_BACKGROUND_EVENT, this.abilityBackgroundHandler);
    context.eventHub.on(ABILITY_DESTROY_EVENT, this.abilityDestroyHandler);
    this.controller = new SessionController(context);
    this.archiveController = new ArchiveController(context);
    this.pianoEngine = new HarmonyPianoEngine(context);
    this.trainingScheduler = new HarmonyTrainingScheduler(this.pianoEngine);
    this.settingsRepository = new HarmonySettingsRepository(context);
    this.onboardingRepository = new HarmonyOnboardingRepository(context);
    this.backupExportService = new FullBackupExportService(context);
    this.backupImportService = new FullBackupImportService(context);
    this.archiveTimelineLoader = new ArchiveTimelineLoader(context.filesDir);
    this.userScoreRepository = new UserScoreRepository(context);
    this.initializeSettings();
    this.initializeOnboarding();
    this.initializeArchives();
    this.initializeRecoveredCaptures();
    this.initializePracticeScores(context);
    this.initializeEditor();
  }

  aboutToDisappear(): void {
    if (this.hostContext !== undefined) {
      this.hostContext.eventHub.off(ABILITY_BACKGROUND_EVENT, this.abilityBackgroundHandler);
      this.hostContext.eventHub.off(ABILITY_DESTROY_EVENT, this.abilityDestroyHandler);
    }
    this.shutdownAfterDisappear();
  }

  onPageHide(): void {
    this.safeStopForLifecycle('页面已隐藏');
  }

  private async shutdownAfterDisappear(): Promise<void> {
    await this.safeStopForLifecycle('页面已销毁');
    if (this.archiveController !== undefined) {
      await this.archiveController.close();
    }
    if (this.pianoEngine !== undefined) {
      await this.pianoEngine.close();
    }
  }

  private async safeStopForLifecycle(reason: string): Promise<void> {
    if (this.lifecycleStopTask !== undefined) {
      await this.lifecycleStopTask;
      return;
    }
    const task: Promise<void> = this.performLifecycleStop(reason);
    this.lifecycleStopTask = task;
    await task;
    if (this.lifecycleStopTask === task) {
      this.lifecycleStopTask = undefined;
    }
  }

  private async performLifecycleStop(reason: string): Promise<void> {
    await this.stopCapture(reason);
    await this.stopArchivePlayback(true);
    await this.stopTrainingSession(false);
    await this.stopEditorPreview();
    await this.stopPianoSounds();
  }

  private titleForRoute(route: AppRoute): string {
    switch (route) {
      case AppRoute.WORKBENCH:
        return '测音工作台';
      case AppRoute.ARCHIVES:
        return '本地存档';
      case AppRoute.TRAINING:
        return '跟练';
      case AppRoute.EDITOR:
        return '简谱编辑器';
      case AppRoute.SETTINGS:
        return '设置';
      case AppRoute.ABOUT:
        return '关于';
      default:
        return '知唱音域音调仪';
    }
  }

  private errorText(error?: AppError): string {
    if (error === undefined) {
      return '操作失败，请重试';
    }
    if (error.code === AppErrorCode.PERMISSION_DENIED) {
      return '麦克风权限被拒绝，请在系统设置中授权后重试';
    }
    return error.message.length > 0 ? error.message : '音频设备暂不可用';
  }

  private async startCapture(): Promise<void> {
    if (this.controller === undefined || this.capturing || this.captureTransitioning ||
      this.captureStopTask !== undefined) {
      return;
    }
    if (this.pendingCapture !== undefined) {
      this.errorMessage = '请先保存或放弃上一段录音';
      return;
    }
    if (!this.microphonePurposeAccepted) {
      this.microphonePurposeVisible = true;
      return;
    }
    this.captureTransitioning = true;
    await this.stopArchivePlayback(false);
    this.captureStatus = '正在申请麦克风权限…';
    this.errorMessage = '';
    this.pitchHz = 0;
    this.noteName = '--';
    this.confidence = 0;
    this.elapsedMs = 0;
    this.frameCount = 0;
    this.timelineArchiveId = '';
    this.timelineArchiveTitle = '';
    this.archiveTimelineNotice = '';
    this.timelinePitchPoints = [];
    this.timelineWaveformBuckets = [];
    this.timelineCursorSampleIndex = 0;
    this.timelineTotalSampleCount = 0;
    this.timelineSampleRateHz = 22050;
    this.resetTimelineViewport();
    this.scheduleTimelineDraw();
    const listener: SessionControllerListener = new WorkbenchSessionListener(
      (frame: AudioFrame): void => {
        this.frameCount += 1;
        this.elapsedMs = Math.floor((frame.firstSampleIndex + frame.validSampleCount) * 1000 / frame.sampleRateHz);
        this.appendTimelineFrame(frame);
      },
      (point: PitchPoint): void => {
        this.pitchHz = point.hz;
        this.noteName = frequencyToScientificNoteName(point.hz);
        this.confidence = point.confidence;
        this.timelinePitchPoints.push(point);
        if (this.timelinePitchPoints.length > 4000) {
          this.timelinePitchPoints.splice(0, this.timelinePitchPoints.length - 4000);
        }
        this.scheduleTimelineDraw();
      },
      (error: AppError): void => this.handleCaptureFailure(error)
    );
    const startTask: Promise<OperationResult<CaptureHandle>> = this.controller.start(listener);
    this.captureStartTask = startTask;
    const result = await startTask;
    if (this.captureStartTask === startTask) {
      this.captureStartTask = undefined;
    }
    this.captureTransitioning = false;
    if (result.ok) {
      this.capturing = true;
      this.captureStatus = '实时测音中';
      return;
    }
    this.captureStatus = '未开始';
    this.errorMessage = this.errorText(result.error);
    if (result.error?.code === AppErrorCode.PERMISSION_DENIED) {
      this.microphonePurposeAccepted = false;
    }
  }

  private async initializeOnboarding(): Promise<void> {
    if (this.onboardingRepository === undefined) {
      return;
    }
    const result = await this.onboardingRepository.hasSeenCurrentNotice();
    if (!result.ok) {
      this.onboardingVisible = true;
      return;
    }
    this.onboardingVisible = result.value !== true;
  }

  private async acknowledgeOnboarding(): Promise<void> {
    this.onboardingVisible = false;
    if (this.onboardingRepository === undefined) {
      return;
    }
    const result = await this.onboardingRepository.markCurrentNoticeSeen();
    if (!result.ok) {
      this.settingsNotice = '说明已关闭，但本地确认状态保存失败；下次启动会再次显示。';
    }
  }

  private acceptMicrophonePurpose(): void {
    this.microphonePurposeVisible = false;
    this.microphonePurposeAccepted = true;
    this.startCapture();
  }

  private handleCaptureFailure(error: AppError): void {
    this.errorMessage = this.errorText(error);
    this.stopCapture('录音已因设备或写入异常安全停止');
  }

  private async initializeArchives(): Promise<void> {
    if (this.archiveController === undefined) {
      return;
    }
    const result = await this.archiveController.initialize();
    if (!result.ok) {
      this.errorMessage = this.errorText(result.error);
      return;
    }
    if (result.value !== undefined) {
      if (result.value.recoveryIssueCount > 0) {
        this.archiveNotice = '已根据 manifest 重建索引；发现 ' +
          result.value.recoveryIssueCount.toString() + ' 项异常，原文件已保留。';
      } else if (result.value.resumedDeletionCount > 0) {
        this.archiveNotice = '已完成 ' + result.value.resumedDeletionCount.toString() +
          ' 个上次中断的回收操作。';
      }
    }
    await this.refreshArchives();
  }

  private initializeRecoveredCaptures(): void {
    if (this.controller === undefined || this.pendingCapture !== undefined) {
      return;
    }
    const result = this.controller.recoverInterruptedCaptures();
    if (!result.ok || result.value === undefined) {
      if (result.error !== undefined) {
        this.errorMessage = this.errorText(result.error);
      }
      return;
    }
    this.recoveredCaptureQueue = result.value;
    this.activateNextRecoveredCapture();
  }

  private activateNextRecoveredCapture(): void {
    if (this.pendingCapture !== undefined || this.recoveredCaptureQueue.length === 0) {
      return;
    }
    const recovered: FinalizedCaptureSession | undefined = this.recoveredCaptureQueue.shift();
    if (recovered === undefined) {
      return;
    }
    this.pendingCapture = recovered;
    this.hasUnsavedRecording = true;
    this.elapsedMs = recovered.wav.durationMs;
    this.frameCount = Math.ceil(recovered.wav.sampleCount / CAPTURE_FRAME_SAMPLE_COUNT);
    this.captureStatus = recovered.pitchComplete ?
      '已恢复一段未保存录音' : '已修复一段异常中断录音（音高轨迹可能不完整）';
    this.errorMessage = '';
  }

  private async refreshArchives(): Promise<void> {
    if (this.archiveController === undefined || this.archiveLoading) {
      return;
    }
    this.archiveLoading = true;
    const result = await this.archiveController.listReady(
      this.archiveSearchText, this.archiveSortField, this.archiveDescending);
    this.archiveLoading = false;
    if (!result.ok) {
      this.errorMessage = this.errorText(result.error);
      return;
    }
    this.archiveItems = result.value === undefined ? [] : result.value;
  }

  private async exportArchive(item: ArchiveIndexRecord): Promise<void> {
    if (this.archiveController === undefined || this.exportingArchiveId.length > 0) {
      return;
    }
    this.exportingArchiveId = item.id;
    this.archiveNotice = '';
    const result = await this.archiveController.exportWav(item);
    this.exportingArchiveId = '';
    if (!result.ok || result.value === undefined) {
      this.errorMessage = this.errorText(result.error);
      return;
    }
    this.archiveNotice = '已导出到 Download：' + result.value.fileName;
  }

  private async exportFullBackup(): Promise<void> {
    if (this.backupExportService === undefined || this.backupBusy) {
      return;
    }
    this.backupBusy = true;
    this.errorMessage = '';
    this.archiveNotice = '';
    this.backupProgress = '正在准备完整备份…';
    const listener: FullBackupProgressListener = new BackupProgressUiListener((message: string): void => {
      this.backupProgress = message;
    });
    const result = await this.backupExportService.exportBackup(listener);
    this.backupBusy = false;
    if (!result.ok || result.value === undefined) {
      this.backupProgress = '';
      if (result.error?.code !== AppErrorCode.CANCELLED) {
        this.errorMessage = this.errorText(result.error);
      } else {
        this.archiveNotice = result.error.message;
      }
      return;
    }
    const receipt: FullBackupExportReceipt = result.value;
    this.backupProgress = '';
    this.archiveNotice = '完整备份已导出：' + receipt.fileName + '（' +
      receipt.archiveCount.toString() + ' 个存档，' + receipt.scoreCount.toString() + ' 份自编曲）';
  }

  private async importFullBackup(): Promise<void> {
    if (this.backupImportService === undefined || this.backupBusy) {
      return;
    }
    await this.stopArchivePlayback(true);
    this.backupBusy = true;
    this.errorMessage = '';
    this.archiveNotice = '';
    this.backupProgress = '正在准备导入完整备份…';
    const listener: FullBackupProgressListener = new BackupProgressUiListener((message: string): void => {
      this.backupProgress = message;
    });
    const result = await this.backupImportService.importBackup({
      restoreSettings: this.restoreBackupSettings
    }, listener);
    this.backupBusy = false;
    if (!result.ok || result.value === undefined) {
      this.backupProgress = '';
      if (result.error?.code !== AppErrorCode.CANCELLED) {
        this.errorMessage = this.errorText(result.error);
      } else {
        this.archiveNotice = result.error.message;
      }
      return;
    }
    const receipt: FullBackupImportReceipt = result.value;
    this.backupProgress = '';
    this.archiveNotice = '完整备份已导入：' + receipt.archiveCount.toString() + ' 个存档，' +
      receipt.scoreCount.toString() + ' 份自编曲' +
      (receipt.settingsRestored ? '，设置已恢复' : '，设置保持不变');
    await this.refreshArchives();
    this.refreshUserScores();
    if (receipt.settingsRestored) {
      await this.initializeSettings();
    }
  }

  private beginRename(item: ArchiveIndexRecord): void {
    this.deleteConfirmArchiveId = '';
    this.renamingArchiveId = item.id;
    this.renameDraft = item.title;
  }

  private cancelRename(): void {
    this.renamingArchiveId = '';
    this.renameDraft = '';
  }

  private async saveRename(item: ArchiveIndexRecord): Promise<void> {
    if (this.archiveController === undefined || this.archiveOperationId.length > 0) {
      return;
    }
    const title: string = this.renameDraft.trim();
    if (title.length === 0) {
      this.errorMessage = '存档标题不能为空';
      return;
    }
    this.archiveOperationId = item.id;
    this.errorMessage = '';
    const result = await this.archiveController.rename(item, title);
    this.archiveOperationId = '';
    if (!result.ok) {
      this.errorMessage = this.errorText(result.error);
      return;
    }
    if (result.value !== undefined) {
      const refreshedItems: ArchiveIndexRecord[] = [];
      for (let index: number = 0; index < this.archiveItems.length; index++) {
        const current: ArchiveIndexRecord = this.archiveItems[index];
        refreshedItems.push(current.id === item.id ? result.value : current);
      }
      this.archiveItems = refreshedItems;
    }
    this.cancelRename();
    this.archiveNotice = '存档标题已更新';
    await this.refreshArchives();
  }

  private requestDelete(item: ArchiveIndexRecord): void {
    this.cancelRename();
    this.deleteConfirmArchiveId = item.id;
  }

  private async confirmDelete(item: ArchiveIndexRecord): Promise<void> {
    if (this.archiveController === undefined || this.archiveOperationId.length > 0) {
      return;
    }
    this.archiveOperationId = item.id;
    this.errorMessage = '';
    if (this.playbackArchiveId === item.id) {
      await this.stopArchivePlayback(true);
    }
    const result = await this.archiveController.moveToTrash(item);
    this.archiveOperationId = '';
    if (!result.ok) {
      this.errorMessage = this.errorText(result.error);
      return;
    }
    this.deleteConfirmArchiveId = '';
    this.archiveNotice = '存档已移入应用内回收目录';
    await this.refreshArchives();
  }

  private async toggleArchivePlayback(item: ArchiveIndexRecord): Promise<void> {
    if (this.archiveController === undefined || this.archiveTimelineLoader === undefined ||
      this.archiveOperationId.length > 0 || this.archiveTimelineLoading) {
      return;
    }
    if (this.playbackActive && this.playbackArchiveId === item.id) {
      const result = this.playbackPaused ? await this.archiveController.resumePlayback() :
        await this.archiveController.pausePlayback();
      if (!result.ok) {
        this.errorMessage = this.errorText(result.error);
        return;
      }
      this.playbackPaused = !this.playbackPaused;
      return;
    }
    if (this.playbackActive) {
      await this.stopArchivePlayback(false);
    }
    if (this.timelineArchiveId !== item.id) {
      this.archiveTimelineLoading = true;
      this.archiveTimelineNotice = '正在读取波形与音高轨迹…';
      this.errorMessage = '';
      const timelineResult = this.archiveTimelineLoader.load(item);
      this.archiveTimelineLoading = false;
      if (!timelineResult.ok || timelineResult.value === undefined) {
        this.archiveTimelineNotice = '';
        this.errorMessage = this.errorText(timelineResult.error);
        return;
      }
      const timeline: LoadedArchiveTimeline = timelineResult.value;
      this.timelineArchiveId = item.id;
      this.timelineArchiveTitle = item.title;
      this.timelinePitchPoints = timeline.pitchPoints;
      this.timelineWaveformBuckets = timeline.waveformBuckets;
      this.timelineSampleRateHz = timeline.sampleRateHz;
      this.timelineTotalSampleCount = timeline.totalSampleCount;
      this.timelineCursorSampleIndex = 0;
      this.archiveTimelineNotice = '已加载 ' + timeline.pitchPoints.length.toString() +
        ' 个音高点、' + timeline.waveformBuckets.length.toString() + ' 个波形桶';
      this.resetTimelineViewport();
    }
    if (this.playbackArchiveId !== item.id) {
      this.playbackArchiveId = item.id;
      this.playbackPositionMs = 0;
      this.playbackSampleIndex = 0;
    }
    if (this.playbackSampleIndex >= item.sampleCount) {
      this.playbackPositionMs = 0;
      this.playbackSampleIndex = 0;
      this.timelineCursorSampleIndex = 0;
      this.scheduleTimelineDraw();
    }
    const archiveId: string = item.id;
    const listener: PlaybackListener = new ArchivePlaybackListener(
      (progress: PlaybackProgress): void => {
        if (this.playbackArchiveId !== archiveId ||
          (this.playbackToken !== 0 && progress.token !== this.playbackToken)) {
          return;
        }
        this.playbackToken = progress.token;
        this.playbackPositionMs = progress.positionMs;
        this.playbackDurationMs = progress.durationMs;
        this.playbackSampleIndex = progress.sampleIndex;
        this.timelineCursorSampleIndex = progress.sampleIndex;
        this.scheduleTimelineDraw();
      },
      (token: number): void => {
        if (this.playbackArchiveId === archiveId && this.playbackToken === token) {
          this.playbackActive = false;
          this.playbackPaused = false;
          this.playbackSampleIndex = item.sampleCount;
          this.timelineCursorSampleIndex = item.sampleCount;
          this.scheduleTimelineDraw();
        }
      },
      (error: AppError): void => {
        if (this.playbackArchiveId === archiveId) {
          this.playbackActive = false;
          this.playbackPaused = false;
          this.errorMessage = this.errorText(error);
        }
      }
    );
    this.playbackToken = 0;
    const result = await this.archiveController.startPlayback(item, this.playbackSampleIndex, listener);
    if (!result.ok || result.value === undefined) {
      this.errorMessage = this.errorText(result.error);
      this.playbackActive = false;
      return;
    }
    this.playbackToken = result.value.token;
    this.playbackDurationMs = result.value.durationMs;
    this.playbackActive = true;
    this.playbackPaused = false;
  }

  private async stopArchivePlayback(resetSelection: boolean): Promise<void> {
    if (this.archiveController !== undefined) {
      const result = await this.archiveController.stopPlayback();
      if (!result.ok) {
        this.errorMessage = this.errorText(result.error);
      }
    }
    this.playbackActive = false;
    this.playbackPaused = false;
    this.playbackToken = 0;
    if (resetSelection) {
      this.playbackArchiveId = '';
      this.playbackPositionMs = 0;
      this.playbackDurationMs = 0;
      this.playbackSampleIndex = 0;
      if (this.timelineArchiveId.length > 0) {
        this.timelineArchiveId = '';
        this.timelineArchiveTitle = '';
        this.archiveTimelineNotice = '';
        this.timelinePitchPoints = [];
        this.timelineWaveformBuckets = [];
        this.timelineCursorSampleIndex = 0;
        this.timelineTotalSampleCount = 0;
        this.timelineSampleRateHz = 22050;
      }
    }
  }

  private async stopCapture(reason: string = ''): Promise<void> {
    if (this.captureStopTask !== undefined) {
      await this.captureStopTask;
      return;
    }
    const task: Promise<void> = this.stopCaptureInternal(reason);
    this.captureStopTask = task;
    await task;
    if (this.captureStopTask === task) {
      this.captureStopTask = undefined;
    }
  }

  private async stopCaptureInternal(reason: string): Promise<void> {
    const startTask: Promise<OperationResult<CaptureHandle>> | undefined = this.captureStartTask;
    if (startTask !== undefined) {
      await startTask;
    }
    if (this.controller === undefined || !this.controller.isCapturing()) {
      this.capturing = false;
      this.captureTransitioning = false;
      return;
    }
    this.captureTransitioning = true;
    this.captureStatus = '正在停止…';
    const result = await this.controller.stop();
    this.capturing = false;
    this.captureTransitioning = false;
    this.captureStatus = result.ok ? (reason.length > 0 ? reason : '已停止') : '停止失败';
    if (!result.ok) {
      this.errorMessage = this.errorText(result.error);
      return;
    }
    if (result.value !== undefined) {
      this.pendingCapture = result.value;
      this.hasUnsavedRecording = true;
    }
    this.scheduleTimelineDraw();
  }

  private appendTimelineFrame(frame: AudioFrame): void {
    let minimum: number = 32767;
    let maximum: number = -32768;
    for (let index: number = 0; index < frame.validSampleCount; index++) {
      const sample: number = frame.samples[index];
      minimum = Math.min(minimum, sample);
      maximum = Math.max(maximum, sample);
    }
    if (frame.validSampleCount > 0) {
      this.timelineWaveformBuckets.push({
        firstSampleIndex: frame.firstSampleIndex,
        sampleCount: frame.validSampleCount,
        minAmplitude: minimum,
        maxAmplitude: maximum
      });
      if (this.timelineWaveformBuckets.length > 2000) {
        this.timelineWaveformBuckets.splice(0, this.timelineWaveformBuckets.length - 2000);
      }
      this.timelineCursorSampleIndex = frame.firstSampleIndex + frame.validSampleCount;
      this.timelineTotalSampleCount = this.timelineCursorSampleIndex;
      this.timelineSampleRateHz = frame.sampleRateHz;
      this.scheduleTimelineDraw();
    }
  }

  private resetTimelineViewport(): void {
    this.timelineFollowCursor = true;
    this.timelineStartSampleIndex = 0;
    this.timelineVisibleSampleCount = this.timelineSampleRateHz * 10;
    this.timelineMinPitchCoordinate = 13;
    this.timelineMaxPitchCoordinate = 85;
    this.timelineAutoPitch = true;
    this.updateTimelineViewportNotice();
    this.scheduleTimelineDraw();
  }

  private toggleTimelineFollow(): void {
    this.timelineFollowCursor = !this.timelineFollowCursor;
    if (this.timelineFollowCursor) {
      const visibleSamples: number = Math.max(1, Math.round(this.timelineVisibleSampleCount));
      this.timelineStartSampleIndex = resolveFollowStartSample(
        this.timelineStartSampleIndex, this.timelineCursorSampleIndex, visibleSamples, true);
    }
    this.updateTimelineViewportNotice();
    this.scheduleTimelineDraw();
  }

  private zoomTimeline(factor: number): void {
    const width: number = this.timelineContext.width;
    if (width <= 0 || !Number.isFinite(factor) || factor <= 0) {
      return;
    }
    const currentSamplesPerPixel: number = this.timelineVisibleSampleCount / width;
    const newSamplesPerPixel: number = zoomSamplesPerPixel(currentSamplesPerPixel, factor,
      this.timelineSampleRateHz * 0.5 / width, this.timelineSampleRateHz * 120 / width);
    const centerSample: number = this.timelineStartSampleIndex +
      Math.round(width * 0.5 * currentSamplesPerPixel);
    this.timelineVisibleSampleCount = Math.max(1, Math.round(newSamplesPerPixel * width));
    this.timelineStartSampleIndex = Math.max(0,
      centerSample - Math.round(width * 0.5 * newSamplesPerPixel));
    this.timelineStartSampleIndex = Math.min(
      Math.max(this.timelineCursorSampleIndex, this.timelineTotalSampleCount), this.timelineStartSampleIndex);
    this.timelineFollowCursor = false;
    this.updateTimelineViewportNotice();
    this.scheduleTimelineDraw();
  }

  private beginTimelinePan(): void {
    this.timelinePanStartSampleIndex = this.timelineStartSampleIndex;
    this.timelinePanStartMinPitch = this.timelineMinPitchCoordinate;
    this.timelinePanStartMaxPitch = this.timelineMaxPitchCoordinate;
  }

  private updateTimelinePan(event: GestureEvent): void {
    const width: number = this.timelineContext.width;
    const height: number = this.timelineContext.height;
    if (width <= 0 || height <= 0) {
      return;
    }
    if (Math.abs(event.offsetX) >= Math.abs(event.offsetY)) {
      const samplesPerPixel: number = this.timelineVisibleSampleCount / width;
      this.timelineStartSampleIndex = Math.min(
        Math.max(this.timelineCursorSampleIndex, this.timelineTotalSampleCount),
        panViewportStartSample(this.timelinePanStartSampleIndex, -event.offsetX, samplesPerPixel));
      this.timelineFollowCursor = false;
    } else if (!this.userSettings.verticalLock) {
      const startRange: TimelinePitchRange = {
        minPitchCoordinate: this.timelinePanStartMinPitch,
        maxPitchCoordinate: this.timelinePanStartMaxPitch
      };
      const span: number = startRange.maxPitchCoordinate - startRange.minPitchCoordinate;
      const range: TimelinePitchRange = panPitchRange(
        startRange, event.offsetY * span / Math.max(1, height - 44), false);
      this.timelineMinPitchCoordinate = range.minPitchCoordinate;
      this.timelineMaxPitchCoordinate = range.maxPitchCoordinate;
      this.timelineAutoPitch = false;
    }
    this.updateTimelineViewportNotice();
    this.scheduleTimelineDraw();
  }

  private beginTimelinePinch(event: GestureEvent): void {
    const width: number = this.timelineContext.width;
    if (width <= 0) {
      return;
    }
    this.timelinePinchStartSamplesPerPixel = this.timelineVisibleSampleCount / width;
    this.timelinePinchAnchorSample = this.timelineStartSampleIndex +
      Math.round(event.pinchCenterX * this.timelinePinchStartSamplesPerPixel);
  }

  private updateTimelinePinch(event: GestureEvent): void {
    const width: number = this.timelineContext.width;
    if (width <= 0 || this.timelinePinchStartSamplesPerPixel <= 0 || event.scale <= 0) {
      return;
    }
    const newSamplesPerPixel: number = zoomSamplesPerPixel(
      this.timelinePinchStartSamplesPerPixel, 1 / event.scale,
      this.timelineSampleRateHz * 0.5 / width, this.timelineSampleRateHz * 120 / width);
    this.timelineVisibleSampleCount = Math.max(1, Math.round(newSamplesPerPixel * width));
    this.timelineStartSampleIndex = Math.max(0, this.timelinePinchAnchorSample -
      Math.round(event.pinchCenterX * newSamplesPerPixel));
    this.timelineStartSampleIndex = Math.min(
      Math.max(this.timelineCursorSampleIndex, this.timelineTotalSampleCount), this.timelineStartSampleIndex);
    this.timelineFollowCursor = false;
    this.updateTimelineViewportNotice();
    this.scheduleTimelineDraw();
  }

  private enableTimelineAutoPitch(): void {
    this.timelineAutoPitch = true;
    this.scheduleTimelineDraw();
  }

  private updateTimelineViewportNotice(): void {
    const seconds: number = this.timelineVisibleSampleCount / this.timelineSampleRateHz;
    const horizontal: string = this.timelineFollowCursor ? '跟随' : '浏览';
    const vertical: string = this.userSettings.verticalLock ? '纵向锁定' :
      (this.timelineAutoPitch ? '纵向自动' : '纵向手动');
    this.timelineViewportNotice = horizontal + ' · ' + seconds.toFixed(1) + ' 秒 · ' + vertical;
  }

  private scheduleTimelineDraw(): void {
    if (this.timelineDrawScheduled) {
      return;
    }
    this.timelineDrawScheduled = true;
    setTimeout((): void => {
      this.timelineDrawScheduled = false;
      this.drawTimeline();
    }, 48);
  }

  private drawTimeline(): void {
    const context: CanvasRenderingContext2D = this.timelineContext;
    const width: number = context.width;
    const height: number = context.height;
    if (width <= 0 || height <= 0) {
      return;
    }
    context.clearRect(0, 0, width, height);
    context.fillStyle = '#F7F9FC';
    context.fillRect(0, 0, width, height);

    const top: number = 18;
    const bottom: number = 26;
    const plotHeight: number = Math.max(1, height - top - bottom);
    const sampleRateHz: number = this.timelineSampleRateHz;
    const visibleSamples: number = Math.max(1, Math.round(this.timelineVisibleSampleCount));
    const samplesPerPixel: number = visibleSamples / width;
    this.timelineStartSampleIndex = resolveFollowStartSample(
      this.timelineStartSampleIndex, this.timelineCursorSampleIndex,
      visibleSamples, this.timelineFollowCursor);
    const startSampleIndex: number = this.timelineStartSampleIndex;
    const viewport: TimelineViewport = {
      width: width,
      height: plotHeight,
      sampleRateHz: sampleRateHz,
      startSampleIndex: startSampleIndex,
      samplesPerPixel: samplesPerPixel,
      minPitchCoordinate: this.timelineMinPitchCoordinate,
      maxPitchCoordinate: this.timelineMaxPitchCoordinate
    };
    const endSampleIndex: number = visibleEndSample(viewport) === undefined ?
      startSampleIndex + visibleSamples : visibleEndSample(viewport) as number;
    const visiblePitchPoints: PitchPoint[] = clipPitchPoints(
      this.timelinePitchPoints, startSampleIndex, endSampleIndex);
    if (this.timelineAutoPitch) {
      const range: TimelinePitchRange = resolvePitchRange(visiblePitchPoints, {
        minPitchCoordinate: this.timelineMinPitchCoordinate,
        maxPitchCoordinate: this.timelineMaxPitchCoordinate
      }, this.userSettings.verticalLock);
      this.timelineMinPitchCoordinate = range.minPitchCoordinate;
      this.timelineMaxPitchCoordinate = range.maxPitchCoordinate;
    }
    const minPitchCoordinate: number = this.timelineMinPitchCoordinate;
    const maxPitchCoordinate: number = this.timelineMaxPitchCoordinate;

    context.lineWidth = 1;
    context.font = '10px sans-serif';
    context.textAlign = 'left';
    context.textBaseline = 'top';
    for (let coordinate: number = 4; coordinate <= 88; coordinate += 12) {
      if (coordinate < minPitchCoordinate || coordinate > maxPitchCoordinate) {
        continue;
      }
      const yValue: number | undefined = pitchCoordinateToY(
        coordinate, minPitchCoordinate, maxPitchCoordinate, plotHeight);
      if (yValue === undefined) {
        continue;
      }
      const y: number = top + yValue;
      context.strokeStyle = '#DFE5EE';
      context.beginPath();
      context.moveTo(0, y);
      context.lineTo(width, y);
      context.stroke();
      context.fillStyle = '#7B879A';
      context.fillText('C' + Math.floor((coordinate - 4) / 12 + 1).toString(), 4, y + 2);
    }

    const ticks: TimelineTick[] = buildTimelineTicks(viewport, 64);
    for (let index: number = 0; index < ticks.length; index++) {
      const tick: TimelineTick = ticks[index];
      context.strokeStyle = '#E8ECF2';
      context.beginPath();
      context.moveTo(tick.x, top);
      context.lineTo(tick.x, height - bottom);
      context.stroke();
      context.fillStyle = '#687386';
      context.fillText(tick.label, tick.x + 3, height - 17);
    }

    if (this.userSettings.showWaveform) {
      const buckets: TimelineWaveformBucket[] = clipWaveformBuckets(
        this.timelineWaveformBuckets, startSampleIndex, endSampleIndex);
      const waveCenter: number = top + plotHeight * 0.82;
      const waveScale: number = plotHeight * 0.12 / 32768;
      context.strokeStyle = '#9AA8BD';
      context.lineWidth = 1;
      for (let index: number = 0; index < buckets.length; index++) {
        const bucket: TimelineWaveformBucket = buckets[index];
        const x: number | undefined = sampleIndexToX(
          bucket.firstSampleIndex, startSampleIndex, samplesPerPixel);
        if (x !== undefined) {
          context.beginPath();
          context.moveTo(x, waveCenter - bucket.maxAmplitude * waveScale);
          context.lineTo(x, waveCenter - bucket.minAmplitude * waveScale);
          context.stroke();
        }
      }
    }

    if (this.userSettings.showLivePitch) {
      context.strokeStyle = '#315EFB';
      context.lineWidth = 2;
      context.beginPath();
      let drawing: boolean = false;
      let previousSampleIndex: number = -1;
      for (let index: number = 0; index < visiblePitchPoints.length; index++) {
        const point: PitchPoint = visiblePitchPoints[index];
        const coordinate: number | undefined = frequencyToPitchCoordinate(point.hz);
        const x: number | undefined = sampleIndexToX(point.sampleIndex, startSampleIndex, samplesPerPixel);
        const yValue: number | undefined = coordinate === undefined ? undefined :
          pitchCoordinateToY(coordinate, minPitchCoordinate, maxPitchCoordinate, plotHeight);
        if (x === undefined || yValue === undefined) {
          continue;
        }
        const y: number = top + yValue;
        if (!drawing || point.sampleIndex - previousSampleIndex > 4096) {
          context.moveTo(x, y);
          drawing = true;
        } else {
          context.lineTo(x, y);
        }
        previousSampleIndex = point.sampleIndex;
      }
      context.stroke();
    }

    const cursorX: number | undefined = sampleIndexToX(
      this.timelineCursorSampleIndex, startSampleIndex, samplesPerPixel);
    if (cursorX !== undefined) {
      context.strokeStyle = '#B42318';
      context.lineWidth = 2;
      context.beginPath();
      context.moveTo(cursorX, top);
      context.lineTo(cursorX, height - bottom);
      context.stroke();
    }
  }

  private defaultArchiveTitle(): string {
    const value: Date = new Date();
    const pad = (part: number): string => part < 10 ? '0' + part.toString() : part.toString();
    return '录音 ' + value.getFullYear().toString() + '-' + pad(value.getMonth() + 1) + '-' +
      pad(value.getDate()) + ' ' + pad(value.getHours()) + ':' + pad(value.getMinutes()) + ':' +
      pad(value.getSeconds());
  }

  private async saveCurrentCapture(): Promise<void> {
    if (this.pendingCapture === undefined || this.archiveController === undefined || this.savingArchive) {
      return;
    }
    this.savingArchive = true;
    this.errorMessage = '';
    const capture: FinalizedCaptureSession = this.pendingCapture;
    const result = await this.archiveController.saveRecording(
      capture.wav, capture.sidecars, this.defaultArchiveTitle(), capture.pitchComplete);
    this.savingArchive = false;
    if (!result.ok) {
      this.errorMessage = this.errorText(result.error);
      return;
    }
    this.pendingCapture = undefined;
    this.hasUnsavedRecording = false;
    this.captureStatus = '已保存到本地存档';
    if (this.controller !== undefined) {
      const cleanup = this.controller.cleanupCapture(capture);
      if (!cleanup.ok) {
        this.archiveNotice = '录音已保存，但工作副本清理失败；下次启动将继续尝试恢复。';
      }
    }
    await this.refreshArchives();
    this.activateNextRecoveredCapture();
  }

  private discardCurrentCapture(): void {
    const capture: FinalizedCaptureSession | undefined = this.pendingCapture;
    let cleanupFailed: boolean = false;
    if (capture !== undefined && this.controller !== undefined) {
      const cleanup = this.controller.cleanupCapture(capture);
      if (!cleanup.ok) {
        cleanupFailed = true;
        this.errorMessage = this.errorText(cleanup.error);
      }
    }
    this.pendingCapture = undefined;
    this.hasUnsavedRecording = false;
    this.captureStatus = '就绪';
    if (!cleanupFailed) {
      this.errorMessage = '';
    }
    this.activateNextRecoveredCapture();
  }

  private initializeEditor(): void {
    this.refreshUserScores();
    if (this.userScoreRepository !== undefined) {
      this.editorScore = this.userScoreRepository.create();
    }
    this.editorSelectionStart = -1;
    this.editorSelectionEnd = -1;
    this.editorDirty = false;
    this.editorUndoStack.clear();
  }

  private refreshUserScores(): void {
    if (this.userScoreRepository === undefined) {
      return;
    }
    const result = this.userScoreRepository.list();
    if (!result.ok) {
      this.editorNotice = this.errorText(result.error);
      return;
    }
    this.editorScores = result.value === undefined ? [] : result.value;
  }

  private currentEditorSelection(): ScoreSelection | undefined {
    if (this.editorSelectionStart < 0 || this.editorSelectionEnd < 0 ||
      this.editorScore.events.length === 0) {
      return undefined;
    }
    return {
      startIndex: Math.min(this.editorSelectionStart, this.editorSelectionEnd),
      endIndex: Math.max(this.editorSelectionStart, this.editorSelectionEnd)
    };
  }

  private applyEditorMutation(next: Score, notice: string): void {
    this.editorUndoStack.push(this.editorScore);
    this.editorScore = normalizeScoreTimeline(next);
    this.editorDirty = true;
    this.editorDeleteConfirm = false;
    this.editorNotice = notice;
  }

  private selectEditorEvent(index: number): void {
    if (index < 0 || index >= this.editorScore.events.length) {
      return;
    }
    this.editorSelectionStart = index;
    this.editorSelectionEnd = index;
    const event: ScoreEvent = this.editorScore.events[index];
    this.editorDurationBeats = event.dotted === true ? event.durationBeats / 1.5 : event.durationBeats;
  }

  private extendEditorSelection(delta: number): void {
    if (this.editorScore.events.length === 0) {
      return;
    }
    if (this.editorSelectionStart < 0 || this.editorSelectionEnd < 0) {
      this.selectEditorEvent(0);
      return;
    }
    this.editorSelectionEnd = Math.max(0, Math.min(this.editorScore.events.length - 1,
      this.editorSelectionEnd + delta));
  }

  private insertEditorDegree(degree: number): void {
    const key: string = this.editorScore.keySignature === undefined ? 'C' : this.editorScore.keySignature;
    const made = makeEditorEvent(util.generateRandomUUID().toLowerCase(), degree, key,
      this.editorDurationBeats);
    if (!made.ok || made.value === undefined) {
      this.editorNotice = this.errorText(made.error);
      return;
    }
    const selection: ScoreSelection | undefined = this.currentEditorSelection();
    const insertIndex: number = selection === undefined ? this.editorScore.events.length : selection.endIndex + 1;
    const result = insertEvents(this.editorScore, insertIndex, [made.value]);
    if (!result.ok || result.value === undefined) {
      this.editorNotice = this.errorText(result.error);
      return;
    }
    this.applyEditorMutation(result.value, degree === 0 ? '已插入休止符' : '已插入简谱 ' + degree.toString());
    this.editorSelectionStart = insertIndex;
    this.editorSelectionEnd = insertIndex;
  }

  private copyEditorSelection(): void {
    const selection: ScoreSelection | undefined = this.currentEditorSelection();
    if (selection === undefined) {
      this.editorNotice = '请先选择要复制的音符';
      return;
    }
    this.editorClipboard = [];
    for (let index: number = selection.startIndex; index <= selection.endIndex; index++) {
      this.editorClipboard.push(cloneScoreEvent(this.editorScore.events[index]));
    }
    this.editorNotice = '已复制 ' + this.editorClipboard.length.toString() + ' 个事件';
  }

  private pasteEditorClipboard(): void {
    if (this.editorClipboard.length === 0) {
      this.editorNotice = '剪贴板为空';
      return;
    }
    const events: ScoreEvent[] = [];
    const groupMap: Map<string, string> = new Map<string, string>();
    for (let index: number = 0; index < this.editorClipboard.length; index++) {
      const event: ScoreEvent = cloneScoreEvent(this.editorClipboard[index]);
      event.id = util.generateRandomUUID().toLowerCase();
      if (event.tupletGroupId !== undefined) {
        let groupId: string | undefined = groupMap.get(event.tupletGroupId);
        if (groupId === undefined) {
          groupId = util.generateRandomUUID().toLowerCase();
          groupMap.set(event.tupletGroupId, groupId);
        }
        event.tupletGroupId = groupId;
      }
      events.push(event);
    }
    const selection: ScoreSelection | undefined = this.currentEditorSelection();
    const insertIndex: number = selection === undefined ? this.editorScore.events.length : selection.endIndex + 1;
    const result = insertEvents(this.editorScore, insertIndex, events);
    if (!result.ok || result.value === undefined) {
      this.editorNotice = this.errorText(result.error);
      return;
    }
    this.applyEditorMutation(result.value, '已粘贴 ' + events.length.toString() + ' 个事件');
    this.editorSelectionStart = insertIndex;
    this.editorSelectionEnd = insertIndex + events.length - 1;
  }

  private deleteEditorSelection(): void {
    const selection: ScoreSelection | undefined = this.currentEditorSelection();
    if (selection === undefined) {
      this.editorNotice = '请先选择要删除的音符';
      return;
    }
    const result = replaceSelection(this.editorScore, selection, []);
    if (!result.ok || result.value === undefined) {
      this.editorNotice = this.errorText(result.error);
      return;
    }
    this.applyEditorMutation(result.value, '已删除选区');
    if (result.value.events.length === 0) {
      this.editorSelectionStart = -1;
      this.editorSelectionEnd = -1;
    } else {
      const nextIndex: number = Math.min(selection.startIndex, result.value.events.length - 1);
      this.editorSelectionStart = nextIndex;
      this.editorSelectionEnd = nextIndex;
    }
  }

  private undoEditor(): void {
    const previous: Score | undefined = this.editorUndoStack.pop();
    if (previous === undefined) {
      this.editorNotice = '没有可撤销的操作';
      return;
    }
    this.editorScore = previous;
    this.editorDirty = true;
    if (this.editorScore.events.length === 0) {
      this.editorSelectionStart = -1;
      this.editorSelectionEnd = -1;
    } else {
      const index: number = Math.min(Math.max(0, this.editorSelectionStart), this.editorScore.events.length - 1);
      this.editorSelectionStart = index;
      this.editorSelectionEnd = index;
    }
    this.editorNotice = '已撤销上一步';
  }

  private updateEditorTitle(title: string): void {
    if (title === this.editorScore.title) {
      return;
    }
    const next: Score = cloneScore(this.editorScore);
    next.title = title;
    this.editorScore = next;
    this.editorDirty = true;
  }

  private updateEditorTempo(delta: number): void {
    const next: Score = cloneScore(this.editorScore);
    next.bpm = Math.max(20, Math.min(400, next.bpm + delta));
    this.applyEditorMutation(next, '速度已更新');
  }

  private updateEditorTimeSignature(beatsDelta: number, beatUnit?: number): void {
    const next: Score = cloneScore(this.editorScore);
    next.beatsPerBar = Math.max(1, Math.min(16, next.beatsPerBar + beatsDelta));
    if (beatUnit !== undefined) {
      next.beatUnit = beatUnit;
    }
    this.applyEditorMutation(next, '拍号已更新');
  }

  private updateEditorKey(key: string): void {
    const next: Score = cloneScore(this.editorScore);
    next.keySignature = key;
    for (let index: number = 0; index < next.events.length; index++) {
      const event: ScoreEvent = next.events[index];
      if (event.kind !== ScoreEventKind.NOTE || event.scaleDegree === undefined) {
        continue;
      }
      const pitch: number | undefined = pitchForDegree(key, event.scaleDegree,
        event.octaveOffset === undefined ? 0 : event.octaveOffset,
        event.accidental === undefined ? 0 : event.accidental);
      if (pitch === undefined) {
        this.editorNotice = '换调后有音符超出 A0–C8，已取消';
        return;
      }
      event.pitchSemitone = pitch;
    }
    this.applyEditorMutation(next, '调号已更新为 1=' + key);
  }

  private updateEditorSelectionPitch(octaveDelta: number, accidental?: number): void {
    const selection: ScoreSelection | undefined = this.currentEditorSelection();
    if (selection === undefined) {
      this.editorNotice = '请先选择音符';
      return;
    }
    const next: Score = cloneScore(this.editorScore);
    const key: string = next.keySignature === undefined ? 'C' : next.keySignature;
    for (let index: number = selection.startIndex; index <= selection.endIndex; index++) {
      const event: ScoreEvent = next.events[index];
      if (event.kind !== ScoreEventKind.NOTE || event.scaleDegree === undefined) {
        continue;
      }
      const octave: number = (event.octaveOffset === undefined ? 0 : event.octaveOffset) + octaveDelta;
      const nextAccidental: number = accidental === undefined ?
        (event.accidental === undefined ? 0 : event.accidental) : accidental;
      const pitch: number | undefined = pitchForDegree(key, event.scaleDegree, octave, nextAccidental);
      if (pitch === undefined) {
        this.editorNotice = '修改后音高超出 A0–C8，已取消';
        return;
      }
      event.octaveOffset = octave;
      event.accidental = nextAccidental;
      event.pitchSemitone = pitch;
    }
    this.applyEditorMutation(next, accidental === undefined ? '选区八度已更新' : '选区变音已更新');
  }

  private setEditorSelectionDuration(durationBeats: number): void {
    this.editorDurationBeats = durationBeats;
    const selection: ScoreSelection | undefined = this.currentEditorSelection();
    if (selection === undefined) {
      this.editorNotice = '插入时值已设为 ' + durationBeats.toString() + ' 拍';
      return;
    }
    const next: Score = cloneScore(this.editorScore);
    for (let index: number = selection.startIndex; index <= selection.endIndex; index++) {
      next.events[index].durationBeats = durationBeats;
      next.events[index].dotted = false;
      next.events[index].tupletGroupId = undefined;
    }
    this.applyEditorMutation(next, '选区时值已更新');
  }

  private toggleEditorDotted(): void {
    const selection: ScoreSelection | undefined = this.currentEditorSelection();
    if (selection === undefined) {
      this.editorNotice = '请先选择音符';
      return;
    }
    const next: Score = cloneScore(this.editorScore);
    for (let index: number = selection.startIndex; index <= selection.endIndex; index++) {
      const event: ScoreEvent = next.events[index];
      if (event.dotted === true) {
        event.durationBeats /= 1.5;
        event.dotted = false;
      } else {
        event.durationBeats *= 1.5;
        event.dotted = true;
      }
    }
    this.applyEditorMutation(next, '已切换附点');
  }

  private toggleEditorTie(): void {
    const selection: ScoreSelection | undefined = this.currentEditorSelection();
    if (selection === undefined || selection.startIndex !== selection.endIndex || selection.startIndex === 0) {
      this.editorNotice = '连线需单选一个非首音符，并与前一音符同音高';
      return;
    }
    const index: number = selection.startIndex;
    const next: Score = cloneScore(this.editorScore);
    const event: ScoreEvent = next.events[index];
    if (event.kind !== ScoreEventKind.NOTE || next.events[index - 1].kind !== ScoreEventKind.NOTE ||
      next.events[index - 1].pitchSemitone !== event.pitchSemitone) {
      this.editorNotice = '连线两端必须是相邻同音高音符';
      return;
    }
    event.tieFromPrevious = event.tieFromPrevious !== true;
    this.applyEditorMutation(next, event.tieFromPrevious === true ? '已添加连线' : '已移除连线');
  }

  private applyEditorTriplet(): void {
    const selection: ScoreSelection | undefined = this.currentEditorSelection();
    if (selection === undefined) {
      this.editorNotice = '请连续选择 3 个相同时值事件';
      return;
    }
    const result = applyTriplet(this.editorScore, selection, util.generateRandomUUID().toLowerCase());
    if (!result.ok || result.value === undefined) {
      this.editorNotice = this.errorText(result.error);
      return;
    }
    this.applyEditorMutation(result.value, '已应用三连音');
  }

  private updateEditorGrace(delta: number, remove: boolean = false): void {
    const selection: ScoreSelection | undefined = this.currentEditorSelection();
    if (selection === undefined || selection.startIndex !== selection.endIndex) {
      this.editorNotice = '倚音一次只能设置一个主音符';
      return;
    }
    const next: Score = cloneScore(this.editorScore);
    const event: ScoreEvent = next.events[selection.startIndex];
    if (event.kind !== ScoreEventKind.NOTE || event.pitchSemitone === undefined) {
      this.editorNotice = '休止符不能设置倚音';
      return;
    }
    if (remove) {
      event.gracePitchSemitone = undefined;
    } else {
      const current: number = event.gracePitchSemitone === undefined ? event.pitchSemitone - 1 :
        event.gracePitchSemitone;
      event.gracePitchSemitone = Math.max(0, Math.min(87, current + delta));
    }
    this.applyEditorMutation(next, remove ? '已移除倚音' : '倚音音高已更新');
  }

  private requestNewEditorScore(): void {
    if (this.editorDirty) {
      this.editorPendingAction = 'new';
      this.editorLeaveConfirm = true;
      return;
    }
    this.createNewEditorScore();
  }

  private createNewEditorScore(): void {
    if (this.userScoreRepository === undefined) {
      return;
    }
    this.editorScore = this.userScoreRepository.create();
    this.editorSelectionStart = -1;
    this.editorSelectionEnd = -1;
    this.editorUndoStack.clear();
    this.editorDirty = false;
    this.editorNotice = '已新建空白曲谱';
    this.editorLeaveConfirm = false;
  }

  private requestOpenEditorScore(id: string): void {
    if (this.editorDirty) {
      this.editorPendingAction = 'open';
      this.editorPendingScoreId = id;
      this.editorLeaveConfirm = true;
      return;
    }
    this.openEditorScore(id);
  }

  private openEditorScore(id: string): void {
    if (this.userScoreRepository === undefined) {
      return;
    }
    const result = this.userScoreRepository.load(id);
    if (!result.ok || result.value === undefined) {
      this.editorNotice = this.errorText(result.error);
      return;
    }
    this.editorScore = result.value;
    this.editorSelectionStart = result.value.events.length === 0 ? -1 : 0;
    this.editorSelectionEnd = this.editorSelectionStart;
    this.editorUndoStack.clear();
    this.editorDirty = false;
    this.editorDeleteConfirm = false;
    this.editorLeaveConfirm = false;
    this.editorNotice = '已打开：' + result.value.title;
  }

  private saveEditorScore(): boolean {
    if (this.userScoreRepository === undefined) {
      return false;
    }
    const normalized: Score = normalizeScoreTimeline(this.editorScore);
    const validation = validateUserScore(normalized, true);
    if (!validation.ok) {
      this.editorNotice = this.errorText(validation.error);
      return false;
    }
    const result = this.userScoreRepository.save(normalized);
    if (!result.ok || result.value === undefined) {
      this.editorNotice = this.errorText(result.error);
      return false;
    }
    this.editorScore = result.value;
    this.editorDirty = false;
    this.editorNotice = '曲谱已保存到应用数据目录';
    this.refreshUserScores();
    return true;
  }

  private saveEditorCopy(): void {
    if (this.userScoreRepository === undefined) {
      return;
    }
    const result = this.userScoreRepository.saveCopy(normalizeScoreTimeline(this.editorScore));
    if (!result.ok || result.value === undefined) {
      this.editorNotice = this.errorText(result.error);
      return;
    }
    this.editorScore = result.value;
    this.editorDirty = false;
    this.editorUndoStack.clear();
    this.editorNotice = '已另存为：' + result.value.title;
    this.refreshUserScores();
  }

  private deleteEditorScore(): void {
    if (this.userScoreRepository === undefined) {
      return;
    }
    const result = this.userScoreRepository.delete(this.editorScore.id);
    if (!result.ok) {
      this.editorNotice = this.errorText(result.error);
      return;
    }
    this.refreshUserScores();
    this.createNewEditorScore();
    this.editorNotice = '自编曲已删除';
  }

  private executeEditorPendingAction(): void {
    const action: string = this.editorPendingAction;
    const scoreId: string = this.editorPendingScoreId;
    const route: AppRoute = this.editorPendingRoute;
    this.editorPendingAction = '';
    this.editorPendingScoreId = '';
    this.editorLeaveConfirm = false;
    if (action === 'new') {
      this.createNewEditorScore();
    } else if (action === 'open') {
      this.openEditorScore(scoreId);
    } else if (action === 'route') {
      this.navigateResolved(route);
    }
  }

  private confirmEditorSaveBeforeAction(): void {
    if (this.saveEditorScore()) {
      this.executeEditorPendingAction();
    }
  }

  private discardEditorBeforeAction(): void {
    this.editorDirty = false;
    this.executeEditorPendingAction();
  }

  private editorEventLabel(event: ScoreEvent): string {
    if (event.kind === ScoreEventKind.REST) {
      return '0 · ' + event.durationBeats.toFixed(2) + '拍';
    }
    const accidental: string = event.accidental === 1 ? '♯' : (event.accidental === -1 ? '♭' : '');
    const degree: string = event.scaleDegree === undefined ? '音' : event.scaleDegree.toString();
    const octave: number = event.octaveOffset === undefined ? 0 : event.octaveOffset;
    const octaveText: string = octave === 0 ? '' : (octave > 0 ? '↑' + octave.toString() : '↓' + (-octave).toString());
    const decorations: string = (event.dotted === true ? ' ·附点' : '') +
      (event.tupletGroupId === undefined ? '' : ' ·3') +
      (event.tieFromPrevious === true ? ' ·连' : '') +
      (event.gracePitchSemitone === undefined ? '' : ' ·倚');
    return accidental + degree + octaveText + ' · ' + event.durationBeats.toFixed(2) + '拍' + decorations;
  }

  private prepareEditorForPractice(): void {
    const score: Score = normalizeScoreTimeline(this.editorScore);
    const validation = validateUserScore(score);
    if (!validation.ok) {
      this.editorNotice = this.errorText(validation.error);
      return;
    }
    this.stopEditorPreview();
    this.practiceUserScore = cloneScore(score);
    this.practiceUserScoreTitle = score.title;
    this.practiceBpm = score.bpm;
    this.practiceNotice = '已载入自编曲：' + score.title;
    this.navigateResolved(AppRoute.TRAINING);
  }

  private async startEditorPreview(): Promise<void> {
    if (this.trainingScheduler === undefined || this.editorPreviewActive) {
      return;
    }
    const score: Score = normalizeScoreTimeline(this.editorScore);
    const options: PracticePlanOptions = {
      groupCount: 1,
      direction: PracticeSequenceDirection.NONE,
      bpm: score.bpm,
      baseTransposeSemitones: 0,
      targetOctave: 0
    };
    const planned = buildUserScorePracticePlan(score, options);
    if (!planned.ok || planned.value === undefined) {
      this.editorNotice = this.errorText(planned.error);
      return;
    }
    const listener: TrainingSchedulerListener = new TrainingUiListener(
      (_progress: TrainingProgress): void => {},
      (_sessionId: string): void => {
        this.editorPreviewActive = false;
        this.practiceSessionId = '';
        this.editorNotice = '试听完成';
      },
      (error: AppError): void => {
        this.editorPreviewActive = false;
        this.practiceSessionId = '';
        this.editorNotice = this.errorText(error);
      }
    );
    this.editorNotice = '正在启动试听…';
    const started = await this.trainingScheduler.start(planned.value, listener);
    if (!started.ok || started.value === undefined) {
      this.editorNotice = this.errorText(started.error);
      return;
    }
    this.practiceSessionId = started.value;
    this.editorPreviewActive = true;
    this.editorNotice = '正在试听';
  }

  private async stopEditorPreview(): Promise<void> {
    if (this.trainingScheduler !== undefined && this.editorPreviewActive) {
      await this.trainingScheduler.stop(this.practiceSessionId.length === 0 ? undefined : this.practiceSessionId);
    }
    this.practiceSessionId = '';
    this.editorPreviewActive = false;
  }

  private async initializePiano(): Promise<void> {
    if (this.pianoEngine === undefined || this.pianoLoading || this.pianoReady) {
      return;
    }
    this.pianoLoading = true;
    this.pianoNotice = '正在加载本地音源…';
    const listener: PianoLoadListener = new PianoResourceLoadListener(
      (loadedCount: number, totalCount: number, noteName: string): void => {
        this.pianoLoadedCount = loadedCount;
        this.pianoNotice = '正在加载 ' + noteName + '（' + loadedCount.toString() +
          '/' + totalCount.toString() + '）';
      }
    );
    const result = await this.pianoEngine.initialize(listener);
    this.pianoLoading = false;
    if (!result.ok || result.value !== 88) {
      this.pianoReady = false;
      this.pianoNotice = this.errorText(result.error);
      return;
    }
    this.pianoLoadedCount = result.value;
    this.pianoReady = true;
    this.pianoNotice = '88 键音源已就绪，最多同时播放 10 路';
  }

  private initializePracticeScores(context: common.UIAbilityContext): void {
    const result = loadBuiltInScores(context.resourceManager);
    if (!result.ok || result.value === undefined) {
      this.practiceNotice = this.errorText(result.error);
      return;
    }
    this.practiceScores = result.value;
    if (this.practiceScores.length > 0) {
      this.practiceSelectedIndex = 0;
      this.practiceBpm = this.practiceScores[0].defaultBpm;
      this.practiceNotice = '已加载 ' + this.practiceScores.length.toString() + ' 首内置曲谱';
    }
  }

  private selectPracticeScore(index: number): void {
    if (index < 0 || index >= this.practiceScores.length ||
      (index === this.practiceSelectedIndex && this.practiceUserScore === undefined)) {
      return;
    }
    this.stopTrainingSession(false);
    this.practiceUserScore = undefined;
    this.practiceUserScoreTitle = '';
    this.practiceSelectedIndex = index;
    this.practiceBpm = this.practiceScores[index].defaultBpm;
    this.currentPracticePlan = undefined;
    this.practicePositionMs = 0;
    this.practiceDurationMs = 0;
    this.practiceCurrentGroup = 0;
    this.practiceTargetText = '--';
    this.practiceNotice = '已选择：' + this.practiceScores[index].title;
    this.schedulePracticeDraw();
  }

  private changePracticeGroups(delta: number): void {
    this.practiceGroupCount = Math.max(1, Math.min(20, this.practiceGroupCount + delta));
  }

  private changePracticeBpm(delta: number): void {
    this.practiceBpm = Math.max(30, Math.min(240, this.practiceBpm + delta));
  }

  private changePracticeBaseTranspose(delta: number): void {
    this.practiceBaseTranspose = Math.max(-24, Math.min(24, this.practiceBaseTranspose + delta));
  }

  private changePracticeTargetOctave(delta: number): void {
    this.practiceTargetOctave = Math.max(-2, Math.min(2, this.practiceTargetOctave + delta));
  }

  private async startTrainingSession(): Promise<void> {
    if (this.trainingScheduler === undefined ||
      (this.practiceScores.length === 0 && this.practiceUserScore === undefined) || this.practiceActive) {
      return;
    }
    const options: PracticePlanOptions = {
      groupCount: this.practiceGroupCount,
      direction: this.practiceDirection,
      bpm: this.practiceBpm,
      baseTransposeSemitones: this.practiceBaseTranspose,
      targetOctave: this.practiceTargetOctave
    };
    const planned = this.practiceUserScore === undefined ?
      buildPracticePlan(this.practiceScores[this.practiceSelectedIndex], options) :
      buildUserScorePracticePlan(this.practiceUserScore, options);
    if (!planned.ok || planned.value === undefined) {
      this.practiceNotice = this.errorText(planned.error);
      return;
    }
    this.currentPracticePlan = planned.value;
    this.practicePositionMs = 0;
    this.practiceDurationMs = planned.value.compiled.totalDurationMs;
    this.practiceCurrentGroup = 1;
    this.practiceTargetText = '--';
    const listener: TrainingSchedulerListener = new TrainingUiListener(
      (progress: TrainingProgress): void => {
        this.updateTrainingProgress(progress);
      },
      (sessionId: string): void => {
        if (this.practiceSessionId.length === 0 || this.practiceSessionId === sessionId) {
          this.practiceActive = false;
          this.practiceSessionId = '';
          this.practicePositionMs = this.practiceDurationMs;
          this.practiceTargetText = '--';
          this.pianoActiveStreams = 0;
          this.practiceNotice = '本轮跟练已完成';
          this.schedulePracticeDraw();
        }
      },
      (error: AppError): void => {
        this.practiceActive = false;
        this.practiceSessionId = '';
        this.practiceTargetText = '--';
        this.practiceNotice = this.errorText(error);
        this.schedulePracticeDraw();
      }
    );
    this.practiceNotice = '正在启动跟练…';
    const started = await this.trainingScheduler.start(planned.value, listener);
    if (!started.ok || started.value === undefined) {
      this.currentPracticePlan = undefined;
      this.practiceNotice = this.errorText(started.error);
      return;
    }
    this.practiceSessionId = started.value;
    this.practiceActive = true;
    this.practiceNotice = '跟练进行中';
    this.schedulePracticeDraw();
  }

  private updateTrainingProgress(progress: TrainingProgress): void {
    const plan: PracticePlan | undefined = this.currentPracticePlan;
    if (plan === undefined) {
      return;
    }
    this.practicePositionMs = progress.positionMs;
    this.practiceDurationMs = progress.durationMs;
    this.pianoActiveStreams = this.pianoEngine === undefined ? 0 : this.pianoEngine.activeStreamCount();
    for (let index: number = 0; index < plan.groups.length; index++) {
      if (progress.positionMs >= plan.groups[index].startMs &&
        progress.positionMs < plan.groups[index].endMs) {
        this.practiceCurrentGroup = index + 1;
        break;
      }
    }
    this.practiceTargetText = '--';
    this.schedulePracticeDraw();
    if (!this.practiceShowLabels) {
      return;
    }
    for (let index: number = 0; index < plan.compiled.targetSegments.length; index++) {
      const segment: TargetPitchSegment = plan.compiled.targetSegments[index];
      if (progress.positionMs >= segment.startMs && progress.positionMs < segment.endMs) {
        const noteName: string | undefined = midiToScientificNoteName(segment.pitchSemitone + 21);
        this.practiceTargetText = noteName === undefined ? '--' : noteName;
        return;
      }
      if (segment.startMs > progress.positionMs) {
        return;
      }
    }
  }

  private async stopTrainingSession(showNotice: boolean = true): Promise<void> {
    if (this.trainingScheduler !== undefined) {
      const stopped = await this.trainingScheduler.stop(
        this.practiceSessionId.length === 0 ? undefined : this.practiceSessionId);
      if (!stopped.ok) {
        this.practiceNotice = this.errorText(stopped.error);
      } else if (showNotice && (this.practiceActive || this.practicePositionMs > 0)) {
        this.practiceNotice = '跟练已停止';
      }
    }
    this.practiceActive = false;
    this.practiceSessionId = '';
    this.practiceTargetText = '--';
    this.pianoActiveStreams = 0;
    this.schedulePracticeDraw();
  }

  private schedulePracticeDraw(): void {
    if (this.practiceDrawScheduled) {
      return;
    }
    this.practiceDrawScheduled = true;
    setTimeout((): void => {
      this.practiceDrawScheduled = false;
      this.drawPracticeTimeline();
    }, 48);
  }

  private drawPracticeTimeline(): void {
    const context: CanvasRenderingContext2D = this.practiceContext;
    const width: number = context.width;
    const height: number = context.height;
    if (width <= 0 || height <= 0) {
      return;
    }
    context.clearRect(0, 0, width, height);
    context.fillStyle = '#F7F9FC';
    context.fillRect(0, 0, width, height);
    const plan: PracticePlan | undefined = this.currentPracticePlan;
    if (plan === undefined || plan.compiled.totalDurationMs <= 0) {
      context.fillStyle = '#687386';
      context.font = '13px sans-serif';
      context.fillText('开始跟练后显示目标音线', 12, height / 2);
      return;
    }
    const visibleDurationMs: number = Math.min(10000, Math.max(1000, plan.compiled.totalDurationMs));
    const startMs: number = Math.max(0, Math.min(
      Math.max(0, plan.compiled.totalDurationMs - visibleDurationMs),
      this.practicePositionMs - visibleDurationMs * 0.3));
    const endMs: number = startMs + visibleDurationMs;
    let minimumPitch: number = 88;
    let maximumPitch: number = 1;
    for (let index: number = 0; index < plan.compiled.targetSegments.length; index++) {
      const segment: TargetPitchSegment = plan.compiled.targetSegments[index];
      if (segment.endMs < startMs || segment.startMs > endMs) {
        continue;
      }
      minimumPitch = Math.min(minimumPitch, segment.pitchSemitone + 1);
      maximumPitch = Math.max(maximumPitch, segment.pitchSemitone + 1);
    }
    if (minimumPitch > maximumPitch) {
      minimumPitch = 25;
      maximumPitch = 61;
    }
    const centerPitch: number = (minimumPitch + maximumPitch) / 2;
    const pitchSpan: number = Math.max(24, maximumPitch - minimumPitch + 8);
    minimumPitch = Math.max(1, centerPitch - pitchSpan / 2);
    maximumPitch = Math.min(88, minimumPitch + pitchSpan);
    minimumPitch = Math.max(1, maximumPitch - pitchSpan);
    const top: number = 12;
    const bottom: number = 22;
    const plotHeight: number = Math.max(1, height - top - bottom);
    context.lineWidth = 1;
    context.font = '10px sans-serif';
    for (let pitch: number = 4; pitch <= 88; pitch += 12) {
      if (pitch < minimumPitch || pitch > maximumPitch) {
        continue;
      }
      const y: number = top + (maximumPitch - pitch) * plotHeight / (maximumPitch - minimumPitch);
      context.strokeStyle = '#DFE5EE';
      context.beginPath();
      context.moveTo(0, y);
      context.lineTo(width, y);
      context.stroke();
      context.fillStyle = '#7B879A';
      context.fillText('C' + Math.floor((pitch - 4) / 12 + 1).toString(), 4, y + 2);
    }
    context.lineWidth = 5;
    context.lineCap = 'round';
    for (let index: number = 0; index < plan.compiled.targetSegments.length; index++) {
      const segment: TargetPitchSegment = plan.compiled.targetSegments[index];
      if (segment.endMs < startMs || segment.startMs > endMs) {
        continue;
      }
      const x1: number = (Math.max(startMs, segment.startMs) - startMs) * width / visibleDurationMs;
      const x2: number = (Math.min(endMs, segment.endMs) - startMs) * width / visibleDurationMs;
      const pitch: number = segment.pitchSemitone + 1;
      const y: number = top + (maximumPitch - pitch) * plotHeight / (maximumPitch - minimumPitch);
      context.strokeStyle = '#1D7A46';
      context.beginPath();
      context.moveTo(x1, y);
      context.lineTo(x2, y);
      context.stroke();
      if (this.practiceShowLabels && x2 - x1 > 24) {
        const noteName: string | undefined = midiToScientificNoteName(segment.pitchSemitone + 21);
        if (noteName !== undefined) {
          context.fillStyle = '#1D7A46';
          context.fillText(noteName, x1 + 3, y - 15);
        }
      }
    }
    const cursorX: number = (this.practicePositionMs - startMs) * width / visibleDurationMs;
    context.strokeStyle = '#B42318';
    context.lineWidth = 2;
    context.beginPath();
    context.moveTo(cursorX, top);
    context.lineTo(cursorX, height - bottom);
    context.stroke();
    context.fillStyle = '#687386';
    context.fillText((startMs / 1000).toFixed(1) + 's', 4, height - 16);
    context.fillText((endMs / 1000).toFixed(1) + 's', Math.max(4, width - 42), height - 16);
  }

  private async initializeSettings(): Promise<void> {
    if (this.settingsRepository === undefined || this.settingsLoading) {
      return;
    }
    this.settingsLoading = true;
    const result = await this.settingsRepository.read();
    this.settingsLoading = false;
    if (!result.ok || result.value === undefined) {
      this.settingsNotice = this.errorText(result.error);
      return;
    }
    this.userSettings = cloneUserSettings(result.value);
    if (this.controller !== undefined) {
      this.controller.setReceiveThreshold(this.userSettings.receiveThreshold);
    }
    this.settingsNotice = '设置已从本地载入';
    this.updateTimelineViewportNotice();
    this.scheduleTimelineDraw();
  }

  private applyUserSettings(settings: UserSettings, notice: string): void {
    this.userSettings = cloneUserSettings(settings);
    if (this.controller !== undefined) {
      this.controller.setReceiveThreshold(settings.receiveThreshold);
    }
    this.settingsNotice = notice;
    this.updateTimelineViewportNotice();
    this.scheduleTimelineDraw();
    this.queueSettingsWrite();
  }

  private queueSettingsWrite(): void {
    this.settingsWriteQueued = true;
    if (!this.settingsWritePending) {
      this.flushSettingsWrites();
    }
  }

  private async flushSettingsWrites(): Promise<void> {
    if (this.settingsRepository === undefined || this.settingsWritePending) {
      return;
    }
    this.settingsWritePending = true;
    while (this.settingsWriteQueued) {
      this.settingsWriteQueued = false;
      const snapshot: UserSettings = cloneUserSettings(this.userSettings);
      const result = await this.settingsRepository.write(snapshot);
      if (!result.ok) {
        this.settingsNotice = '当前设置已生效，但写入本地失败：' + this.errorText(result.error);
      } else if (!this.settingsWriteQueued) {
        this.settingsNotice = '设置已保存';
      }
    }
    this.settingsWritePending = false;
  }

  private updateBooleanSetting(field: string, value: boolean): void {
    const settings: UserSettings = cloneUserSettings(this.userSettings);
    if (field === 'showWaveform') {
      settings.showWaveform = value;
    } else if (field === 'showLivePitch') {
      settings.showLivePitch = value;
    } else if (field === 'showScientificNoteName') {
      settings.showScientificNoteName = value;
    } else if (field === 'showJianpu') {
      settings.showJianpu = value;
    } else if (field === 'showPiano') {
      settings.showPiano = value;
    } else if (field === 'verticalLock') {
      settings.verticalLock = value;
    } else if (field === 'pianoOnLeft') {
      settings.pianoOnLeft = value;
    }
    this.applyUserSettings(settings, '设置已更新，正在保存…');
  }

  private updateReceiveThreshold(value: number): void {
    const settings: UserSettings = cloneUserSettings(this.userSettings);
    settings.receiveThreshold = Math.max(0, Math.min(100, Math.round(value)));
    this.applyUserSettings(settings, '收音阈值已生效，正在保存…');
  }

  private updateSelectedKey(value: string): void {
    const settings: UserSettings = cloneUserSettings(this.userSettings);
    settings.selectedKey = value;
    this.applyUserSettings(settings, '选调已更新，正在保存…');
  }

  private async restoreDefaultSettings(): Promise<void> {
    if (this.settingsRepository === undefined) {
      return;
    }
    const result = await this.settingsRepository.restoreDefaults();
    this.restoreSettingsConfirm = false;
    if (!result.ok || result.value === undefined) {
      this.settingsNotice = this.errorText(result.error);
      return;
    }
    this.userSettings = cloneUserSettings(result.value);
    if (this.controller !== undefined) {
      this.controller.setReceiveThreshold(this.userSettings.receiveThreshold);
    }
    this.settingsNotice = '已恢复并保存默认设置';
    this.updateTimelineViewportNotice();
    this.scheduleTimelineDraw();
  }

  private async pressPianoKey(midi: number): Promise<void> {
    if (this.pianoEngine === undefined || !this.pianoReady) {
      return;
    }
    const result = await this.pianoEngine.press(midi, this.pianoTranspose);
    if (!result.ok || result.value === undefined) {
      this.pianoNotice = this.errorText(result.error);
      return;
    }
    const handle: PianoStreamHandle = result.value;
    this.pianoLastNote = handle.noteName;
    this.pianoActiveStreams = this.pianoEngine.activeStreamCount();
    this.pianoNotice = '正在发声：' + handle.noteName;
  }

  private async releasePianoKey(midi: number): Promise<void> {
    if (this.pianoEngine === undefined) {
      return;
    }
    const result = await this.pianoEngine.releaseKey(midi);
    this.pianoActiveStreams = this.pianoEngine.activeStreamCount();
    if (!result.ok) {
      this.pianoNotice = this.errorText(result.error);
    }
  }

  private async stopPianoSounds(): Promise<void> {
    if (this.pianoEngine === undefined) {
      return;
    }
    const result = await this.pianoEngine.stopAll();
    this.pianoActiveStreams = 0;
    if (!result.ok) {
      this.pianoNotice = this.errorText(result.error);
    }
  }

  private changePianoTranspose(delta: number): void {
    const nextValue: number = this.pianoTranspose + delta;
    if (nextValue < -12 || nextValue > 12) {
      this.pianoNotice = '移调范围为 -12 到 +12 半音';
      return;
    }
    this.stopPianoSounds();
    this.pianoTranspose = nextValue;
    this.pianoNotice = nextValue === 0 ? '已恢复原调' :
      '当前移调：' + (nextValue > 0 ? '+' : '') + nextValue.toString() + ' 半音';
  }

  private navigate(route: AppRoute): void {
    if (this.route === AppRoute.EDITOR && route !== AppRoute.EDITOR && this.editorDirty) {
      this.editorPendingAction = 'route';
      this.editorPendingRoute = route;
      this.editorLeaveConfirm = true;
      return;
    }
    this.navigateResolved(route);
  }

  private navigateResolved(route: AppRoute): void {
    if (route !== AppRoute.WORKBENCH) {
      this.stopCapture();
    }
    if (route !== AppRoute.ARCHIVES) {
      this.stopArchivePlayback(false);
    }
    if (route !== AppRoute.TRAINING) {
      this.stopTrainingSession(false);
      this.stopPianoSounds();
    }
    if (route !== AppRoute.EDITOR) {
      this.stopEditorPreview();
    }
    this.route = route;
    if (route === AppRoute.ARCHIVES) {
      this.refreshArchives();
    } else if (route === AppRoute.TRAINING || route === AppRoute.EDITOR) {
      this.initializePiano();
      if (route === AppRoute.EDITOR) {
        this.refreshUserScores();
      }
    }
  }

  @Builder
  private trainingBody() {
    Scroll() {
      Column({ space: 14 }) {
      Row() {
        Column({ space: 3 }) {
          Text('88 键钢琴')
            .fontSize(24)
            .fontWeight(FontWeight.Bold)
          Text('A0–C8 · 原包离线音源 · 本地学习测试')
            .fontSize(12)
            .fontColor('#687386')
        }
        .alignItems(HorizontalAlign.Start)
        Blank()
        Text(this.pianoLoadedCount.toString() + '/88')
          .fontSize(13)
          .fontColor(this.pianoReady ? '#1D7A46' : '#687386')
      }
      .width('100%')

      Column({ space: 8 }) {
        Text('内置曲谱（' + this.practiceScores.length.toString() + ' 首）')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .width('100%')
        Scroll() {
          Row({ space: 6 }) {
            ForEach(this.practiceScores, (score: PracticeScore) => {
              Button(score.sourcePosition.toString() + '. ' + score.title)
                .fontSize(10)
                .enabled(!this.practiceActive)
                .backgroundColor(this.practiceSelectedIndex === score.sourcePosition - 1 ?
                  '#315EFB' : '#EEF1F6')
                .fontColor(this.practiceSelectedIndex === score.sourcePosition - 1 ?
                  Color.White : '#273247')
                .onClick(() => {
                  this.selectPracticeScore(score.sourcePosition - 1);
                })
            }, (score: PracticeScore) => score.id)
          }
        }
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Auto)
        .width('100%')
        if (this.practiceUserScoreTitle.length > 0) {
          Text('当前已从编辑器载入自编曲：' + this.practiceUserScoreTitle + '；点击任一内置曲目可切回。')
            .fontSize(11)
            .fontColor('#1D7A46')
            .width('100%')
        }
      }
      .width('100%')
      .padding(10)
      .backgroundColor('#F2F5F9')
      .borderRadius(12)

      Column({ space: 8 }) {
        Text(this.practiceUserScoreTitle.length > 0 ? '当前：' + this.practiceUserScoreTitle + '（自编曲）' :
          (this.practiceScores.length === 0 ? '曲谱尚未加载' :
            '当前：' + this.practiceScores[this.practiceSelectedIndex].title))
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .width('100%')

        Row({ space: 6 }) {
          Button('组数 −')
            .fontSize(10)
            .enabled(!this.practiceActive && this.practiceGroupCount > 1)
            .backgroundColor('#EEF1F6')
            .fontColor('#273247')
            .onClick(() => {
              this.changePracticeGroups(-1);
            })
          Text(this.practiceGroupCount.toString() + ' 组')
            .fontSize(12)
          Button('组数 +')
            .fontSize(10)
            .enabled(!this.practiceActive && this.practiceGroupCount < 20)
            .backgroundColor('#EEF1F6')
            .fontColor('#273247')
            .onClick(() => {
              this.changePracticeGroups(1);
            })
          Blank()
          Button('速度 −')
            .fontSize(10)
            .enabled(!this.practiceActive && this.practiceBpm > 30)
            .backgroundColor('#EEF1F6')
            .fontColor('#273247')
            .onClick(() => {
              this.changePracticeBpm(-5);
            })
          Text(this.practiceBpm.toString() + ' BPM')
            .fontSize(12)
          Button('速度 +')
            .fontSize(10)
            .enabled(!this.practiceActive && this.practiceBpm < 240)
            .backgroundColor('#EEF1F6')
            .fontColor('#273247')
            .onClick(() => {
              this.changePracticeBpm(5);
            })
        }
        .width('100%')

        Row({ space: 6 }) {
          Button('不模进')
            .fontSize(10)
            .enabled(!this.practiceActive)
            .backgroundColor(this.practiceDirection === PracticeSequenceDirection.NONE ? '#315EFB' : '#EEF1F6')
            .fontColor(this.practiceDirection === PracticeSequenceDirection.NONE ? Color.White : '#273247')
            .onClick(() => {
              this.practiceDirection = PracticeSequenceDirection.NONE;
            })
          Button('上行')
            .fontSize(10)
            .enabled(!this.practiceActive)
            .backgroundColor(this.practiceDirection === PracticeSequenceDirection.ASCENDING ? '#315EFB' : '#EEF1F6')
            .fontColor(this.practiceDirection === PracticeSequenceDirection.ASCENDING ? Color.White : '#273247')
            .onClick(() => {
              this.practiceDirection = PracticeSequenceDirection.ASCENDING;
            })
          Button('下行')
            .fontSize(10)
            .enabled(!this.practiceActive)
            .backgroundColor(this.practiceDirection === PracticeSequenceDirection.DESCENDING ? '#315EFB' : '#EEF1F6')
            .fontColor(this.practiceDirection === PracticeSequenceDirection.DESCENDING ? Color.White : '#273247')
            .onClick(() => {
              this.practiceDirection = PracticeSequenceDirection.DESCENDING;
            })
          Blank()
          Text('每组移动 1 半音')
            .fontSize(10)
            .fontColor('#687386')
        }
        .width('100%')

        Row({ space: 6 }) {
          Button('基调 −')
            .fontSize(10)
            .enabled(!this.practiceActive && this.practiceBaseTranspose > -24)
            .backgroundColor('#EEF1F6')
            .fontColor('#273247')
            .onClick(() => {
              this.changePracticeBaseTranspose(-1);
            })
          Text((this.practiceBaseTranspose > 0 ? '+' : '') +
            this.practiceBaseTranspose.toString() + ' 半音')
            .fontSize(12)
          Button('基调 +')
            .fontSize(10)
            .enabled(!this.practiceActive && this.practiceBaseTranspose < 24)
            .backgroundColor('#EEF1F6')
            .fontColor('#273247')
            .onClick(() => {
              this.changePracticeBaseTranspose(1);
            })
          Blank()
          Button('目标八度 −')
            .fontSize(10)
            .enabled(!this.practiceActive && this.practiceTargetOctave > -2)
            .backgroundColor('#EEF1F6')
            .fontColor('#273247')
            .onClick(() => {
              this.changePracticeTargetOctave(-1);
            })
          Text((this.practiceTargetOctave > 0 ? '+' : '') +
            this.practiceTargetOctave.toString())
            .fontSize(12)
          Button('目标八度 +')
            .fontSize(10)
            .enabled(!this.practiceActive && this.practiceTargetOctave < 2)
            .backgroundColor('#EEF1F6')
            .fontColor('#273247')
            .onClick(() => {
              this.changePracticeTargetOctave(1);
            })
        }
        .width('100%')

        Row({ space: 8 }) {
          Text('显示目标音标注')
            .fontSize(12)
          Toggle({ type: ToggleType.Switch, isOn: this.practiceShowLabels })
            .onChange((value: boolean): void => {
              this.practiceShowLabels = value;
              if (!value) {
                this.practiceTargetText = '--';
              }
              this.schedulePracticeDraw();
            })
          Blank()
          Button(this.practiceActive ? '停止跟练' : '开始跟练')
            .fontSize(12)
            .enabled((this.practiceScores.length > 0 || this.practiceUserScoreTitle.length > 0) && this.pianoReady)
            .backgroundColor(this.practiceActive ? '#B42318' : '#1D7A46')
            .onClick(() => {
              if (this.practiceActive) {
                this.stopTrainingSession();
              } else {
                this.startTrainingSession();
              }
            })
        }
        .width('100%')
      }
      .width('100%')
      .padding(10)
      .backgroundColor('#F7F9FC')
      .borderRadius(12)

      Column({ space: 4 }) {
        Text('目标音 ' + this.practiceTargetText)
          .fontSize(26)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.practiceActive ? '#315EFB' : '#687386')
        Text('第 ' + this.practiceCurrentGroup.toString() + '/' +
          this.practiceGroupCount.toString() + ' 组 · ' +
          (this.practicePositionMs / 1000).toFixed(1) + ' / ' +
          (this.practiceDurationMs / 1000).toFixed(1) + ' 秒')
          .fontSize(12)
          .fontColor('#687386')
        Text(this.practiceNotice)
          .fontSize(12)
          .fontColor(this.practiceActive ? '#1D7A46' : '#687386')
      }
      .width('100%')
      .padding(10)
      .backgroundColor('#F2F5F9')
      .borderRadius(12)

      Canvas(this.practiceContext)
        .width('100%')
        .height(180)
        .backgroundColor('#F7F9FC')
        .borderRadius(12)
        .onReady((): void => {
          this.drawPracticeTimeline();
        })
        .onAreaChange((): void => {
          this.schedulePracticeDraw();
        })

      Row({ space: 8 }) {
        Button(this.captureTransitioning ? '录音处理中…' :
          (this.capturing ? '停止同步录音' : '跟练时同时录音'))
          .layoutWeight(1)
          .enabled(!this.captureTransitioning &&
            (this.capturing || (this.practiceActive && !this.hasUnsavedRecording)))
          .backgroundColor(this.capturing ? '#B42318' : '#315EFB')
          .onClick(() => {
            if (this.capturing) {
              this.stopCapture();
            } else {
              this.startCapture();
            }
          })
        if (this.hasUnsavedRecording) {
          Text('录音待保存，请到工作台处理')
            .fontSize(11)
            .fontColor('#B42318')
        }
      }
      .width('100%')

      Row({ space: 8 }) {
        Button('−')
          .width(44)
          .enabled(this.pianoReady && !this.practiceActive)
          .backgroundColor('#EEF1F6')
          .fontColor('#273247')
          .onClick(() => {
            this.changePianoTranspose(-1);
          })
        Column({ space: 2 }) {
          Text('移调 ' + (this.pianoTranspose > 0 ? '+' : '') + this.pianoTranspose.toString())
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
          Text('当前音 ' + this.pianoLastNote + ' · 活动流 ' + this.pianoActiveStreams.toString() + '/10')
            .fontSize(11)
            .fontColor('#687386')
        }
        .layoutWeight(1)
        Button('+')
          .width(44)
          .enabled(this.pianoReady && !this.practiceActive)
          .backgroundColor('#EEF1F6')
          .fontColor('#273247')
          .onClick(() => {
            this.changePianoTranspose(1);
          })
        Button('停止')
          .fontSize(12)
          .enabled(this.pianoReady)
          .backgroundColor('#B42318')
          .onClick(() => {
            this.stopTrainingSession();
            this.stopPianoSounds();
          })
      }
      .width('100%')

      Text(this.pianoNotice)
        .fontSize(13)
        .fontColor(this.pianoReady ? '#1D7A46' : '#687386')
        .width('100%')

      Scroll() {
        Row({ space: 2 }) {
          ForEach(this.pianoKeys, (key: PianoKey) => {
            Button(key.noteName)
              .width(48)
              .height(key.black ? 116 : 164)
              .fontSize(10)
              .fontColor(key.black ? Color.White : '#273247')
              .backgroundColor(key.black ? '#1B1F27' : '#FFFFFF')
              .border({ width: 1, color: key.black ? '#1B1F27' : '#B8C0CE' })
              .borderRadius({ topLeft: 4, topRight: 4, bottomLeft: 8, bottomRight: 8 })
              .enabled(this.pianoReady && !this.practiceActive)
              .onTouch((event: TouchEvent): void => {
                if (event.type === TouchType.Down) {
                  this.pressPianoKey(key.midi);
                } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
                  this.releasePianoKey(key.midi);
                }
              })
          }, (key: PianoKey) => key.midi.toString())
        }
        .height(170)
        .alignItems(VerticalAlign.Top)
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.On)
      .edgeEffect(EdgeEffect.Spring)
      .width('100%')
      .height(190)

      if (!this.pianoReady && !this.pianoLoading) {
        Button('重新加载钢琴音源')
          .width('100%')
          .backgroundColor('#315EFB')
          .onClick(() => {
            this.initializePiano();
          })
      }

      Text('伴奏与目标音来自同一编译结果；启动前会校验全部组均位于 A0–C8。')
        .fontSize(13)
        .fontColor('#687386')
        .width('100%')
      }
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .scrollable(ScrollDirection.Vertical)
    .scrollBar(BarState.Auto)
  }

  @Builder
  private archivesBody() {
    Column({ space: 12 }) {
      Row() {
        Text('本地存档')
          .fontSize(24)
          .fontWeight(FontWeight.Bold)
        Blank()
        Button('刷新')
          .fontSize(12)
          .backgroundColor('#EEF1F6')
          .fontColor('#273247')
          .onClick(() => {
            this.refreshArchives();
          })
      }
      .width('100%')

      Column({ space: 8 }) {
        Row({ space: 8 }) {
          Button(this.backupBusy ? '处理中…' : '导出完整备份')
            .layoutWeight(1)
            .fontSize(12)
            .enabled(!this.backupBusy)
            .backgroundColor('#315EFB')
            .onClick(() => {
              this.exportFullBackup();
            })
          Button(this.backupBusy ? '处理中…' : '导入完整备份')
            .layoutWeight(1)
            .fontSize(12)
            .enabled(!this.backupBusy)
            .backgroundColor('#1D7A46')
            .onClick(() => {
              this.importFullBackup();
            })
        }
        .width('100%')

        Row({ space: 10 }) {
          Column({ space: 2 }) {
            Text('导入时同时恢复备份设置')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .width('100%')
            Text('默认关闭；关闭时只导入存档和自编曲')
              .fontSize(11)
              .fontColor('#687386')
              .width('100%')
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          Toggle({ type: ToggleType.Switch, isOn: this.restoreBackupSettings })
            .enabled(!this.backupBusy)
            .onChange((value: boolean): void => {
              this.restoreBackupSettings = value;
            })
        }
        .width('100%')

        if (this.backupProgress.length > 0) {
          Text(this.backupProgress)
            .fontSize(12)
            .fontColor('#315EFB')
            .width('100%')
        }
      }
      .width('100%')
      .padding(12)
      .backgroundColor('#F2F5F9')
      .borderRadius(12)

      Row({ space: 8 }) {
        TextInput({ placeholder: '按标题或 ID 搜索', text: this.archiveSearchText })
          .layoutWeight(1)
          .height(40)
          .onChange((value: string) => {
            this.archiveSearchText = value;
          })
          .onSubmit(() => {
            this.refreshArchives();
          })
        Button('搜索')
          .height(40)
          .backgroundColor('#315EFB')
          .onClick(() => {
            this.refreshArchives();
          })
      }
      .width('100%')

      Row({ space: 6 }) {
        Button('创建时间')
          .fontSize(11)
          .backgroundColor(this.archiveSortField === ArchiveSortField.CREATED_AT ? '#315EFB' : '#EEF1F6')
          .fontColor(this.archiveSortField === ArchiveSortField.CREATED_AT ? Color.White : '#273247')
          .onClick(() => {
            this.archiveSortField = ArchiveSortField.CREATED_AT;
            this.refreshArchives();
          })
        Button('标题')
          .fontSize(11)
          .backgroundColor(this.archiveSortField === ArchiveSortField.TITLE ? '#315EFB' : '#EEF1F6')
          .fontColor(this.archiveSortField === ArchiveSortField.TITLE ? Color.White : '#273247')
          .onClick(() => {
            this.archiveSortField = ArchiveSortField.TITLE;
            this.refreshArchives();
          })
        Button('时长')
          .fontSize(11)
          .backgroundColor(this.archiveSortField === ArchiveSortField.DURATION ? '#315EFB' : '#EEF1F6')
          .fontColor(this.archiveSortField === ArchiveSortField.DURATION ? Color.White : '#273247')
          .onClick(() => {
            this.archiveSortField = ArchiveSortField.DURATION;
            this.refreshArchives();
          })
        Blank()
        Button(this.archiveDescending ? '降序' : '升序')
          .fontSize(11)
          .backgroundColor('#EEF1F6')
          .fontColor('#273247')
          .onClick(() => {
            this.archiveDescending = !this.archiveDescending;
            this.refreshArchives();
          })
      }
      .width('100%')

      if (this.errorMessage.length > 0) {
        Text(this.errorMessage)
          .fontSize(13)
          .fontColor('#B42318')
          .width('100%')
      }

      if (this.archiveTimelineLoading || this.timelineArchiveId.length > 0) {
        Column({ space: 8 }) {
          Row({ space: 8 }) {
            Text(this.archiveTimelineLoading ? '正在加载回放时间轴' :
              '回放时间轴 · ' + this.timelineArchiveTitle)
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .layoutWeight(1)
            if (this.timelineArchiveId.length > 0) {
              Button('返回列表')
                .fontSize(11)
                .enabled(!this.archiveTimelineLoading)
                .backgroundColor('#EEF1F6')
                .fontColor('#273247')
                .onClick(() => {
                  this.stopArchivePlayback(true);
                })
            }
          }
          .width('100%')
          if (this.archiveTimelineNotice.length > 0) {
            Text(this.archiveTimelineNotice)
              .fontSize(11)
              .fontColor('#687386')
              .width('100%')
          }
          if (this.timelineArchiveId.length > 0) {
            this.timelineControls()
            this.timelineCanvas(190)
          }
        }
        .width('100%')
        .padding(12)
        .backgroundColor('#F2F5F9')
        .borderRadius(12)
      }

      if (this.archiveLoading) {
        Text('正在读取本地存档…')
          .fontSize(14)
          .fontColor('#687386')
          .width('100%')
      } else if (this.archiveItems.length === 0) {
        Column({ space: 8 }) {
          Text('暂无存档')
            .fontSize(20)
            .fontWeight(FontWeight.Medium)
          Text('完成一次录音后，声音、音高轨迹和波形会保存在应用数据目录。')
            .fontSize(14)
            .fontColor('#687386')
            .textAlign(TextAlign.Center)
        }
        .layoutWeight(1)
        .width('100%')
        .justifyContent(FlexAlign.Center)
      } else {
        if (this.archiveNotice.length > 0) {
          Text(this.archiveNotice)
            .fontSize(13)
            .fontColor('#1D7A46')
            .width('100%')
        }
        List({ space: 8 }) {
          ForEach(this.archiveItems, (item: ArchiveIndexRecord) => {
            ListItem() {
              Column({ space: 6 }) {
                if (this.renamingArchiveId === item.id) {
                  TextInput({ text: this.renameDraft, placeholder: '请输入存档标题' })
                    .width('100%')
                    .onChange((value: string) => {
                      this.renameDraft = value;
                    })
                  Row({ space: 8 }) {
                    Button(this.archiveOperationId === item.id ? '正在保存…' : '保存标题')
                      .fontSize(12)
                      .enabled(this.archiveOperationId.length === 0)
                      .backgroundColor('#1D7A46')
                      .onClick(() => {
                        this.saveRename(item);
                      })
                    Button('取消')
                      .fontSize(12)
                      .enabled(this.archiveOperationId.length === 0)
                      .backgroundColor('#EEF1F6')
                      .fontColor('#273247')
                      .onClick(() => {
                        this.cancelRename();
                      })
                  }
                  .width('100%')
                } else {
                  Text(item.title)
                    .fontSize(17)
                    .fontWeight(FontWeight.Medium)
                    .width('100%')
                }
                Text((item.durationMs / 1000).toFixed(1) + ' s  ·  ' +
                  new Date(item.createdAtEpochMs).toLocaleString())
                  .fontSize(12)
                  .fontColor('#687386')
                  .width('100%')

                if (this.playbackArchiveId === item.id) {
                  Text('回放 ' + (this.playbackPositionMs / 1000).toFixed(1) + ' / ' +
                    ((this.playbackDurationMs > 0 ? this.playbackDurationMs : item.durationMs) / 1000).toFixed(1) + ' s')
                    .fontSize(12)
                    .fontColor('#315EFB')
                    .width('100%')
                }

                Row({ space: 6 }) {
                  Button(this.playbackActive && this.playbackArchiveId === item.id ?
                    (this.playbackPaused ? '继续' : '暂停') :
                    (this.playbackArchiveId === item.id && this.playbackSampleIndex >= item.sampleCount ?
                      '重新播放' :
                      (this.playbackArchiveId === item.id && this.playbackSampleIndex > 0 ? '继续播放' : '播放')))
                    .fontSize(11)
                    .enabled(this.archiveOperationId.length === 0 && !this.archiveTimelineLoading)
                    .backgroundColor('#315EFB')
                    .onClick(() => {
                      this.toggleArchivePlayback(item);
                    })
                  if (this.playbackArchiveId === item.id && this.playbackSampleIndex > 0) {
                    Button('停止')
                      .fontSize(11)
                      .backgroundColor('#EEF1F6')
                      .fontColor('#273247')
                      .onClick(() => {
                        this.stopArchivePlayback(false);
                      })
                  }
                  Button(this.exportingArchiveId === item.id ? '正在导出…' : '导出')
                    .fontSize(11)
                    .enabled(this.exportingArchiveId.length === 0 && this.archiveOperationId.length === 0)
                    .backgroundColor('#315EFB')
                    .onClick(() => {
                      this.exportArchive(item);
                    })
                  Button('重命名')
                    .fontSize(11)
                    .enabled(this.archiveOperationId.length === 0)
                    .backgroundColor('#EEF1F6')
                    .fontColor('#273247')
                    .onClick(() => {
                      this.beginRename(item);
                    })
                }
                .width('100%')

                if (this.deleteConfirmArchiveId === item.id) {
                  Column({ space: 6 }) {
                    Text('确认删除？完整存档会移入应用内回收目录，不会立即永久清除。')
                      .fontSize(12)
                      .fontColor('#B42318')
                      .width('100%')
                    Row({ space: 8 }) {
                      Button(this.archiveOperationId === item.id ? '正在移动…' : '确认移入回收目录')
                        .fontSize(11)
                        .enabled(this.archiveOperationId.length === 0)
                        .backgroundColor('#B42318')
                        .onClick(() => {
                          this.confirmDelete(item);
                        })
                      Button('取消')
                        .fontSize(11)
                        .enabled(this.archiveOperationId.length === 0)
                        .backgroundColor('#EEF1F6')
                        .fontColor('#273247')
                        .onClick(() => {
                          this.deleteConfirmArchiveId = '';
                        })
                    }
                    .width('100%')
                  }
                  .width('100%')
                } else {
                  Button('删除')
                    .fontSize(11)
                    .enabled(this.archiveOperationId.length === 0)
                    .backgroundColor('#FFF0EE')
                    .fontColor('#B42318')
                    .onClick(() => {
                      this.requestDelete(item);
                    })
                }
              }
              .padding(14)
              .width('100%')
              .backgroundColor('#F2F5F9')
              .borderRadius(12)
            }
          }, (item: ArchiveIndexRecord) => item.id + ':' + item.updatedAtEpochMs.toString())
        }
        .layoutWeight(1)
        .width('100%')
      }
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  private timelineControls() {
    Column({ space: 6 }) {
      Row({ space: 6 }) {
        Button(this.timelineFollowCursor ? '暂停跟随' : '恢复跟随')
          .fontSize(10)
          .backgroundColor(this.timelineFollowCursor ? '#315EFB' : '#EEF1F6')
          .fontColor(this.timelineFollowCursor ? Color.White : '#273247')
          .onClick(() => {
            this.toggleTimelineFollow();
          })
        Button('放大')
          .fontSize(10)
          .backgroundColor('#EEF1F6')
          .fontColor('#273247')
          .onClick(() => {
            this.zoomTimeline(0.5);
          })
        Button('缩小')
          .fontSize(10)
          .backgroundColor('#EEF1F6')
          .fontColor('#273247')
          .onClick(() => {
            this.zoomTimeline(2);
          })
        Button('纵向自动')
          .fontSize(10)
          .enabled(!this.userSettings.verticalLock)
          .backgroundColor('#EEF1F6')
          .fontColor('#273247')
          .onClick(() => {
            this.enableTimelineAutoPitch();
          })
        Blank()
        Button('重置')
          .fontSize(10)
          .backgroundColor('#EEF1F6')
          .fontColor('#273247')
          .onClick(() => {
            this.resetTimelineViewport();
          })
      }
      .width('100%')
      Text(this.timelineViewportNotice + ' · 单指拖动浏览 · 双指缩放')
        .fontSize(11)
        .fontColor('#687386')
        .width('100%')
    }
    .width('100%')
  }

  @Builder
  private timelineCanvas(canvasHeight: number) {
    Canvas(this.timelineContext)
      .width('100%')
      .height(canvasHeight)
      .backgroundColor('#F7F9FC')
      .borderRadius(12)
      .gesture(
        GestureGroup(GestureMode.Parallel,
          PanGesture({ fingers: 1, direction: PanDirection.All, distance: 2 })
            .onActionStart((): void => {
              this.beginTimelinePan();
            })
            .onActionUpdate((event: GestureEvent): void => {
              this.updateTimelinePan(event);
            }),
          PinchGesture({ fingers: 2, distance: 3 })
            .onActionStart((event: GestureEvent): void => {
              this.beginTimelinePinch(event);
            })
            .onActionUpdate((event: GestureEvent): void => {
              this.updateTimelinePinch(event);
            })
        )
      )
      .onReady((): void => {
        this.drawTimeline();
      })
      .onAreaChange((): void => {
        this.scheduleTimelineDraw();
      })
  }

  @Builder
  private workbenchBody() {
    Scroll() {
      Column({ space: 14 }) {
      Row() {
        Column({ space: 4 }) {
          Text('本地实时测音')
            .fontSize(24)
            .fontWeight(FontWeight.Bold)
          Text(this.captureStatus)
            .fontSize(13)
            .fontColor(this.capturing ? '#1D7A46' : '#687386')
        }
        .alignItems(HorizontalAlign.Start)
        Blank()
        Text((this.elapsedMs / 1000).toFixed(1) + ' s')
          .fontSize(14)
          .fontColor('#687386')
      }
      .width('100%')

      this.timelineControls()

      this.timelineCanvas(240)

      Column({ space: 8 }) {
        Text(this.userSettings.showLivePitch ?
          (this.userSettings.showScientificNoteName ? this.noteName : (this.pitchHz > 0 ? '已检测' : '--')) : '已隐藏')
          .fontSize(64)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.userSettings.showLivePitch && this.pitchHz > 0 ? '#315EFB' : '#9AA4B5')
        Text(!this.userSettings.showLivePitch ? '实时音高显示已在设置中关闭' :
          (this.pitchHz > 0 ? this.pitchHz.toFixed(2) + ' Hz' : '等待有效音高'))
          .fontSize(18)
          .fontColor('#273247')
        Text('置信度 ' + Math.round(this.confidence * 100).toString() + '%  ·  已处理 ' +
          this.frameCount.toString() + ' 帧')
          .fontSize(13)
          .fontColor('#687386')
      }
      .width('100%')
      .height(146)
      .justifyContent(FlexAlign.Center)
      .backgroundColor('#F2F5F9')
      .borderRadius(18)

      if (this.errorMessage.length > 0) {
        Text(this.errorMessage)
          .fontSize(13)
          .fontColor('#B42318')
          .width('100%')
      }

      Button(this.captureTransitioning ? '处理中…' : (this.capturing ? '停止测音' : '开始测音'))
        .width('100%')
        .height(48)
        .enabled(!this.captureTransitioning)
        .backgroundColor(this.capturing ? '#B42318' : '#315EFB')
        .onClick(() => {
          if (this.capturing) {
            this.stopCapture();
          } else {
            this.startCapture();
          }
        })

      if (this.hasUnsavedRecording) {
        Row({ space: 8 }) {
          Button(this.savingArchive ? '正在保存…' : '保存到存档')
            .layoutWeight(1)
            .enabled(!this.savingArchive)
            .backgroundColor('#1D7A46')
            .onClick(() => {
              this.saveCurrentCapture();
            })
          Button('放弃')
            .layoutWeight(1)
            .enabled(!this.savingArchive)
            .backgroundColor('#EEF1F6')
            .fontColor('#B42318')
            .onClick(() => {
              this.discardCurrentCapture();
            })
        }
        .width('100%')
      }
      }
      .width('100%')
      .padding({ bottom: 12 })
    }
    .width('100%')
    .height('100%')
    .scrollable(ScrollDirection.Vertical)
    .scrollBar(BarState.Auto)
  }

  @Builder
  private settingsSwitchRow(label: string, description: string, field: string, value: boolean) {
    Row({ space: 12 }) {
      Column({ space: 3 }) {
        Text(label)
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .width('100%')
        Text(description)
          .fontSize(12)
          .fontColor('#687386')
          .width('100%')
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      Toggle({ type: ToggleType.Switch, isOn: value })
        .onChange((isOn: boolean): void => {
          this.updateBooleanSetting(field, isOn);
        })
    }
    .width('100%')
    .padding({ top: 10, bottom: 10 })
  }

  @Builder
  private editorBody() {
    Scroll() {
      Column({ space: 12 }) {
        Row() {
          Column({ space: 2 }) {
            Text('简谱编辑器')
              .fontSize(24)
              .fontWeight(FontWeight.Bold)
            Text('本地 JSON · 稳定事件 ID · 可直接试听与跟练')
              .fontSize(11)
              .fontColor('#687386')
          }
          .alignItems(HorizontalAlign.Start)
          Blank()
          Text(this.editorDirty ? '未保存' : '已保存')
            .fontSize(12)
            .fontColor(this.editorDirty ? '#B42318' : '#1D7A46')
        }
        .width('100%')

        Row({ space: 6 }) {
          Button('新建')
            .fontSize(11)
            .backgroundColor('#EEF1F6')
            .fontColor('#273247')
            .onClick(() => this.requestNewEditorScore())
          Button('保存')
            .fontSize(11)
            .backgroundColor('#315EFB')
            .onClick(() => this.saveEditorScore())
          Button('另存副本')
            .fontSize(11)
            .backgroundColor('#EEF1F6')
            .fontColor('#273247')
            .onClick(() => this.saveEditorCopy())
          Button(this.editorPreviewActive ? '停止试听' : '试听')
            .fontSize(11)
            .enabled(this.pianoReady && this.editorScore.events.length > 0)
            .backgroundColor(this.editorPreviewActive ? '#B42318' : '#1D7A46')
            .onClick(() => {
              if (this.editorPreviewActive) {
                this.stopEditorPreview();
              } else {
                this.startEditorPreview();
              }
            })
          Button('进入跟练')
            .fontSize(11)
            .enabled(this.editorScore.events.length > 0)
            .backgroundColor('#1D7A46')
            .onClick(() => this.prepareEditorForPractice())
        }
        .width('100%')

        TextInput({ text: this.editorScore.title, placeholder: '曲谱标题' })
          .width('100%')
          .onChange((value: string): void => this.updateEditorTitle(value))

        if (this.editorScores.length > 0) {
          Column({ space: 6 }) {
            Text('已保存自编曲（' + this.editorScores.length.toString() + '）')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .width('100%')
            List({ space: 6 }) {
              ForEach(this.editorScores, (score: Score) => {
                ListItem() {
                  Button(score.title)
                    .fontSize(10)
                    .backgroundColor(score.id === this.editorScore.id ? '#315EFB' : '#EEF1F6')
                    .fontColor(score.id === this.editorScore.id ? Color.White : '#273247')
                    .onClick(() => this.requestOpenEditorScore(score.id))
                }
              }, (score: Score) => score.id)
            }
            .listDirection(Axis.Horizontal)
            .scrollBar(BarState.Auto)
            .width('100%')
            .height(44)
          }
          .width('100%')
          .padding(10)
          .backgroundColor('#F7F9FC')
          .borderRadius(10)
        }

        Row({ space: 6 }) {
          Text('速度 ' + this.editorScore.bpm.toString() + ' BPM')
            .fontSize(12)
          Button('−5')
            .fontSize(10)
            .backgroundColor('#EEF1F6')
            .fontColor('#273247')
            .onClick(() => this.updateEditorTempo(-5))
          Button('+5')
            .fontSize(10)
            .backgroundColor('#EEF1F6')
            .fontColor('#273247')
            .onClick(() => this.updateEditorTempo(5))
          Blank()
          Text('拍号 ' + this.editorScore.beatsPerBar.toString() + '/' + this.editorScore.beatUnit.toString())
            .fontSize(12)
          Button('拍数−')
            .fontSize(10)
            .backgroundColor('#EEF1F6')
            .fontColor('#273247')
            .onClick(() => this.updateEditorTimeSignature(-1))
          Button('拍数+')
            .fontSize(10)
            .backgroundColor('#EEF1F6')
            .fontColor('#273247')
            .onClick(() => this.updateEditorTimeSignature(1))
        }
        .width('100%')

        Scroll() {
          Row({ space: 6 }) {
            Text('拍值')
              .fontSize(11)
            ForEach(this.editorBeatUnits, (unit: number) => {
              Button(unit.toString())
                .fontSize(10)
                .backgroundColor(this.editorScore.beatUnit === unit ? '#315EFB' : '#EEF1F6')
                .fontColor(this.editorScore.beatUnit === unit ? Color.White : '#273247')
                .onClick(() => this.updateEditorTimeSignature(0, unit))
            }, (unit: number) => unit.toString())
            Text('调号')
              .fontSize(11)
              .margin({ left: 8 })
            ForEach(this.editorKeys, (key: string) => {
              Button('1=' + key)
                .fontSize(10)
                .backgroundColor((this.editorScore.keySignature === undefined ? 'C' :
                  this.editorScore.keySignature) === key ? '#315EFB' : '#EEF1F6')
                .fontColor((this.editorScore.keySignature === undefined ? 'C' :
                  this.editorScore.keySignature) === key ? Color.White : '#273247')
                .onClick(() => this.updateEditorKey(key))
            }, (key: string) => key)
          }
        }
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Auto)
        .width('100%')

        Column({ space: 6 }) {
          Row() {
            Text('曲谱事件（' + this.editorScore.events.length.toString() + '）')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
            Blank()
            Text(this.editorSelectionStart < 0 ? '未选择' :
              '选区 ' + (Math.min(this.editorSelectionStart, this.editorSelectionEnd) + 1).toString() +
                '–' + (Math.max(this.editorSelectionStart, this.editorSelectionEnd) + 1).toString())
              .fontSize(11)
              .fontColor('#687386')
          }
          .width('100%')
          if (this.editorScore.events.length === 0) {
            Text('使用下方 0–7 键插入休止符或音符。')
              .fontSize(12)
              .fontColor('#687386')
              .width('100%')
              .padding(14)
          } else {
            Scroll() {
              Row({ space: 6 }) {
                ForEach(this.editorScore.events, (event: ScoreEvent, index: number) => {
                  Button((index + 1).toString() + '. ' + this.editorEventLabel(event))
                    .fontSize(10)
                    .backgroundColor(index >= Math.min(this.editorSelectionStart, this.editorSelectionEnd) &&
                      index <= Math.max(this.editorSelectionStart, this.editorSelectionEnd) ? '#315EFB' : '#EEF1F6')
                    .fontColor(index >= Math.min(this.editorSelectionStart, this.editorSelectionEnd) &&
                      index <= Math.max(this.editorSelectionStart, this.editorSelectionEnd) ? Color.White : '#273247')
                    .onClick(() => this.selectEditorEvent(index))
                }, (event: ScoreEvent) => event.id)
              }
            }
            .scrollable(ScrollDirection.Horizontal)
            .scrollBar(BarState.On)
            .width('100%')
          }
        }
        .width('100%')
        .padding(10)
        .backgroundColor('#F7F9FC')
        .borderRadius(10)

        Row({ space: 6 }) {
          ForEach([0, 1, 2, 3, 4, 5, 6, 7], (degree: number) => {
            Button(degree.toString())
              .layoutWeight(1)
              .fontSize(15)
              .backgroundColor(degree === 0 ? '#687386' : '#315EFB')
              .onClick(() => this.insertEditorDegree(degree))
          }, (degree: number) => degree.toString())
        }
        .width('100%')

        Scroll() {
          Row({ space: 6 }) {
            Text('时值')
              .fontSize(11)
            ForEach(this.editorDurations, (duration: number) => {
              Button(duration.toString() + '拍')
                .fontSize(10)
                .backgroundColor(this.editorDurationBeats === duration ? '#315EFB' : '#EEF1F6')
                .fontColor(this.editorDurationBeats === duration ? Color.White : '#273247')
                .onClick(() => this.setEditorSelectionDuration(duration))
            }, (duration: number) => duration.toString())
          }
        }
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .width('100%')

        Row({ space: 6 }) {
          Button('选区←')
            .fontSize(10)
            .backgroundColor('#EEF1F6')
            .fontColor('#273247')
            .onClick(() => this.extendEditorSelection(-1))
          Button('选区→')
            .fontSize(10)
            .backgroundColor('#EEF1F6')
            .fontColor('#273247')
            .onClick(() => this.extendEditorSelection(1))
          Button('复制')
            .fontSize(10)
            .backgroundColor('#EEF1F6')
            .fontColor('#273247')
            .onClick(() => this.copyEditorSelection())
          Button('粘贴')
            .fontSize(10)
            .backgroundColor('#EEF1F6')
            .fontColor('#273247')
            .onClick(() => this.pasteEditorClipboard())
          Button('退格')
            .fontSize(10)
            .backgroundColor('#B42318')
            .onClick(() => this.deleteEditorSelection())
          Button('撤销')
            .fontSize(10)
            .backgroundColor('#EEF1F6')
            .fontColor('#273247')
            .onClick(() => this.undoEditor())
        }
        .width('100%')

        Scroll() {
          Row({ space: 6 }) {
            Button('低八度')
              .fontSize(10)
              .backgroundColor('#EEF1F6')
              .fontColor('#273247')
              .onClick(() => this.updateEditorSelectionPitch(-1))
            Button('高八度')
              .fontSize(10)
              .backgroundColor('#EEF1F6')
              .fontColor('#273247')
              .onClick(() => this.updateEditorSelectionPitch(1))
            Button('♭')
              .fontSize(10)
              .backgroundColor('#EEF1F6')
              .fontColor('#273247')
              .onClick(() => this.updateEditorSelectionPitch(0, -1))
            Button('还原')
              .fontSize(10)
              .backgroundColor('#EEF1F6')
              .fontColor('#273247')
              .onClick(() => this.updateEditorSelectionPitch(0, 0))
            Button('♯')
              .fontSize(10)
              .backgroundColor('#EEF1F6')
              .fontColor('#273247')
              .onClick(() => this.updateEditorSelectionPitch(0, 1))
            Button('附点')
              .fontSize(10)
              .backgroundColor('#EEF1F6')
              .fontColor('#273247')
              .onClick(() => this.toggleEditorDotted())
            Button('三连音')
              .fontSize(10)
              .backgroundColor('#EEF1F6')
              .fontColor('#273247')
              .onClick(() => this.applyEditorTriplet())
            Button('连线')
              .fontSize(10)
              .backgroundColor('#EEF1F6')
              .fontColor('#273247')
              .onClick(() => this.toggleEditorTie())
            Button('倚音−')
              .fontSize(10)
              .backgroundColor('#EEF1F6')
              .fontColor('#273247')
              .onClick(() => this.updateEditorGrace(-1))
            Button('倚音+')
              .fontSize(10)
              .backgroundColor('#EEF1F6')
              .fontColor('#273247')
              .onClick(() => this.updateEditorGrace(1))
            Button('移除倚音')
              .fontSize(10)
              .backgroundColor('#EEF1F6')
              .fontColor('#273247')
              .onClick(() => this.updateEditorGrace(0, true))
          }
        }
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Auto)
        .width('100%')

        Text(this.editorNotice)
          .fontSize(12)
          .fontColor(this.editorNotice.indexOf('失败') >= 0 || this.editorNotice.indexOf('无效') >= 0 ?
            '#B42318' : '#687386')
          .width('100%')

        if (this.editorLeaveConfirm) {
          Column({ space: 8 }) {
            Text('当前曲谱有未保存修改。')
              .fontSize(13)
              .fontColor('#B42318')
              .width('100%')
            Row({ space: 8 }) {
              Button('保存并继续')
                .fontSize(11)
                .backgroundColor('#315EFB')
                .onClick(() => this.confirmEditorSaveBeforeAction())
              Button('放弃修改')
                .fontSize(11)
                .backgroundColor('#B42318')
                .onClick(() => this.discardEditorBeforeAction())
              Button('取消')
                .fontSize(11)
                .backgroundColor('#EEF1F6')
                .fontColor('#273247')
                .onClick(() => {
                  this.editorPendingAction = '';
                  this.editorLeaveConfirm = false;
                })
            }
          }
          .width('100%')
          .padding(10)
          .backgroundColor('#FFF0EE')
          .borderRadius(10)
        }

        if (this.editorDeleteConfirm) {
          Row({ space: 8 }) {
            Text('确认删除当前已保存曲谱？')
              .fontSize(12)
              .fontColor('#B42318')
            Blank()
            Button('确认删除')
              .fontSize(10)
              .backgroundColor('#B42318')
              .onClick(() => this.deleteEditorScore())
            Button('取消')
              .fontSize(10)
              .backgroundColor('#EEF1F6')
              .fontColor('#273247')
              .onClick(() => this.editorDeleteConfirm = false)
          }
          .width('100%')
          .padding(10)
          .backgroundColor('#FFF0EE')
          .borderRadius(10)
        } else {
          Button('删除当前曲谱')
            .width('100%')
            .enabled(this.editorScores.some((score: Score): boolean => score.id === this.editorScore.id))
            .backgroundColor('#EEF1F6')
            .fontColor('#B42318')
            .onClick(() => this.editorDeleteConfirm = true)
        }
      }
      .width('100%')
      .padding({ bottom: 12 })
    }
    .width('100%')
    .height('100%')
    .scrollable(ScrollDirection.Vertical)
    .scrollBar(BarState.Auto)
  }

  @Builder
  private settingsBody() {
    Column({ space: 10 }) {
      Row() {
        Column({ space: 3 }) {
          Text('设置')
            .fontSize(24)
            .fontWeight(FontWeight.Bold)
          Text('全部设置仅保存在本机')
            .fontSize(12)
            .fontColor('#687386')
        }
        .alignItems(HorizontalAlign.Start)
        Blank()
        if (this.settingsLoading) {
          Text('读取中…')
            .fontSize(12)
            .fontColor('#687386')
        }
      }
      .width('100%')

      Scroll() {
        Column({ space: 2 }) {
          Text('显示')
            .fontSize(13)
            .fontColor('#315EFB')
            .width('100%')
          this.settingsSwitchRow('显示波形', '控制时间轴中的录音波形',
            'showWaveform', this.userSettings.showWaveform)
          this.settingsSwitchRow('显示实时音高', '关闭后仍继续录音和检测，仅隐藏画面',
            'showLivePitch', this.userSettings.showLivePitch)
          this.settingsSwitchRow('显示科学音名', '例如 A4、C#5',
            'showScientificNoteName', this.userSettings.showScientificNoteName)
          this.settingsSwitchRow('显示简谱标注', '在支持的视图显示 1–7 标注',
            'showJianpu', this.userSettings.showJianpu)
          this.settingsSwitchRow('显示钢琴', '控制工作台左侧钢琴区域',
            'showPiano', this.userSettings.showPiano)
          this.settingsSwitchRow('纵向锁定', '锁定音高视口，避免自动缩放',
            'verticalLock', this.userSettings.verticalLock)
          this.settingsSwitchRow('钢琴位于左侧', '关闭后使用右侧布局',
            'pianoOnLeft', this.userSettings.pianoOnLeft)

          Divider()
            .color('#E2E7EF')
            .margin({ top: 8, bottom: 8 })

          Text('收音阈值 ' + this.userSettings.receiveThreshold.toString())
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .width('100%')
          Text('范围 0–100；调整后从下一帧开始生效')
            .fontSize(12)
            .fontColor('#687386')
            .width('100%')
          Slider({ value: this.userSettings.receiveThreshold, min: 0, max: 100, step: 1 })
            .selectedColor('#315EFB')
            .onChange((value: number, mode: SliderChangeMode): void => {
              if (mode === SliderChangeMode.End || mode === SliderChangeMode.Moving) {
                this.updateReceiveThreshold(value);
              }
            })
            .width('100%')

          Text('默认选调')
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .width('100%')
            .margin({ top: 12 })
          Scroll() {
            Row({ space: 6 }) {
              ForEach(this.selectableKeys, (key: string) => {
                Button(key)
                  .fontSize(11)
                  .backgroundColor(this.userSettings.selectedKey === key ? '#315EFB' : '#EEF1F6')
                  .fontColor(this.userSettings.selectedKey === key ? Color.White : '#273247')
                  .onClick(() => {
                    this.updateSelectedKey(key);
                  })
              }, (key: string) => key)
            }
          }
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Off)
          .width('100%')
          .height(44)

          if (this.settingsNotice.length > 0) {
            Text(this.settingsNotice)
              .fontSize(12)
              .fontColor(this.settingsNotice.indexOf('失败') >= 0 ? '#B42318' : '#1D7A46')
              .width('100%')
              .margin({ top: 10 })
          }

          Button('使用与隐私说明')
            .width('100%')
            .backgroundColor('#EEF1F6')
            .fontColor('#273247')
            .margin({ top: 12 })
            .onClick(() => {
              this.route = AppRoute.ABOUT;
            })

          if (this.restoreSettingsConfirm) {
            Column({ space: 8 }) {
              Text('确认恢复全部默认设置？当前本地设置会被替换。')
                .fontSize(13)
                .fontColor('#B42318')
                .width('100%')
              Row({ space: 8 }) {
                Button('确认恢复')
                  .fontSize(12)
                  .backgroundColor('#B42318')
                  .onClick(() => {
                    this.restoreDefaultSettings();
                  })
                Button('取消')
                  .fontSize(12)
                  .backgroundColor('#EEF1F6')
                  .fontColor('#273247')
                  .onClick(() => {
                    this.restoreSettingsConfirm = false;
                  })
              }
            }
            .width('100%')
            .padding(12)
            .backgroundColor('#FFF0EE')
            .borderRadius(10)
            .margin({ top: 12 })
          } else {
            Button('恢复默认设置')
              .width('100%')
              .backgroundColor('#EEF1F6')
              .fontColor('#B42318')
              .margin({ top: 12, bottom: 12 })
              .onClick(() => {
                this.restoreSettingsConfirm = true;
              })
          }
        }
        .width('100%')
      }
      .layoutWeight(1)
      .width('100%')
      .scrollable(ScrollDirection.Vertical)
      .scrollBar(BarState.Auto)
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  private aboutBody() {
    Scroll() {
      Column({ space: 14 }) {
        Text('本地使用与隐私说明')
          .fontSize(24)
          .fontWeight(FontWeight.Bold)
          .width('100%')
        Text('知唱是离线本地工具，不要求账号，不包含会员、订阅、支付、广告或云服务。')
          .fontSize(15)
          .width('100%')
        Text('麦克风只在你主动开始测音或录音后使用，用于实时音高检测和生成本地 WAV；进入后台会安全停止，不进行后台录音。')
          .fontSize(15)
          .width('100%')
        Text('录音、音高轨迹、自编曲、设置和索引默认保存在应用数据目录，不自动上传，也不声明网络能力。')
          .fontSize(15)
          .width('100%')
        Text('“导出 WAV”只把副本写入系统 Download，应用内原件保留；完整备份的目标位置和导入文件均由你主动选择。')
          .fontSize(15)
          .width('100%')
        Text('当前内置钢琴音源来自原 APK，仅用于本地开发学习和真机测试，不用于公开分发或商业用途。')
          .fontSize(15)
          .fontColor('#687386')
          .width('100%')
        Button('返回设置')
          .width('100%')
          .backgroundColor('#315EFB')
          .margin({ top: 8, bottom: 12 })
          .onClick(() => {
            this.route = AppRoute.SETTINGS;
          })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
    .scrollable(ScrollDirection.Vertical)
    .scrollBar(BarState.Auto)
  }

  @Builder
  private routeBody() {
    if (this.route === AppRoute.WORKBENCH) {
      this.workbenchBody()
    } else if (this.route === AppRoute.ARCHIVES) {
      this.archivesBody()
    } else if (this.route === AppRoute.TRAINING) {
      this.trainingBody()
    } else if (this.route === AppRoute.EDITOR) {
      this.editorBody()
    } else if (this.route === AppRoute.SETTINGS) {
      this.settingsBody()
    } else if (this.route === AppRoute.ABOUT) {
      this.aboutBody()
    } else {
      Column({ space: 12 }) {
        Text(this.titleForRoute(this.route))
          .fontSize(24)
          .fontWeight(FontWeight.Bold)
          .width('100%')
        Text('领域模块已开始开发，平台存储和完整交互将在后续垂直切片接入。')
          .fontSize(15)
          .fontColor('#687386')
          .width('100%')
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
    }
  }

  @Builder
  private navigationButton(label: string, route: AppRoute) {
    Button(label)
      .layoutWeight(1)
      .fontSize(12)
      .backgroundColor(this.route === route ? '#315EFB' : '#EEF1F6')
      .fontColor(this.route === route ? Color.White : '#273247')
      .onClick(() => {
        this.navigate(route);
      })
  }

  @Builder
  private onboardingOverlay() {
    Stack({ alignContent: Alignment.Center }) {
      Column() {
      }
      .width('100%')
      .height('100%')
      .backgroundColor('#99000000')

      Column({ space: 12 }) {
        Text('欢迎使用知唱')
          .fontSize(24)
          .fontWeight(FontWeight.Bold)
          .width('100%')
        Text('本地使用与隐私说明')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor('#315EFB')
          .width('100%')
        Text('本应用完全离线，不需要登录，也不包含会员、订阅、支付、广告或云服务。')
          .fontSize(14)
          .width('100%')
        Text('只有在你主动开始测音或录音后才会申请并使用麦克风；录音与音高数据默认只保存在本机，进入后台会安全停止。')
          .fontSize(14)
          .width('100%')
        Text('WAV 导出只复制到系统 Download；完整备份和导入均由你主动选择文件。')
          .fontSize(14)
          .width('100%')
        Text('原 APK 钢琴音源仅限本地开发学习和真机测试。')
          .fontSize(13)
          .fontColor('#687386')
          .width('100%')
        Button('已阅读，开始使用')
          .width('100%')
          .backgroundColor('#315EFB')
          .margin({ top: 6 })
          .onClick(() => {
            this.acknowledgeOnboarding();
          })
      }
      .width('88%')
      .padding(20)
      .backgroundColor('#FFFFFF')
      .borderRadius(18)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  private microphonePurposeOverlay() {
    Stack({ alignContent: Alignment.Center }) {
      Column() {
      }
      .width('100%')
      .height('100%')
      .backgroundColor('#99000000')

      Column({ space: 12 }) {
        Text('麦克风用途')
          .fontSize(22)
          .fontWeight(FontWeight.Bold)
          .width('100%')
        Text('麦克风用于实时测音、音高检测和生成本地 WAV 录音。音频不会自动上传，应用进入后台时会安全停止录音。')
          .fontSize(14)
          .width('100%')
        Text('继续后将显示系统麦克风权限窗口；你也可以取消并继续使用钢琴、曲库、编辑器和历史存档。')
          .fontSize(13)
          .fontColor('#687386')
          .width('100%')
        Button('继续并申请权限')
          .width('100%')
          .backgroundColor('#315EFB')
          .onClick(() => {
            this.acceptMicrophonePurpose();
          })
        Button('取消')
          .width('100%')
          .backgroundColor('#EEF1F6')
          .fontColor('#273247')
          .onClick(() => {
            this.microphonePurposeVisible = false;
          })
      }
      .width('88%')
      .padding(20)
      .backgroundColor('#FFFFFF')
      .borderRadius(18)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      Column({ space: 12 }) {
        Row() {
        Text('知唱')
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
        Blank()
        Text('离线本地版')
          .fontSize(12)
          .fontColor('#687386')
        }
        .width('100%')
        .height(44)

        Column() {
          this.routeBody()
        }
        .layoutWeight(1)
        .width('100%')

        Row({ space: 6 }) {
          this.navigationButton('工作台', AppRoute.WORKBENCH)
          this.navigationButton('存档', AppRoute.ARCHIVES)
          this.navigationButton('跟练', AppRoute.TRAINING)
          this.navigationButton('编辑', AppRoute.EDITOR)
          this.navigationButton('设置', AppRoute.SETTINGS)
        }
        .width('100%')
        .height(52)
      }
      .width('100%')
      .height('100%')
      .padding({ left: 16, right: 16, top: 12, bottom: 8 })
      .backgroundColor('#FFFFFF')

      if (this.onboardingVisible) {
        this.onboardingOverlay()
      } else if (this.microphonePurposeVisible) {
        this.microphonePurposeOverlay()
      }
    }
    .width('100%')
    .height('100%')
  }
}
