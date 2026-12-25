import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { hdsMaterial, HdsTabs } from '@kit.UIDesignKit';
import { ArchiveController } from '../controllers/ArchiveController';
import { RecordingSource, WorkingRecording } from '../services/archive/RecordingSource';
import {
  FinalizedCaptureSession,
  SessionController,
  SessionControllerListener
} from '../controllers/SessionController';
import { AudioFrame } from '../domain/audio/AudioFrame';
import {
  ArchiveIndexRecord,
  ArchiveSortField,
  ArchiveSourceMode,
  ArchiveState
} from '../domain/archive/ArchiveModel';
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
import { clipPitchPoints, clipWaveformBuckets, TimelineWaveformBucket } from '../domain/timeline/TimelineModel';
import {
  HarmonyPianoEngine,
  PianoLoadListener,
  PianoStreamHandle
} from '../services/piano/HarmonyPianoEngine';
import { buildPianoKeys, PianoKey } from '../services/piano/PianoKeyMap';
import { midiToScientificNoteName } from '../services/piano/PianoKeyMap';
import {
  CHART_BOTTOM_PADDING, CHART_TOP_PADDING, ChartPalette, chartPalette, DEFAULT_PITCH_SPAN,
  LABEL_GUTTER, MAX_PITCH_SPAN, MIN_PITCH_SPAN, PitchChart, PITCH_BLUE
} from '../components/PitchChart';
import {
  DEFAULT_WINDOW_SECONDS, HIGH_MIDI, LOW_MIDI, pitchAtTime, PitchSample, shiftedTime, toPitchSamples,
  windowSeconds
} from '../domain/timeline/PitchTrace';
import { loadBuiltInScores } from '../services/score/BuiltInScoreResourceLoader';
import { UserScoreRepository } from '../services/score/UserScoreRepository';
import {
  HarmonyTrainingScheduler,
  TrainingProgress,
  TrainingSchedulerListener
} from '../services/training/HarmonyTrainingScheduler';
import { ThemeMode, UserSettings } from '../services/contracts/SettingsPort';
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
import { ABILITY_BACKGROUND_EVENT, ABILITY_CONFIGURATION_EVENT, ABILITY_DESTROY_EVENT } from '../store/LifecycleEvents';
import { CaptureHandle } from '../services/contracts/AudioCapturePort';

const CAPTURE_FRAME_SAMPLE_COUNT: number = 1024;
const BOTTOM_BAR_CONTENT_INSET: number = 90;
// 录音跟随的一阶低通时间常数：约 0.2s 收敛到新音高，抑制颤音抖动。
const PITCH_FOLLOW_TIME_CONSTANT: number = 0.07;
// 录音暂停后回放半成品时使用的虚拟曲目 id。
const LIVE_CAPTURE_PLAYBACK_ID: string = '__live_capture__';
// 存档卡缩略波形的柱数：按卡片宽度铺满，超出部分由裁剪去掉。
const ARCHIVE_WAVE_BARS: number = 64;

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

/** 存档页分组：按创建日期分组时一组即一天。 */
interface ArchiveGroupView {
  label: string;
  items: ArchiveIndexRecord[];
}

/** 列表行：表头行只渲染日期与数量，卡片行渲染存档卡（左滑出操作）。 */
class ArchiveListRow {
  readonly key: string;
  readonly isHeader: boolean;
  readonly label: string;
  readonly count: number;
  readonly item: ArchiveIndexRecord;

  constructor(key: string, isHeader: boolean, label: string, count: number, item: ArchiveIndexRecord) {
    this.key = key;
    this.isHeader = isHeader;
    this.label = label;
    this.count = count;
    this.item = item;
  }
}

@Entry
@Component
struct Index {
  @Provide('pathStack') private pathStack: NavPathStack = new NavPathStack();
  @State private route: AppRoute = AppRoute.WORKBENCH;
  @State private selectedTabIndex: number = 0;
  @State private captureStatus: string = '就绪';
  @State private capturing: boolean = false;
  @State private capturePaused: boolean = false;
  @State private captureTransitioning: boolean = false;
  @State private pitchHz: number = 0;
  @State private noteName: string = '--';
  @State private chartPositionMs: number = 0;
  @State private chartDurationMs: number = 0;
  @State private elapsedMs: number = 0;
  @State private frameCount: number = 0;
  @State private archiveItems: ArchiveIndexRecord[] = [];
  @State private archiveLoading: boolean = false;
  @State private pendingCapture?: WorkingRecording = undefined;
  @State private savedRecording?: ArchiveIndexRecord = undefined;
  @State private transportBusy: boolean = false;
  @State private savingArchive: boolean = false;
  @State private exportingArchiveId: string = '';
  @State private archiveSearchText: string = '';
  @State private renamingArchiveId: string = '';
  @State private renameDraft: string = '';
  @State private archiveOperationId: string = '';
  /** 左滑抽屉的重建标记：自增后 ForEach key 变化，列表项重建即收起抽屉。 */
  @State private archiveSwipeEpoch: number = 0;
  @State private playbackArchiveId: string = '';
  @State private playbackActive: boolean = false;
  @State private playbackPaused: boolean = false;
  @State private playbackPositionMs: number = 0;
  @State private playbackDurationMs: number = 0;
  @State private playbackSampleIndex: number = 0;
  @State private playbackToken: number = 0;
  /** 详情页拖动定位时的临时位置（ms），-1 表示未在拖动。 */
  @State private detailSeekMs: number = -1;
  @State private pianoLoading: boolean = false;
  @State private pianoReady: boolean = false;
  @State private pianoLoadedCount: number = 0;
  @State private pianoTranspose: number = 0;
  @State private pianoLastNote: string = '--';
  @State private pianoActiveStreams: number = 0;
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
  @State private userSettings: UserSettings = createDefaultUserSettings();
  @State private darkTheme: boolean = true;
  @State private settingsLoading: boolean = false;
  @State private restoreSettingsConfirm: boolean = false;
  @State private backupBusy: boolean = false;
  @State private backupProgress: string = '';
  @State private restoreBackupSettings: boolean = false;
  @State private backupSheetVisible: boolean = false;
  @State private selectedArchiveId: string = '';
  private timelineFollowCursor: boolean = true;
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
  private notifySettingsSaved: boolean = true;
  private recoveredCaptureQueue: FinalizedCaptureSession[] = [];
  private editorClipboard: ScoreEvent[] = [];
  private readonly editorUndoStack: ScoreUndoStack = new ScoreUndoStack();
  private editorPendingAction: string = '';
  private editorPendingScoreId: string = '';
  private editorPendingRoute: AppRoute = AppRoute.EDITOR;
  private practiceUserScore?: Score;
  private captureStartTask?: Promise<OperationResult<CaptureHandle>>;
  private capturePauseTask?: Promise<OperationResult<void>>;
  private captureStopTask?: Promise<void>;
  private lifecycleStopTask?: Promise<void>;
  private readonly abilityBackgroundHandler: () => void = (): void => {
    this.safeStopForLifecycle('应用进入后台');
  };
  private readonly abilityDestroyHandler: () => void = (): void => {
    this.safeStopForLifecycle('应用窗口已关闭');
  };
  private readonly abilityConfigurationHandler: (colorMode: string) => void =
    (colorMode: string): void => {
      this.refreshTheme(colorMode);
    };
  private requestedColorMode: ConfigurationConstant.ColorMode =
    ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET;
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
  private readonly waveformContextSettings: RenderingContextSettings = new RenderingContextSettings(true);
  private readonly waveformContext: CanvasRenderingContext2D =
    new CanvasRenderingContext2D(this.waveformContextSettings);
  private readonly archiveWaveformContextSettings: RenderingContextSettings = new RenderingContextSettings(true);
  private readonly archiveWaveformContext: CanvasRenderingContext2D =
    new CanvasRenderingContext2D(this.archiveWaveformContextSettings);
  private readonly practiceContextSettings: RenderingContextSettings = new RenderingContextSettings(true);
  private readonly practiceContext: CanvasRenderingContext2D =
    new CanvasRenderingContext2D(this.practiceContextSettings);
  private timelinePitchPoints: PitchPoint[] = [];
  private timelineWaveformBuckets: TimelineWaveformBucket[] = [];
  private timelineCursorSampleIndex: number = 0;
  private timelineTotalSampleCount: number = 0;
  private timelineSampleRateHz: number = 22050;
  private timelineDrawScheduled: boolean = false;
  private readonly archivePitchContext: CanvasRenderingContext2D =
    new CanvasRenderingContext2D(this.timelineContextSettings);
  private timelineVisibleSampleCount: number = 22050 * DEFAULT_WINDOW_SECONDS;
  private timelinePanStartSampleIndex: number = 0;
  private timelinePinchStartSeconds: number = DEFAULT_WINDOW_SECONDS;
  private timelinePreviewSampleIndex: number = -1;
  private chartPitchCenter: number = 60;
  private chartPitchSpan: number = DEFAULT_PITCH_SPAN;
  private pitchPanStartCenter: number = 60;
  private pitchPinchStartSpan: number = DEFAULT_PITCH_SPAN;
  private pitchFollowMidi: number = 60;
  private pitchFollowTimeMs: number = 0;
  private pitchFollowActive: boolean = false;

  aboutToAppear(): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.hostContext = context;
    context.eventHub.on(ABILITY_BACKGROUND_EVENT, this.abilityBackgroundHandler);
    context.eventHub.on(ABILITY_DESTROY_EVENT, this.abilityDestroyHandler);
    context.eventHub.on(ABILITY_CONFIGURATION_EVENT, this.abilityConfigurationHandler);
    this.refreshTheme(this.hostContext.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK ?
      'dark' : 'light');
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
      this.hostContext.eventHub.off(ABILITY_CONFIGURATION_EVENT, this.abilityConfigurationHandler);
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


  private formatClock(milliseconds: number): string {
    const safeValue: number = Math.max(0, milliseconds);
    const totalCentiseconds: number = Math.floor(safeValue / 10);
    const centiseconds: number = totalCentiseconds % 100;
    const totalSeconds: number = Math.floor(totalCentiseconds / 100);
    const seconds: number = totalSeconds % 60;
    const minutes: number = Math.floor(totalSeconds / 60);
    const pad = (value: number): string => value < 10 ? '0' + value.toString() : value.toString();
    return pad(minutes) + ':' + pad(seconds) + '.' + pad(centiseconds);
  }

  private currentCents(): number {
    if (this.pitchHz <= 0) {
      return 0;
    }
    const midiValue: number = 69 + 12 * Math.log2(this.pitchHz / 440);
    return Math.round((midiValue - Math.round(midiValue)) * 100);
  }

  private archiveTotalDurationMs(): number {
    let total: number = 0;
    for (let index: number = 0; index < this.archiveItems.length; index++) {
      total += this.archiveItems[index].durationMs;
    }
    return total;
  }

  private archiveTotalBytes(): number {
    let total: number = 0;
    for (let index: number = 0; index < this.archiveItems.length; index++) {
      total += this.archiveItems[index].audioByteLength;
    }
    return total;
  }

  private selectedArchiveTitle(): string {
    for (let index: number = 0; index < this.archiveItems.length; index++) {
      if (this.archiveItems[index].id === this.selectedArchiveId) {
        return this.archiveItems[index].title;
      }
    }
    return '存档详情';
  }

  private archiveSourceLabel(sourceMode: ArchiveSourceMode): string {
    switch (sourceMode) {
      case ArchiveSourceMode.TRAINING_RECORDING:
        return '跟练录音';
      case ArchiveSourceMode.IMPORTED_BACKUP:
        return '备份导入';
      default:
        return '自由录音';
    }
  }

  private formatFileSize(byteLength: number): string {
    if (byteLength < 1024 * 1024) {
      return (byteLength / 1024).toFixed(1) + ' KB';
    }
    return (byteLength / (1024 * 1024)).toFixed(2) + ' MB';
  }

  /** 存档卡用 mm:ss，不带百分秒。 */
  private formatArchiveDuration(milliseconds: number): string {
    const totalSeconds: number = Math.max(0, Math.floor(milliseconds / 1000));
    const pad = (value: number): string => value < 10 ? '0' + value.toString() : value.toString();
    return pad(Math.floor(totalSeconds / 60)) + ':' + pad(totalSeconds % 60);
  }

  private archiveTimeLabel(epochMs: number): string {
    const date: Date = new Date(epochMs);
    const pad = (value: number): string => value < 10 ? '0' + value.toString() : value.toString();
    return pad(date.getHours()) + ':' + pad(date.getMinutes());
  }

  /** 分组标题：今天 / 昨天 / 12月20日 / 2025年12月20日。 */
  private archiveDayLabel(epochMs: number): string {
    const date: Date = new Date(epochMs);
    const now: Date = new Date();
    const dayStart = (value: Date): number =>
      new Date(value.getFullYear(), value.getMonth(), value.getDate()).getTime();
    const diffDays: number = Math.round((dayStart(now) - dayStart(date)) / 86400000);
    if (diffDays <= 0) {
      return '今天';
    }
    if (diffDays === 1) {
      return '昨天';
    }
    const monthDay: string = (date.getMonth() + 1).toString() + '月' + date.getDate().toString() + '日';
    return date.getFullYear() === now.getFullYear() ? monthDay :
      date.getFullYear().toString() + '年' + monthDay;
  }

  /** 列表分组：固定按创建日期分组，最新的日期在前。 */
  private archiveGroupViews(): ArchiveGroupView[] {
    const groups: ArchiveGroupView[] = [];
    for (let index: number = 0; index < this.archiveItems.length; index++) {
      const item: ArchiveIndexRecord = this.archiveItems[index];
      const label: string = this.archiveDayLabel(item.createdAtEpochMs);
      let target: ArchiveGroupView | undefined = undefined;
      for (let cursor: number = 0; cursor < groups.length; cursor++) {
        if (groups[cursor].label === label) {
          target = groups[cursor];
          break;
        }
      }
      if (target === undefined) {
        target = { label: label, items: [] };
        groups.push(target);
      }
      target.items.push(item);
    }
    return groups;
  }

  /** 卡片缩略波形：按存档 id 生成稳定的柱高（vp），不额外读盘。 */
  private archiveWaveHeights(item: ArchiveIndexRecord): number[] {
    const heights: number[] = [];
    let seed: number = 0;
    for (let cursor: number = 0; cursor < item.id.length; cursor++) {
      seed += item.id.charCodeAt(cursor);
    }
    for (let index: number = 0; index < ARCHIVE_WAVE_BARS; index++) {
      const wave: number = Math.abs(Math.sin((index + seed) * 0.43) * Math.cos((index + seed) * 0.17));
      heights.push(6 + wave * 26);
    }
    return heights;
  }

  /** 该存档当前的回放进度（0–1），未在播放时为 0。 */
  private archivePlayRatio(item: ArchiveIndexRecord): number {
    if (this.playbackArchiveId !== item.id || item.durationMs <= 0) {
      return 0;
    }
    return Math.max(0, Math.min(1, this.playbackPositionMs / item.durationMs));
  }

  /** 把分组结果摊平成 List 行，表头行夹在各组卡片之前。 */
  private archiveListRows(): ArchiveListRow[] {
    const rows: ArchiveListRow[] = [];
    const groups: ArchiveGroupView[] = this.archiveGroupViews();
    for (let groupIndex: number = 0; groupIndex < groups.length; groupIndex++) {
      const group: ArchiveGroupView = groups[groupIndex];
      const placeholder: ArchiveIndexRecord | undefined = group.items.length > 0 ? group.items[0] : undefined;
      if (placeholder !== undefined) {
        rows.push(new ArchiveListRow('header:' + group.label, true, group.label, group.items.length, placeholder));
      }
      for (let itemIndex: number = 0; itemIndex < group.items.length; itemIndex++) {
        const item: ArchiveIndexRecord = group.items[itemIndex];
        rows.push(new ArchiveListRow('card:' + item.id, false, group.label, 0, item));
      }
    }
    return rows;
  }

  private tabIndexForRoute(route: AppRoute): number {
    switch (route) {
      case AppRoute.WORKBENCH:
        return 0;
      case AppRoute.ARCHIVES:
        return 1;
      case AppRoute.SETTINGS:
        return 2;
      default:
        // 跟练、编辑入口已隐藏，落到它们的路由统一回到工作台。
        return 0;
    }
  }

  private routeForTabIndex(index: number): AppRoute {
    switch (index) {
      case 1:
        return AppRoute.ARCHIVES;
      case 2:
        return AppRoute.SETTINGS;
      default:
        return AppRoute.WORKBENCH;
    }
  }

  private canChangeTab(currentIndex: number, comingIndex: number): boolean {
    if (currentIndex === comingIndex) {
      return true;
    }
    const target: AppRoute = this.routeForTabIndex(comingIndex);
    if (this.route === AppRoute.EDITOR && target !== AppRoute.EDITOR && this.editorDirty) {
      this.editorPendingAction = 'route';
      this.editorPendingRoute = target;
      this.editorLeaveConfirm = true;
      return false;
    }
    this.navigateResolved(target);
    return true;
  }

  private bottomTabStyle(icon: Resource, label: string): BottomTabBarStyle {
    return BottomTabBarStyle.of(icon, label)
      .labelStyle({
        selectedColor: $r('app.color.accent_color'),
        unselectedColor: $r('app.color.text_tertiary')
      })
      .iconStyle({
        selectedColor: $r('app.color.accent_color'),
        unselectedColor: $r('app.color.text_tertiary')
      })
      .padding({ top: 6, bottom: 5, left: 2, right: 2 });
  }

  @Builder
  private pathMap(routeName: string) {
    if (routeName === 'about') {
      NavDestination() {
        this.aboutBody()
      }
      .title('使用与隐私说明')
      .backgroundColor($r('app.color.page_background'))
    } else if (routeName === 'archiveDetail') {
      NavDestination() {
        this.archiveDetailBody()
      }
      .title(this.selectedArchiveTitle())
      .menus(this.archiveDetailMenu)
      .backgroundColor($r('app.color.page_background'))
      .onBackPressed((): boolean => {
        this.closeArchiveDetail();
        return false;
      })
    }
  }

  /** 详情页顶栏右侧的「更多」菜单：导出、删除都收进这里。 */
  @Builder
  private archiveDetailMenu() {
    // 与系统返回按钮同规格：透明点击区 + 24vp 图标，避免带底色时与左侧箭头错位。
    Button({ type: ButtonType.Circle }) {
      Image($r('app.media.workbench_more'))
        .width(24)
        .height(24)
        .fillColor($r('app.color.text_primary'))
        .draggable(false)
    }
    .width(40)
    .height(40)
    .backgroundColor(Color.Transparent)
    .margin({ right: 8 })
    .bindMenu([
      {
        value: '导出 WAV',
        action: (): void => {
          const current: ArchiveIndexRecord | undefined = this.selectedArchiveItem();
          if (current !== undefined) {
            this.exportArchive(current);
          }
        }
      },
      {
        value: '删除',
        action: (): void => {
          const current: ArchiveIndexRecord | undefined = this.selectedArchiveItem();
          if (current !== undefined) {
            this.requestDeleteFromDetail(current);
          }
        }
      }
    ])
  }

  /** 详情页当前打开的存档。 */
  private selectedArchiveItem(): ArchiveIndexRecord | undefined {
    if (this.selectedArchiveId.length === 0) {
      return undefined;
    }
    return this.archiveItems.find((entry: ArchiveIndexRecord): boolean => entry.id === this.selectedArchiveId);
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
      this.showTopNotice('请先保存或放弃上一段录音');
      return;
    }
    if (!this.microphonePurposeAccepted) {
      this.microphonePurposeVisible = true;
      return;
    }
    this.captureTransitioning = true;
    await this.stopArchivePlayback(true);
    this.savedRecording = undefined;
    this.captureStatus = '正在申请麦克风权限…';
    this.pitchHz = 0;
    this.noteName = '--';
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
      this.capturePaused = false;
      this.captureStatus = '实时测音中';
      return;
    }
    this.captureStatus = '未开始';
    this.showTopNotice(this.errorText(result.error));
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
      this.showTopNotice('说明已关闭，但确认状态保存失败；下次启动会再次显示。');
    }
  }

  private acceptMicrophonePurpose(): void {
    this.microphonePurposeVisible = false;
    this.microphonePurposeAccepted = true;
    this.startCapture();
  }

  private handleCaptureFailure(error: AppError): void {
    this.showTopNotice(this.errorText(error));
    this.stopCapture('录音已因设备或写入异常安全停止');
  }

  private async initializeArchives(): Promise<void> {
    if (this.archiveController === undefined) {
      return;
    }
    const result = await this.archiveController.initialize();
    if (!result.ok) {
      this.showTopNotice(this.errorText(result.error));
      return;
    }
    if (result.value !== undefined) {
      if (result.value.recoveryIssueCount > 0) {
        this.showTopNotice('已根据 manifest 重建索引；发现 ' +
          result.value.recoveryIssueCount.toString() + ' 项异常，原文件已保留。');
      } else if (result.value.resumedDeletionCount > 0) {
        this.showTopNotice('已完成 ' + result.value.resumedDeletionCount.toString() +
          ' 个上次中断的回收操作。');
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
        this.showTopNotice(this.errorText(result.error));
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
    this.setPendingCapture(recovered);
    if (this.pendingCapture !== undefined && this.route === AppRoute.WORKBENCH) {
      this.loadArchiveTimeline(this.pendingCapture);
    }
    this.frameCount = Math.ceil(recovered.wav.sampleCount / CAPTURE_FRAME_SAMPLE_COUNT);
    this.captureStatus = recovered.pitchComplete ?
      '已恢复一段未保存录音' : '已修复一段异常中断录音（音高轨迹可能不完整）';
  }

  private async refreshArchives(): Promise<void> {
    if (this.archiveController === undefined || this.archiveLoading) {
      return;
    }
    this.archiveLoading = true;
    const result = await this.archiveController.listReady(
      this.archiveSearchText, ArchiveSortField.CREATED_AT, true);
    this.archiveLoading = false;
    if (!result.ok) {
      this.showTopNotice(this.errorText(result.error));
      return;
    }
    this.archiveItems = result.value === undefined ? [] : result.value;
  }

  private async exportArchive(item: RecordingSource): Promise<void> {
    if (this.archiveController === undefined || this.exportingArchiveId.length > 0) {
      return;
    }
    this.exportingArchiveId = item.id;
    const result = await this.archiveController.exportWav(item);
    this.exportingArchiveId = '';
    if (!result.ok || result.value === undefined) {
      this.showTopNotice(this.errorText(result.error));
      return;
    }
    this.showTopNotice('已导出到 Download：' + result.value.fileName);
  }

  private async exportFullBackup(): Promise<void> {
    if (this.backupExportService === undefined || this.backupBusy) {
      return;
    }
    this.backupBusy = true;
    this.backupProgress = '正在准备完整备份…';
    const listener: FullBackupProgressListener = new BackupProgressUiListener((message: string): void => {
      this.backupProgress = message;
    });
    const result = await this.backupExportService.exportBackup(listener);
    this.backupBusy = false;
    if (!result.ok || result.value === undefined) {
      this.backupProgress = '';
      if (result.error?.code !== AppErrorCode.CANCELLED) {
        this.showTopNotice(this.errorText(result.error));
      } else {
        this.showTopNotice(result.error.message);
      }
      return;
    }
    const receipt: FullBackupExportReceipt = result.value;
    this.backupProgress = '';
    this.showTopNotice('完整备份已导出：' + receipt.fileName + '（' +
      receipt.archiveCount.toString() + ' 个存档，' + receipt.scoreCount.toString() + ' 份自编曲）');
  }

  private async importFullBackup(): Promise<void> {
    if (this.backupImportService === undefined || this.backupBusy) {
      return;
    }
    await this.stopArchivePlayback(true);
    this.backupBusy = true;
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
        this.showTopNotice(this.errorText(result.error));
      } else {
        this.showTopNotice(result.error.message);
      }
      return;
    }
    const receipt: FullBackupImportReceipt = result.value;
    this.backupProgress = '';
    this.showTopNotice('完整备份已导入：' + receipt.archiveCount.toString() + ' 个存档，' +
      receipt.scoreCount.toString() + ' 份自编曲' +
      (receipt.settingsRestored ? '，设置已恢复' : '，设置保持不变'));
    await this.refreshArchives();
    this.refreshUserScores();
    if (receipt.settingsRestored) {
      await this.initializeSettings();
    }
  }

  /** 收起当前滑出的抽屉（重建列表项）。 */
  private closeArchiveSwipe(): void {
    this.archiveSwipeEpoch++;
  }

  private beginRename(item: ArchiveIndexRecord): void {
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
      this.showTopNotice('存档标题不能为空');
      return;
    }
    this.archiveOperationId = item.id;
    const result = await this.archiveController.rename(item, title);
    this.archiveOperationId = '';
    if (!result.ok) {
      this.showTopNotice(this.errorText(result.error));
      return;
    }
    if (result.value !== undefined) {
      if (this.savedRecording?.id === item.id) {
        this.savedRecording = result.value;
      }
      const refreshedItems: ArchiveIndexRecord[] = [];
      for (let index: number = 0; index < this.archiveItems.length; index++) {
        const current: ArchiveIndexRecord = this.archiveItems[index];
        refreshedItems.push(current.id === item.id ? result.value : current);
      }
      this.archiveItems = refreshedItems;
    }
    this.cancelRename();
    this.showTopNotice('存档标题已更新');
    await this.refreshArchives();
  }

  /** 删除确认走系统弹窗，不再改动卡片自身布局。 */
  private requestDelete(item: ArchiveIndexRecord): void {
    this.cancelRename();
    this.showDeleteConfirm(item, false);
  }

  /** 详情页的删除确认同样走弹窗，确认后返回列表。 */
  private requestDeleteFromDetail(item: ArchiveIndexRecord): void {
    this.cancelRename();
    this.showDeleteConfirm(item, true);
  }

  private showDeleteConfirm(item: ArchiveIndexRecord, fromDetail: boolean): void {
    this.getUIContext().showAlertDialog({
      title: '删除存档',
      message: '「' + item.title + '」的录音、波形和音高轨迹会一并删除，且无法恢复。',
      primaryButton: {
        value: '取消',
        action: (): void => {}
      },
      secondaryButton: {
        value: '删除',
        fontColor: $r('app.color.record_color'),
        action: (): void => {
          if (fromDetail) {
            this.confirmDeleteFromDetail(item);
          } else {
            this.confirmDelete(item);
          }
        }
      }
    });
  }

  private async confirmDelete(item: ArchiveIndexRecord): Promise<void> {
    if (this.archiveController === undefined || this.archiveOperationId.length > 0) {
      return;
    }
    this.archiveOperationId = item.id;
    if (this.playbackArchiveId === item.id || this.timelineArchiveId === item.id) {
      await this.stopArchivePlayback(true);
    }
    const result = await this.archiveController.deleteForever(item);
    this.archiveOperationId = '';
    if (!result.ok) {
      this.showTopNotice(this.errorText(result.error));
      return;
    }
    if (this.savedRecording?.id === item.id) {
      this.savedRecording = undefined;
      this.elapsedMs = 0;
    }
    this.showTopNotice('存档已删除');
    await this.refreshArchives();
  }

  private openArchiveDetail(item: ArchiveIndexRecord): void {
    this.selectedArchiveId = item.id;
    this.cancelRename();
    this.pathStack.pushPathByName('archiveDetail', null);
    this.loadArchiveTimeline(item);
  }

  private closeArchiveDetail(): void {
    this.selectedArchiveId = '';
    this.stopArchivePlayback(true);
  }

  private async confirmDeleteFromDetail(item: ArchiveIndexRecord): Promise<void> {
    await this.confirmDelete(item);
    let stillExists: boolean = false;
    for (let index: number = 0; index < this.archiveItems.length; index++) {
      if (this.archiveItems[index].id === item.id) {
        stillExists = true;
        break;
      }
    }
    if (!stillExists) {
      this.selectedArchiveId = '';
      this.pathStack.pop();
    }
  }

  private async loadArchiveTimeline(item: RecordingSource, keepZoom: boolean = false): Promise<boolean> {
    if (this.archiveTimelineLoader === undefined || this.archiveTimelineLoading) {
      return false;
    }
    if (this.timelineArchiveId === item.id) {
      return true;
    }
    this.archiveTimelineLoading = true;
    this.archiveTimelineNotice = '正在读取波形与音高轨迹…';
    const timelineResult = this.archiveTimelineLoader.load(item);
    this.archiveTimelineLoading = false;
    if (!timelineResult.ok || timelineResult.value === undefined) {
      this.archiveTimelineNotice = '';
      this.showTopNotice(this.errorText(timelineResult.error));
      return false;
    }
    const timeline: LoadedArchiveTimeline = timelineResult.value;
    const span: number = this.timelineVisibleSampleCount / this.timelineSampleRateHz;
    this.timelineArchiveId = item.id;
    this.timelineArchiveTitle = item.title;
    this.timelinePitchPoints = timeline.pitchPoints;
    this.timelineWaveformBuckets = timeline.waveformBuckets;
    this.timelineSampleRateHz = timeline.sampleRateHz;
    this.timelineTotalSampleCount = timeline.totalSampleCount;
    this.timelineCursorSampleIndex = this.playbackArchiveId === item.id ? this.playbackSampleIndex : 0;
    this.archiveTimelineNotice = '已加载 ' + timeline.pitchPoints.length.toString() +
      ' 个音高点、' + timeline.waveformBuckets.length.toString() + ' 个波形桶';
    this.resetTimelineViewport();
    if (keepZoom) {
      this.timelineVisibleSampleCount = Math.round(span * this.timelineSampleRateHz);
    }
    return true;
  }

  private previewArchiveSeek(item: RecordingSource, positionMs: number): void {
    const safePositionMs: number = Math.min(Math.max(0, positionMs), item.durationMs);
    this.playbackArchiveId = item.id;
    this.playbackPositionMs = safePositionMs;
    this.playbackSampleIndex = Math.min(item.sampleCount,
      Math.round(safePositionMs * item.sampleRateHz / 1000));
    this.timelineCursorSampleIndex = this.playbackSampleIndex;
    this.scheduleTimelineDraw();
  }

  /** 详情页拖动定位（波形 / 进度条）：拖动中只做预览，不打断正在进行的回放。 */
  private previewDetailSeek(item: ArchiveIndexRecord, positionMs: number): void {
    const safeMs: number = Math.min(Math.max(0, positionMs), item.durationMs);
    this.detailSeekMs = safeMs;
    const total: number = this.timelineTotalSampleCount > 0 ?
      this.timelineTotalSampleCount : item.sampleCount;
    this.previewTimeline(Math.round(safeMs * item.sampleRateHz / 1000));
    if (this.timelinePreviewSampleIndex > total) {
      this.timelinePreviewSampleIndex = total;
    }
  }

  /** 松手后落到拖动位置：原本在播放则从新位置继续播放，否则只移动游标。 */
  private async commitDetailSeek(item: ArchiveIndexRecord, positionMs: number): Promise<void> {
    const safeMs: number = Math.min(Math.max(0, positionMs), item.durationMs);
    this.detailSeekMs = -1;
    if (this.capturing || this.transportBusy) {
      this.cancelTimelineSeek();
      return;
    }
    const total: number = this.timelineTotalSampleCount > 0 ?
      this.timelineTotalSampleCount : item.sampleCount;
    this.timelinePreviewSampleIndex = Math.max(0,
      Math.min(total, Math.round(safeMs * item.sampleRateHz / 1000)));
    await this.commitTimelineSeek();
  }

  /** 波形画布横坐标换算成时间位置。 */
  private detailSeekMsFromX(item: ArchiveIndexRecord, x: number): number {
    const width: number = this.archiveWaveformContext.width;
    if (width <= 0 || item.durationMs <= 0) {
      return 0;
    }
    return Math.min(1, Math.max(0, x / width)) * item.durationMs;
  }

  /** 进度条/波形当前应显示的位置：拖动中跟随手指，否则跟随回放。 */
  private detailPositionMs(item: ArchiveIndexRecord): number {
    if (this.detailSeekMs >= 0) {
      return Math.min(this.detailSeekMs, item.durationMs);
    }
    return this.playbackArchiveId === item.id ? Math.min(this.playbackPositionMs, item.durationMs) : 0;
  }

  private async toggleArchivePlayback(item: RecordingSource): Promise<void> {
    if (this.archiveController === undefined || this.archiveTimelineLoader === undefined ||
      this.archiveOperationId.length > 0 || this.archiveTimelineLoading) {
      return;
    }
    if (this.playbackActive && this.playbackArchiveId === item.id) {
      // 继续播放前清掉拖动预览，让视窗中心立即回到回放游标上。
      this.timelinePreviewSampleIndex = -1;
      this.timelineFollowCursor = true;
      const result = this.playbackPaused ? await this.archiveController.resumePlayback() :
        await this.archiveController.pausePlayback();
      if (!result.ok) {
        this.showTopNotice(this.errorText(result.error));
        return;
      }
      this.playbackPaused = !this.playbackPaused;
      return;
    }
    if (this.playbackActive) {
      await this.stopArchivePlayback(false);
    }
    if (!await this.loadArchiveTimeline(item, this.route === AppRoute.WORKBENCH)) {
      return;
    }
    if (this.playbackArchiveId !== item.id) {
      this.timelineCursorSampleIndex = 0;
      this.scheduleTimelineDraw();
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
    // 起播前清掉拖动预览、把游标对齐到起播点：画布中心从第一帧起就钉在播放点上。
    this.timelinePreviewSampleIndex = -1;
    this.timelineFollowCursor = true;
    this.timelineCursorSampleIndex = this.playbackSampleIndex;
    this.scheduleTimelineDraw();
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
          this.showTopNotice(this.errorText(error));
        }
      }
    );
    this.playbackToken = 0;
    const result = await this.archiveController.startPlayback(item, this.playbackSampleIndex, listener);
    if (!result.ok || result.value === undefined) {
      this.showTopNotice(this.errorText(result.error));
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
        this.showTopNotice(this.errorText(result.error));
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
        this.resetTimelineViewport();
      }
    }
  }

  private async toggleCapturePause(): Promise<void> {
    if (this.controller === undefined || !this.capturing || this.captureTransitioning ||
      this.captureStopTask !== undefined) {
      return;
    }
    const paused = !this.capturePaused;
    // 恢复采集前先释放回放占用的音频焦点，避免麦克风启动时被自身回放打断。
    if (!paused && this.playbackArchiveId === LIVE_CAPTURE_PLAYBACK_ID) {
      await this.stopArchivePlayback(false);
      this.playbackArchiveId = '';
      this.playbackPaused = false;
      this.playbackPositionMs = 0;
      this.playbackSampleIndex = 0;
    }
    this.captureTransitioning = true;
    this.capturePauseTask = this.controller.setPaused(paused);
    const result = await this.capturePauseTask;
    this.capturePauseTask = undefined;
    this.captureTransitioning = false;
    if (!result.ok) {
      this.showTopNotice(this.errorText(result.error));
      return;
    }
    this.capturePaused = paused;
    if (!paused) {
      // 继续录音：停掉半成品回放，十字定位线回到末尾。
      if (this.playbackArchiveId === LIVE_CAPTURE_PLAYBACK_ID) {
        await this.stopArchivePlayback(false);
        this.playbackArchiveId = '';
        this.playbackPaused = false;
        this.playbackPositionMs = 0;
        this.playbackSampleIndex = 0;
      }
      this.timelinePreviewSampleIndex = -1;
      this.timelineCursorSampleIndex = this.timelineTotalSampleCount;
      this.timelineFollowCursor = true;
      this.pitchFollowActive = false;
      this.scheduleTimelineDraw();
    } else if (this.isLivePlayback()) {
      await this.stopArchivePlayback(false);
    }
    this.captureStatus = paused ? '录音已暂停' : '实时测音中';
  }

  private async stopCapture(reason: string = '', save: boolean = false): Promise<void> {
    if (this.captureStopTask !== undefined) {
      await this.captureStopTask;
      return;
    }
    const task: Promise<void> = this.stopCaptureInternal(reason, save);
    this.captureStopTask = task;
    try {
      await task;
    } finally {
      this.captureStopTask = undefined;
    }
  }

  private async stopCaptureInternal(reason: string, save: boolean): Promise<void> {
    const startTask: Promise<OperationResult<CaptureHandle>> | undefined = this.captureStartTask;
    if (startTask !== undefined) {
      await startTask;
    }
    if (this.capturePauseTask !== undefined) {
      await this.capturePauseTask;
    }
    if (this.controller === undefined || !this.controller.isCapturing()) {
      this.capturing = false;
      this.capturePaused = false;
      this.captureTransitioning = false;
      return;
    }
    this.captureTransitioning = true;
    this.captureStatus = '正在停止…';
    // 收尾会重写 WAV 头，先停掉半成品回放。
    if (this.playbackArchiveId === LIVE_CAPTURE_PLAYBACK_ID) {
      await this.stopArchivePlayback(false);
      this.playbackArchiveId = '';
      this.playbackPaused = false;
      this.playbackPositionMs = 0;
      this.playbackSampleIndex = 0;
    }
    const result = await this.controller.stop();
    this.capturing = false;
    this.capturePaused = false;
    this.captureTransitioning = false;
    this.captureStatus = result.ok ? (reason.length > 0 ? reason : '已停止') : '停止失败';
    if (!result.ok) {
      this.showTopNotice(this.errorText(result.error));
      return;
    }
    if (result.value !== undefined) {
      this.setPendingCapture(result.value);
      if (save) {
        await this.saveCurrentCapture();
      }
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
      this.timelineTotalSampleCount = frame.firstSampleIndex + frame.validSampleCount;
      if (this.timelineFollowCursor) {
        this.timelineCursorSampleIndex = this.timelineTotalSampleCount;
      }
      this.timelineSampleRateHz = frame.sampleRateHz;
      this.scheduleTimelineDraw();
    }
  }

  private timelinePosition(): number {
    // 播放中位置只认回放游标：拖动/回看留下的预览位置若还留着，视窗会停在旧位置，
    // 当前播放的点就不在画布中间。
    if (this.playbackActive && !this.playbackPaused) {
      return this.playbackSampleIndex;
    }
    return this.timelinePreviewSampleIndex >= 0 ? this.timelinePreviewSampleIndex : this.timelineCursorSampleIndex;
  }

  /** 图表时间中心对应的采样点：录音时取已写入的最后一个采样，保证绘制与进度条都在右端。 */
  /** 正在回放暂停中的半成品录音。 */
  private isLivePlayback(): boolean {
    return this.playbackActive && this.playbackArchiveId === LIVE_CAPTURE_PLAYBACK_ID;
  }

  private timelineViewSample(): number {
    // 播放中一律以回放游标为视窗中心：预览位置只在暂停/拖动时生效，
    // 否则播放时画布会停住，看起来像是游标在画布上跑。
    if (this.playbackActive && !this.playbackPaused) {
      return this.playbackSampleIndex;
    }
    if (this.timelinePreviewSampleIndex >= 0) {
      return this.timelinePreviewSampleIndex;
    }
    // 暂停回放时进度跟随回放游标；录音时只有在跟随末尾时才钉在右端，
    // 用户手动拖动到历史位置后保持该位置，不再被拉回末尾。
    if (this.capturing && !this.isLivePlayback() && this.timelineFollowCursor &&
      this.timelineTotalSampleCount > 0) {
      return this.timelineTotalSampleCount;
    }
    return this.timelinePosition();
  }

  private timelineRenderStartSample(): number {
    const center: number = this.timelineTotalSampleCount > 0 ? this.timelineViewSample() :
      this.timelineVisibleSampleCount / 2;
    return Math.round(center - this.timelineVisibleSampleCount / 2);
  }

  private resetTimelineViewport(): void {
    this.timelineFollowCursor = true;
    this.timelinePreviewSampleIndex = -1;
    this.timelineVisibleSampleCount = this.timelineSampleRateHz * DEFAULT_WINDOW_SECONDS;
    this.chartPitchSpan = DEFAULT_PITCH_SPAN;
    this.chartPitchCenter = 60;
    this.pitchFollowActive = false;
    this.clampPitchWindow();
    this.scheduleTimelineDraw();
  }

  /** 纵向视窗限制在 A0–C8 之间，缩放后重新夹紧中心。 */
  private clampPitchWindow(): void {
    const span: number = Math.max(MIN_PITCH_SPAN, Math.min(MAX_PITCH_SPAN, this.chartPitchSpan));
    this.chartPitchSpan = span;
    if (span >= MAX_PITCH_SPAN) {
      this.chartPitchCenter = (LOW_MIDI + HIGH_MIDI) / 2;
      return;
    }
    const half: number = span / 2;
    this.chartPitchCenter = Math.max(LOW_MIDI + half, Math.min(HIGH_MIDI - half, this.chartPitchCenter));
  }

  private updatePitchPan(offsetY: number, plotHeight: number): void {
    if (plotHeight <= 0) {
      return;
    }
    this.chartPitchCenter = this.pitchPanStartCenter + offsetY * this.chartPitchSpan / plotHeight;
    this.clampPitchWindow();
    this.scheduleTimelineDraw();
  }

  /**
   * 用一阶低通把纵向视窗中心平滑拉到当前音高。
   * 录音和回放录音时都启用：十字线的横竖交叉点始终钉在画布中心，
   * 进度前进时移动的是画布内容（网格与轨迹），十字线本身不动。
   */
  private followLivePitch(samples: PitchSample[], center: number): void {
    // 暂停、拖动查看历史片段期间不跟随音高，避免视窗被拽回中心。
    const following: boolean = this.capturing ? !this.capturePaused :
      (this.playbackActive && !this.playbackPaused);
    if (!following || !this.timelineFollowCursor || !this.userSettings.showLivePitch) {
      this.pitchFollowActive = false;
      return;
    }
    const live: number | undefined = pitchAtTime(samples, center);
    if (live === undefined || !Number.isFinite(live)) {
      return;
    }
    const now: number = Date.now();
    if (!this.pitchFollowActive) {
      this.pitchFollowActive = true;
      this.pitchFollowMidi = live;
    } else {
      const deltaSeconds: number = Math.max(0, Math.min(0.5, (now - this.pitchFollowTimeMs) / 1000));
      const alpha: number = 1 - Math.exp(-deltaSeconds / PITCH_FOLLOW_TIME_CONSTANT);
      this.pitchFollowMidi += (live - this.pitchFollowMidi) * alpha;
    }
    this.pitchFollowTimeMs = now;
    this.chartPitchCenter = this.pitchFollowMidi;
    this.clampPitchWindow();
    this.pitchFollowMidi = this.chartPitchCenter;
  }

  private previewTimeline(sample: number): void {
    if (this.transportBusy || this.timelineTotalSampleCount === 0) {
      return;
    }
    this.timelinePreviewSampleIndex = Math.max(0, Math.min(this.timelineTotalSampleCount, Math.round(sample)));
    this.scheduleTimelineDraw();
  }

  private beginTimelinePan(): void {
    this.timelinePanStartSampleIndex = this.timelinePosition();
    this.pitchPanStartCenter = this.chartPitchCenter;
  }

  private updateTimelinePan(offsetX: number, offsetY: number, width: number, plotHeight: number): void {
    // 纯纵向拖动不改时间位置，避免结束时触发一次无意义的定位。
    if (offsetX !== 0) {
      this.previewTimeline(shiftedTime(this.timelinePanStartSampleIndex, -offsetX, width,
        this.timelineVisibleSampleCount, this.timelineTotalSampleCount));
    }
    if (offsetY !== 0) {
      this.updatePitchPan(offsetY, plotHeight);
    }
  }

  private centerTimelineAt(x: number, width: number): void {
    this.previewTimeline(shiftedTime(this.timelinePosition(), x - width / 2, width - 2 * LABEL_GUTTER,
      this.timelineVisibleSampleCount, this.timelineTotalSampleCount));
    this.commitTimelineSeek();
  }

  /** 双击画布：缩放回到默认大小，录音末尾落在画布正中心；没有数据时用 C4 居中。 */
  private async resetTimelineToEnd(): Promise<void> {
    if (this.transportBusy || this.captureTransitioning) {
      return;
    }
    if (this.playbackActive) {
      await this.stopArchivePlayback(false);
      if (this.playbackArchiveId === LIVE_CAPTURE_PLAYBACK_ID) {
        this.playbackArchiveId = '';
        this.playbackPaused = false;
        this.playbackPositionMs = 0;
        this.playbackSampleIndex = 0;
      }
    }
    const hasData: boolean = this.timelineTotalSampleCount > 0;
    this.resetTimelineViewport();
    this.timelinePreviewSampleIndex = -1;
    this.timelineCursorSampleIndex = hasData ? this.timelineTotalSampleCount : 0;
    this.timelineFollowCursor = true;
    this.centerPitchAtDataEnd();
    this.scheduleTimelineDraw();
  }

  /** 纵向中心对准录音末尾的音高；没有可用音高时回到 C4。 */
  private centerPitchAtDataEnd(): void {
    const points: PitchPoint[] = this.timelinePitchPoints;
    let midi: number | undefined = undefined;
    if (this.timelineTotalSampleCount > 0 && points.length > 0) {
      const samples: PitchSample[] = toPitchSamples(points, this.timelineSampleRateHz,
        CAPTURE_FRAME_SAMPLE_COUNT, this.timelineTotalSampleCount);
      const atEnd: number | undefined = pitchAtTime(samples, this.timelineTotalSampleCount / this.timelineSampleRateHz);
      if (atEnd !== undefined && Number.isFinite(atEnd)) {
        midi = atEnd;
      } else {
        const lastHz: number = points[points.length - 1].hz;
        if (Number.isFinite(lastHz) && lastHz > 0) {
          midi = 69 + 12 * Math.log2(lastHz / 440);
        }
      }
    }
    this.chartPitchCenter = midi === undefined ? 60 : midi;
    this.clampPitchWindow();
  }

  private cancelTimelineSeek(): void {
    this.timelinePreviewSampleIndex = -1;
    this.scheduleTimelineDraw();
  }

  private async commitTimelineSeek(): Promise<void> {
    if (this.timelinePreviewSampleIndex < 0 || this.transportBusy) {
      return;
    }
    const sample: number = this.timelinePreviewSampleIndex;
    const positionMs: number = sample * 1000 / this.timelineSampleRateHz;
    const item = this.selectedArchiveId.length > 0 ?
      this.archiveItems.find((entry: ArchiveIndexRecord): boolean => entry.id === this.selectedArchiveId) :
      this.pendingCapture ?? this.savedRecording;
    if (this.capturing || item === undefined || this.savingArchive) {
      this.timelineCursorSampleIndex = sample;
      this.timelineFollowCursor = sample >= this.timelineTotalSampleCount - CAPTURE_FRAME_SAMPLE_COUNT;
      this.cancelTimelineSeek();
      return;
    }
    this.transportBusy = true;
    try {
      const resume: boolean = this.playbackArchiveId === item.id && this.playbackActive && !this.playbackPaused;
      if (this.playbackActive) {
        await this.stopArchivePlayback(false);
      }
      if (this.timelineArchiveId !== item.id && !await this.loadArchiveTimeline(item, true)) {
        return;
      }
      this.previewArchiveSeek(item, positionMs);
      if (resume && sample < item.sampleCount) {
        await this.toggleArchivePlayback(item);
      }
    } finally {
      this.transportBusy = false;
      this.cancelTimelineSeek();
    }
  }

  private updateTimelinePinch(scale: number): void {
    const seconds: number = windowSeconds(this.timelinePinchStartSeconds, scale);
    this.timelineVisibleSampleCount = Math.round(seconds * this.timelineSampleRateHz);
    // 同时按比例缩放音高轴，双指放大后行距变大，可见音域变窄。
    this.chartPitchSpan = this.pitchPinchStartSpan / Math.max(0.05, scale);
    this.clampPitchWindow();
    this.scheduleTimelineDraw();
  }

  private scheduleTimelineDraw(): void {
    if (this.timelineDrawScheduled) {
      return;
    }
    this.timelineDrawScheduled = true;
    setTimeout((): void => {
      this.timelineDrawScheduled = false;
      this.drawTimeline();
      this.drawWaveform();
      this.drawArchiveWaveform();
    }, 16);
  }

  private drawWaveform(): void {
    const context: CanvasRenderingContext2D = this.waveformContext;
    const width: number = context.width;
    const height: number = context.height;
    if (width <= 0 || height <= 0) {
      return;
    }
    context.clearRect(0, 0, width, height);
    const centerY: number = height * 0.5;
    context.strokeStyle = '#307B879A';
    context.lineWidth = 1;
    context.beginPath();
    context.moveTo(0, centerY);
    context.lineTo(width, centerY);
    context.stroke();

    const visibleSamples: number = Math.max(1, Math.round(this.timelineVisibleSampleCount));
    const samplesPerPixel: number = visibleSamples / width;
    const startSampleIndex: number = this.timelineRenderStartSample();
    const endSampleIndex: number = startSampleIndex + visibleSamples;
    const buckets: TimelineWaveformBucket[] = clipWaveformBuckets(
      this.timelineWaveformBuckets, Math.max(0, startSampleIndex), Math.max(0, endSampleIndex));
    const scale: number = height * 0.42 / 32768;
    context.lineWidth = 2.2;
    context.lineCap = 'round';
    for (let index: number = 0; index < buckets.length; index++) {
      const bucket: TimelineWaveformBucket = buckets[index];
      const x: number = (bucket.firstSampleIndex - startSampleIndex) / samplesPerPixel;
      if (x < 0 || x > width) {
        continue;
      }
      context.strokeStyle = bucket.firstSampleIndex <= this.timelinePosition() ? '#0A84FF' : '#608E8E93';
      context.beginPath();
      context.moveTo(x, centerY - bucket.maxAmplitude * scale);
      context.lineTo(x, centerY - bucket.minAmplitude * scale);
      context.stroke();
    }

    const cursorX: number = (this.timelinePosition() - startSampleIndex) / samplesPerPixel;
    context.strokeStyle = '#B01D1D1F';
    context.fillStyle = '#1D1D1F';
    context.lineWidth = 1.2;
    context.beginPath();
    context.moveTo(cursorX, 5);
    context.lineTo(cursorX, height - 5);
    context.stroke();
    context.beginPath();
    context.arc(cursorX, 7, 3, 0, Math.PI * 2);
    context.fill();
  }

  private drawArchiveWaveform(): void {
    const context: CanvasRenderingContext2D = this.archiveWaveformContext;
    const width: number = context.width;
    const height: number = context.height;
    if (width <= 0 || height <= 0) {
      return;
    }
    context.clearRect(0, 0, width, height);
    const centerY: number = height * 0.5;
    context.strokeStyle = '#307B879A';
    context.lineWidth = 1;
    context.beginPath();
    context.moveTo(0, centerY);
    context.lineTo(width, centerY);
    context.stroke();
    const buckets: TimelineWaveformBucket[] = this.timelineWaveformBuckets;
    if (buckets.length > 0) {
      const renderedCount: number = Math.min(buckets.length, Math.max(24, Math.floor(width / 3)));
      const sourceStep: number = buckets.length / renderedCount;
      const stepX: number = width / renderedCount;
      const scale: number = height * 0.42 / 32768;
      const cursorRatio: number = this.timelineTotalSampleCount <= 0 ? 0 :
        this.timelinePosition() / this.timelineTotalSampleCount;
      context.lineWidth = Math.max(1.4, stepX * 0.5);
      for (let index: number = 0; index < renderedCount; index++) {
        const sourceIndex: number = Math.min(buckets.length - 1, Math.floor(index * sourceStep));
        const bucket: TimelineWaveformBucket = buckets[sourceIndex];
        const x: number = index * stepX + stepX * 0.5;
        context.strokeStyle = x / width <= cursorRatio ? '#0A84FF' : '#608E8E93';
        context.beginPath();
        context.moveTo(x, centerY - bucket.maxAmplitude * scale);
        context.lineTo(x, centerY - bucket.minAmplitude * scale);
        context.stroke();
      }
    }
    if (this.timelineTotalSampleCount > 0) {
      const cursorX: number = Math.min(width, Math.max(0,
        this.timelinePosition() / this.timelineTotalSampleCount * width));
      context.strokeStyle = '#1D1D1F';
      context.lineWidth = 1.2;
      context.beginPath();
      context.moveTo(cursorX, 5);
      context.lineTo(cursorX, height - 5);
      context.stroke();
    }
  }

  private drawTimeline(): void {
    const context: CanvasRenderingContext2D = this.selectedArchiveId.length > 0 ?
      this.archivePitchContext : this.timelineContext;
    const rate: number = this.timelineSampleRateHz;
    // 录音时进度钉在最新写入位置（右端），避免总时长增长把滑块推回去；仅拖动预览时跟随手指。
    const positionSample: number = this.timelineViewSample();
    this.chartPositionMs = positionSample * 1000 / rate;
    this.chartDurationMs = this.timelineTotalSampleCount * 1000 / rate;
    if (context.width <= 0 || context.height <= 0) {
      return;
    }
    const span: number = this.timelineVisibleSampleCount / rate;
    const center: number = this.timelineTotalSampleCount > 0 ? positionSample / rate : span / 2;
    const start: number = this.timelineRenderStartSample();
    // Include neighbouring frames so edge interpolation and held notes survive a pan.
    const margin: number = Math.ceil(rate * 0.5);
    const visible: PitchPoint[] = this.userSettings.showLivePitch ? clipPitchPoints(this.timelinePitchPoints,
      Math.max(0, start - margin), start + this.timelineVisibleSampleCount + margin) : [];
    const samples: PitchSample[] = toPitchSamples(visible, rate, CAPTURE_FRAME_SAMPLE_COUNT,
      this.timelineTotalSampleCount);
    // 录音时让当前音高始终落在视窗中心，十字定位线的焦点稳定在中间。
    this.followLivePitch(samples, center);
    const chart = new PitchChart(context, center, span, this.chartPitchCenter, this.chartPitchSpan,
      this.darkTheme);
    const midi = chart.draw(samples);
    this.pitchHz = midi === undefined ? 0 : 440 * Math.pow(2, (midi - 69) / 12);
    this.noteName = midi === undefined ? '--' : midiToScientificNoteName(Math.round(midi)) ?? '--';
  }

  private defaultArchiveTitle(): string {
    const value: Date = new Date();
    const pad = (part: number): string => part < 10 ? '0' + part.toString() : part.toString();
    return '录音 ' + value.getFullYear().toString() + '-' + pad(value.getMonth() + 1) + '-' +
      pad(value.getDate()) + ' ' + pad(value.getHours()) + ':' + pad(value.getMinutes()) + ':' +
      pad(value.getSeconds());
  }

  private showTopNotice(message: string): void {
    try {
      const uiContext = this.getUIContext();
      uiContext.getPromptAction().showToast({
        message: message,
        alignment: Alignment.Top,
        offset: { dx: 0, dy: uiContext.vp2px(12) },
        duration: message.length > 15 ? 3000 : 2000
      });
    } catch (_error) {
      console.warn('无法在当前窗口显示提示');
    }
  }

  private setPendingCapture(capture: FinalizedCaptureSession): void {
    this.savedRecording = undefined;
    this.pendingCapture = new WorkingRecording(capture, this.defaultArchiveTitle());
    this.elapsedMs = capture.wav.durationMs;
  }

  private async controlRecording(rewind: boolean): Promise<void> {
    const item = this.pendingCapture ?? this.savedRecording;
    if (this.transportBusy || this.savingArchive || this.captureTransitioning) {
      return;
    }
    if (item === undefined) {
      // 录音暂停中：回放已录制的半成品。
      if (this.capturing && this.capturePaused) {
        this.transportBusy = true;
        try {
          await this.controlLiveRecording(rewind);
        } finally {
          this.transportBusy = false;
        }
      }
      return;
    }
    this.transportBusy = true;
    try {
      this.timelineFollowCursor = true;
      if (rewind) {
        await this.stopArchivePlayback(false);
        if (await this.loadArchiveTimeline(item, true)) {
          this.previewArchiveSeek(item, 0);
        }
      } else {
        await this.toggleArchivePlayback(item);
        if (this.route !== AppRoute.WORKBENCH) {
          await this.stopArchivePlayback(false);
        }
      }
    } finally {
      this.transportBusy = false;
    }
  }

  /** 录音暂停中回放已录部分：回到开头定位游标，播放则从当前游标继续。 */
  private async controlLiveRecording(rewind: boolean): Promise<void> {
    if (rewind) {
      if (this.isLivePlayback()) {
        await this.stopArchivePlayback(false);
      }
      this.timelineFollowCursor = true;
      this.timelinePreviewSampleIndex = 0;
      this.playbackArchiveId = LIVE_CAPTURE_PLAYBACK_ID;
      this.playbackPositionMs = 0;
      this.playbackDurationMs = this.timelineTotalSampleCount * 1000 / this.timelineSampleRateHz;
      this.playbackSampleIndex = 0;
      this.timelineCursorSampleIndex = 0;
      this.scheduleTimelineDraw();
      return;
    }
    if (this.isLivePlayback() && !this.playbackPaused) {
      // 正在播放：再点一次是暂停。
      if (this.archiveController === undefined) {
        return;
      }
      const toggled = await this.archiveController.pausePlayback();
      if (!toggled.ok) {
        this.showTopNotice(this.errorText(toggled.error));
        return;
      }
      this.playbackPaused = true;
      return;
    }
    if (this.isLivePlayback()) {
      // 已暂停：释放当前回放，按最新游标重新起播。
      await this.stopArchivePlayback(false);
    }
    if (this.controller === undefined || this.archiveController === undefined) {
      return;
    }
    if (this.playbackActive) {
      await this.stopArchivePlayback(false);
    }
    const snapshot = this.controller.snapshotWorkingWav();
    if (!snapshot.ok || snapshot.value === undefined) {
      this.showTopNotice(this.errorText(snapshot.error));
      return;
    }
    const wav = snapshot.value;
    if (wav.sampleCount <= 0) {
      this.showTopNotice('还没有可回放的录音内容');
      return;
    }
    // 从当前游标位置起播（拖动/回放后停在时间轴上的位置），游标在末尾或越界时从头开始。
    let startSample: number = this.timelinePreviewSampleIndex >= 0 ?
      this.timelinePreviewSampleIndex : this.timelineCursorSampleIndex;
    if (!Number.isFinite(startSample) || startSample < 0 || startSample >= wav.sampleCount) {
      startSample = 0;
    }
    this.playbackArchiveId = LIVE_CAPTURE_PLAYBACK_ID;
    this.playbackSampleIndex = startSample;
    this.playbackDurationMs = wav.durationMs;
    this.timelinePreviewSampleIndex = -1;
    this.timelineCursorSampleIndex = startSample;
    const listener: PlaybackListener = new ArchivePlaybackListener(
      (progress: PlaybackProgress): void => {
        if (this.playbackArchiveId !== LIVE_CAPTURE_PLAYBACK_ID ||
          !this.playbackActive || (this.playbackToken !== 0 && progress.token !== this.playbackToken)) {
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
        if (this.playbackArchiveId === LIVE_CAPTURE_PLAYBACK_ID && this.playbackToken === token) {
          this.playbackActive = false;
          this.playbackPaused = false;
          this.timelineCursorSampleIndex = wav.sampleCount;
          this.playbackSampleIndex = wav.sampleCount;
          this.scheduleTimelineDraw();
        }
      },
      (error: AppError): void => {
        if (this.playbackArchiveId === LIVE_CAPTURE_PLAYBACK_ID) {
          this.playbackActive = false;
          this.playbackPaused = false;
          this.showTopNotice(this.errorText(error));
        }
      }
    );
    this.playbackToken = 0;
    const result = await this.archiveController.startFilePlayback(wav.filePath, startSample, listener);
    if (!result.ok || result.value === undefined) {
      this.showTopNotice(this.errorText(result.error));
      this.playbackActive = false;
      return;
    }
    this.playbackToken = result.value.token;
    this.playbackDurationMs = result.value.durationMs;
    this.playbackActive = true;
    this.playbackPaused = false;
    this.scheduleTimelineDraw();
  }

  private exportCurrentRecording(): void {
    const item = this.pendingCapture ?? this.savedRecording;
    if (item !== undefined && !this.savingArchive) {
      this.exportArchive(item);
    }
  }

  /**
   * 清空当前音频数据：保存成功后调用，工作台回到“没有录音”的空状态，
   * 画布上的轨迹、波形、游标和播放进度一并复位（无数据时 C4 居中）。
   */
  private async clearCurrentRecordingData(): Promise<void> {
    await this.stopArchivePlayback(true);
    this.pendingCapture = undefined;
    this.savedRecording = undefined;
    this.timelineArchiveId = '';
    this.timelineArchiveTitle = '';
    this.archiveTimelineNotice = '';
    this.timelinePitchPoints = [];
    this.timelineWaveformBuckets = [];
    this.timelineTotalSampleCount = 0;
    this.timelineCursorSampleIndex = 0;
    this.timelinePreviewSampleIndex = -1;
    this.timelineSampleRateHz = 22050;
    this.playbackArchiveId = '';
    this.playbackSampleIndex = 0;
    this.playbackPositionMs = 0;
    this.playbackDurationMs = 0;
    this.playbackActive = false;
    this.playbackPaused = false;
    this.chartPositionMs = 0;
    this.chartDurationMs = 0;
    this.elapsedMs = 0;
    this.frameCount = 0;
    this.pitchHz = 0;
    this.noteName = '--';
    this.resetTimelineViewport();
  }

  private async saveCurrentCapture(): Promise<void> {
    if (this.pendingCapture === undefined || this.archiveController === undefined || this.savingArchive) {
      return;
    }
    this.savingArchive = true;
    const working = this.pendingCapture;
    const capture = working.capture;
    await this.stopArchivePlayback(false);
    const result = await this.archiveController.saveRecording(
      capture.wav, capture.sidecars, working.title, capture.pitchComplete);
    this.savingArchive = false;
    if (!result.ok || result.value === undefined) {
      this.showTopNotice(this.errorText(result.error));
      return;
    }
    const cleanup = this.controller === undefined ? undefined : this.controller.cleanupCapture(capture);
    // 入库成功后清空工作台的当前音频数据，画面回到空状态，等待下一次录音。
    await this.clearCurrentRecordingData();
    this.captureStatus = '已保存到存档';
    const notice: string = cleanup !== undefined && !cleanup.ok ?
      '录音已保存，但工作副本清理失败；下次启动将继续尝试恢复。' : this.captureStatus;
    this.showTopNotice(notice);
    this.activateNextRecoveredCapture();
    await this.refreshArchives();
  }

  private onRecordButton(): void {
    if (this.capturing) {
      this.toggleCapturePause();
    } else if (this.pendingCapture === undefined) {
      this.startCapture();
    } else {
      this.getUIContext().showAlertDialog({
        title: '当前录音尚未保存',
        message: '放弃后将删除当前录音。要保留它，请取消并点击右侧的保存按钮。',
        primaryButton: { value: '取消', action: (): void => {} },
        secondaryButton: {
          value: this.recoveredCaptureQueue.length > 0 ? '放弃并查看下一段' : '放弃并重新录音',
          fontColor: $r('app.color.record_color'),
          action: (): void => { this.discardAndRecord(); }
        }
      });
    }
  }

  private async discardAndRecord(): Promise<void> {
    const capture = this.pendingCapture?.capture;
    if (capture === undefined || this.controller === undefined || this.savingArchive ||
      this.transportBusy || this.exportingArchiveId.length > 0) {
      return;
    }
    this.transportBusy = true;
    await this.stopArchivePlayback(true);
    const cleanup = this.controller.cleanupCapture(capture);
    this.transportBusy = false;
    if (!cleanup.ok) {
      this.showTopNotice(this.errorText(cleanup.error));
      return;
    }
    this.pendingCapture = undefined;
    this.elapsedMs = 0;
    this.activateNextRecoveredCapture();
    if (this.pendingCapture === undefined && this.route === AppRoute.WORKBENCH) {
      await this.startCapture();
    }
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
      this.showTopNotice(this.errorText(result.error));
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
    this.showTopNotice(notice);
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
      this.showTopNotice(this.errorText(made.error));
      return;
    }
    const selection: ScoreSelection | undefined = this.currentEditorSelection();
    const insertIndex: number = selection === undefined ? this.editorScore.events.length : selection.endIndex + 1;
    const result = insertEvents(this.editorScore, insertIndex, [made.value]);
    if (!result.ok || result.value === undefined) {
      this.showTopNotice(this.errorText(result.error));
      return;
    }
    this.applyEditorMutation(result.value, degree === 0 ? '已插入休止符' : '已插入简谱 ' + degree.toString());
    this.editorSelectionStart = insertIndex;
    this.editorSelectionEnd = insertIndex;
  }

  private copyEditorSelection(): void {
    const selection: ScoreSelection | undefined = this.currentEditorSelection();
    if (selection === undefined) {
      this.showTopNotice('请先选择要复制的音符');
      return;
    }
    this.editorClipboard = [];
    for (let index: number = selection.startIndex; index <= selection.endIndex; index++) {
      this.editorClipboard.push(cloneScoreEvent(this.editorScore.events[index]));
    }
    this.showTopNotice('已复制 ' + this.editorClipboard.length.toString() + ' 个事件');
  }

  private pasteEditorClipboard(): void {
    if (this.editorClipboard.length === 0) {
      this.showTopNotice('剪贴板为空');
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
      this.showTopNotice(this.errorText(result.error));
      return;
    }
    this.applyEditorMutation(result.value, '已粘贴 ' + events.length.toString() + ' 个事件');
    this.editorSelectionStart = insertIndex;
    this.editorSelectionEnd = insertIndex + events.length - 1;
  }

  private deleteEditorSelection(): void {
    const selection: ScoreSelection | undefined = this.currentEditorSelection();
    if (selection === undefined) {
      this.showTopNotice('请先选择要删除的音符');
      return;
    }
    const result = replaceSelection(this.editorScore, selection, []);
    if (!result.ok || result.value === undefined) {
      this.showTopNotice(this.errorText(result.error));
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
      this.showTopNotice('没有可撤销的操作');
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
    this.showTopNotice('已撤销上一步');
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
        this.showTopNotice('换调后有音符超出 A0–C8，已取消');
        return;
      }
      event.pitchSemitone = pitch;
    }
    this.applyEditorMutation(next, '调号已更新为 1=' + key);
  }

  private updateEditorSelectionPitch(octaveDelta: number, accidental?: number): void {
    const selection: ScoreSelection | undefined = this.currentEditorSelection();
    if (selection === undefined) {
      this.showTopNotice('请先选择音符');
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
        this.showTopNotice('修改后音高超出 A0–C8，已取消');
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
      this.showTopNotice('插入时值已设为 ' + durationBeats.toString() + ' 拍');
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
      this.showTopNotice('请先选择音符');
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
      this.showTopNotice('连线需单选一个非首音符，并与前一音符同音高');
      return;
    }
    const index: number = selection.startIndex;
    const next: Score = cloneScore(this.editorScore);
    const event: ScoreEvent = next.events[index];
    if (event.kind !== ScoreEventKind.NOTE || next.events[index - 1].kind !== ScoreEventKind.NOTE ||
      next.events[index - 1].pitchSemitone !== event.pitchSemitone) {
      this.showTopNotice('连线两端必须是相邻同音高音符');
      return;
    }
    event.tieFromPrevious = event.tieFromPrevious !== true;
    this.applyEditorMutation(next, event.tieFromPrevious === true ? '已添加连线' : '已移除连线');
  }

  private applyEditorTriplet(): void {
    const selection: ScoreSelection | undefined = this.currentEditorSelection();
    if (selection === undefined) {
      this.showTopNotice('请连续选择 3 个相同时值事件');
      return;
    }
    const result = applyTriplet(this.editorScore, selection, util.generateRandomUUID().toLowerCase());
    if (!result.ok || result.value === undefined) {
      this.showTopNotice(this.errorText(result.error));
      return;
    }
    this.applyEditorMutation(result.value, '已应用三连音');
  }

  private updateEditorGrace(delta: number, remove: boolean = false): void {
    const selection: ScoreSelection | undefined = this.currentEditorSelection();
    if (selection === undefined || selection.startIndex !== selection.endIndex) {
      this.showTopNotice('倚音一次只能设置一个主音符');
      return;
    }
    const next: Score = cloneScore(this.editorScore);
    const event: ScoreEvent = next.events[selection.startIndex];
    if (event.kind !== ScoreEventKind.NOTE || event.pitchSemitone === undefined) {
      this.showTopNotice('休止符不能设置倚音');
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

  private createNewEditorScore(notice: string = '已新建空白曲谱'): void {
    if (this.userScoreRepository === undefined) {
      return;
    }
    this.editorScore = this.userScoreRepository.create();
    this.editorSelectionStart = -1;
    this.editorSelectionEnd = -1;
    this.editorUndoStack.clear();
    this.editorDirty = false;
    this.showTopNotice(notice);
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
      this.showTopNotice(this.errorText(result.error));
      return;
    }
    this.editorScore = result.value;
    this.editorSelectionStart = result.value.events.length === 0 ? -1 : 0;
    this.editorSelectionEnd = this.editorSelectionStart;
    this.editorUndoStack.clear();
    this.editorDirty = false;
    this.editorDeleteConfirm = false;
    this.editorLeaveConfirm = false;
    this.showTopNotice('已打开：' + result.value.title);
  }

  private saveEditorScore(): boolean {
    if (this.userScoreRepository === undefined) {
      return false;
    }
    const normalized: Score = normalizeScoreTimeline(this.editorScore);
    const validation = validateUserScore(normalized, true);
    if (!validation.ok) {
      this.showTopNotice(this.errorText(validation.error));
      return false;
    }
    const result = this.userScoreRepository.save(normalized);
    if (!result.ok || result.value === undefined) {
      this.showTopNotice(this.errorText(result.error));
      return false;
    }
    this.editorScore = result.value;
    this.editorDirty = false;
    this.showTopNotice('曲谱已保存到应用数据目录');
    this.refreshUserScores();
    return true;
  }

  private saveEditorCopy(): void {
    if (this.userScoreRepository === undefined) {
      return;
    }
    const result = this.userScoreRepository.saveCopy(normalizeScoreTimeline(this.editorScore));
    if (!result.ok || result.value === undefined) {
      this.showTopNotice(this.errorText(result.error));
      return;
    }
    this.editorScore = result.value;
    this.editorDirty = false;
    this.editorUndoStack.clear();
    this.showTopNotice('已另存为：' + result.value.title);
    this.refreshUserScores();
  }

  private deleteEditorScore(): void {
    if (this.userScoreRepository === undefined) {
      return;
    }
    const result = this.userScoreRepository.delete(this.editorScore.id);
    if (!result.ok) {
      this.showTopNotice(this.errorText(result.error));
      return;
    }
    this.refreshUserScores();
    this.createNewEditorScore('自编曲已删除');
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
      this.showTopNotice(this.errorText(validation.error));
      return;
    }
    this.stopEditorPreview();
    this.practiceUserScore = cloneScore(score);
    this.practiceUserScoreTitle = score.title;
    this.practiceBpm = score.bpm;
    this.showTopNotice('已载入自编曲：' + score.title);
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
      this.showTopNotice(this.errorText(planned.error));
      return;
    }
    const listener: TrainingSchedulerListener = new TrainingUiListener(
      (_progress: TrainingProgress): void => {},
      (_sessionId: string): void => {
        this.editorPreviewActive = false;
        this.practiceSessionId = '';
        this.showTopNotice('试听完成');
      },
      (error: AppError): void => {
        this.editorPreviewActive = false;
        this.practiceSessionId = '';
        this.showTopNotice(this.errorText(error));
      }
    );
    const started = await this.trainingScheduler.start(planned.value, listener);
    if (!started.ok || started.value === undefined) {
      this.showTopNotice(this.errorText(started.error));
      return;
    }
    this.practiceSessionId = started.value;
    this.editorPreviewActive = true;
    this.showTopNotice('正在试听');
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
    this.pianoLoadedCount = 0;
    const listener: PianoLoadListener = new PianoResourceLoadListener(
      (loadedCount: number): void => {
        this.pianoLoadedCount = loadedCount;
      }
    );
    const result = await this.pianoEngine.initialize(listener);
    this.pianoLoading = false;
    if (!result.ok || result.value !== 88) {
      this.pianoReady = false;
      this.showTopNotice(this.errorText(result.error));
      return;
    }
    this.pianoLoadedCount = result.value;
    this.pianoReady = true;
  }

  private initializePracticeScores(context: common.UIAbilityContext): void {
    const result = loadBuiltInScores(context.resourceManager);
    if (!result.ok || result.value === undefined) {
      this.showTopNotice(this.errorText(result.error));
      return;
    }
    this.practiceScores = result.value;
    if (this.practiceScores.length > 0) {
      this.practiceSelectedIndex = 0;
      this.practiceBpm = this.practiceScores[0].defaultBpm;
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
    this.showTopNotice('已选择：' + this.practiceScores[index].title);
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
      this.showTopNotice(this.errorText(planned.error));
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
          this.showTopNotice('本轮跟练已完成');
          this.schedulePracticeDraw();
        }
      },
      (error: AppError): void => {
        this.practiceActive = false;
        this.practiceSessionId = '';
        this.practiceTargetText = '--';
        this.showTopNotice(this.errorText(error));
        this.schedulePracticeDraw();
      }
    );
    const started = await this.trainingScheduler.start(planned.value, listener);
    if (!started.ok || started.value === undefined) {
      this.currentPracticePlan = undefined;
      this.showTopNotice(this.errorText(started.error));
      return;
    }
    this.practiceSessionId = started.value;
    this.practiceActive = true;
    this.showTopNotice('跟练进行中');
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
        this.showTopNotice(this.errorText(stopped.error));
      } else if (showNotice && (this.practiceActive || this.practicePositionMs > 0)) {
        this.showTopNotice('跟练已停止');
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
      context.font = '12vp sans-serif';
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
    context.font = '10vp sans-serif';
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

  private chartColors(): ChartPalette {
    return chartPalette(this.darkTheme);
  }

  private resolvedDarkTheme(mode: ThemeMode, fallback: boolean): boolean {
    if (mode === ThemeMode.DARK) {
      return true;
    }
    if (mode === ThemeMode.LIGHT) {
      return false;
    }
    if (this.hostContext === undefined) {
      return fallback;
    }
    return this.hostContext.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
  }

  /** Applies a user-chosen theme: system follows the device, otherwise the app is pinned. */
  private applyThemeMode(mode: ThemeMode): void {
    const target: ConfigurationConstant.ColorMode = mode === ThemeMode.DARK ?
      ConfigurationConstant.ColorMode.COLOR_MODE_DARK :
      mode === ThemeMode.LIGHT ? ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT :
      ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET;
    if (target !== this.requestedColorMode && this.hostContext !== undefined) {
      this.requestedColorMode = target;
      try {
        this.hostContext.getApplicationContext().setColorMode(target);
      } catch (_error) {
        console.warn('无法应用颜色模式');
      }
    }
    this.darkTheme = this.resolvedDarkTheme(mode, this.darkTheme);
    this.scheduleTimelineDraw();
  }

  private refreshTheme(colorMode: string): void {
    const dark: boolean = this.userSettings.themeMode === ThemeMode.DARK ? true :
      this.userSettings.themeMode === ThemeMode.LIGHT ? false :
      colorMode === 'dark';
    if (dark !== this.darkTheme) {
      this.darkTheme = dark;
    }
    this.scheduleTimelineDraw();
  }

  private async initializeSettings(): Promise<void> {
    if (this.settingsRepository === undefined || this.settingsLoading) {
      return;
    }
    this.settingsLoading = true;
    const result = await this.settingsRepository.read();
    this.settingsLoading = false;
    if (!result.ok || result.value === undefined) {
      this.showTopNotice(this.errorText(result.error));
      return;
    }
    this.userSettings = cloneUserSettings(result.value);
    if (this.controller !== undefined) {
      this.controller.setReceiveThreshold(this.userSettings.receiveThreshold);
    }
    this.applyThemeMode(this.userSettings.themeMode);
    this.scheduleTimelineDraw();
  }

  private applyUserSettings(settings: UserSettings, notifySaved: boolean = true): void {
    this.userSettings = cloneUserSettings(settings);
    if (this.controller !== undefined) {
      this.controller.setReceiveThreshold(settings.receiveThreshold);
    }
    this.applyThemeMode(settings.themeMode);
    this.notifySettingsSaved = notifySaved;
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
        this.showTopNotice('当前设置已生效，但写入失败：' + this.errorText(result.error));
      } else if (!this.settingsWriteQueued && this.notifySettingsSaved) {
        this.showTopNotice('设置已保存');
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
    this.applyUserSettings(settings);
  }

  private updateReceiveThreshold(value: number, notifySaved: boolean): void {
    const settings: UserSettings = cloneUserSettings(this.userSettings);
    settings.receiveThreshold = Math.max(0, Math.min(100, Math.round(value)));
    this.applyUserSettings(settings, notifySaved);
  }

  private updateSelectedKey(value: string): void {
    const settings: UserSettings = cloneUserSettings(this.userSettings);
    settings.selectedKey = value;
    this.applyUserSettings(settings);
  }

  private updateThemeMode(value: ThemeMode): void {
    if (this.userSettings.themeMode === value) {
      return;
    }
    const settings: UserSettings = cloneUserSettings(this.userSettings);
    settings.themeMode = value;
    this.applyUserSettings(settings);
  }

  private async restoreDefaultSettings(): Promise<void> {
    if (this.settingsRepository === undefined) {
      return;
    }
    const result = await this.settingsRepository.restoreDefaults();
    this.restoreSettingsConfirm = false;
    if (!result.ok || result.value === undefined) {
      this.showTopNotice(this.errorText(result.error));
      return;
    }
    this.userSettings = cloneUserSettings(result.value);
    if (this.controller !== undefined) {
      this.controller.setReceiveThreshold(this.userSettings.receiveThreshold);
    }
    this.applyThemeMode(this.userSettings.themeMode);
    this.showTopNotice('已恢复并保存默认设置');
    this.scheduleTimelineDraw();
  }

  private async pressPianoKey(midi: number): Promise<void> {
    if (this.pianoEngine === undefined || !this.pianoReady) {
      return;
    }
    const result = await this.pianoEngine.press(midi, this.pianoTranspose);
    if (!result.ok || result.value === undefined) {
      this.showTopNotice(this.errorText(result.error));
      return;
    }
    const handle: PianoStreamHandle = result.value;
    this.pianoLastNote = handle.noteName;
    this.pianoActiveStreams = this.pianoEngine.activeStreamCount();
  }

  private async releasePianoKey(midi: number): Promise<void> {
    if (this.pianoEngine === undefined) {
      return;
    }
    const result = await this.pianoEngine.releaseKey(midi);
    this.pianoActiveStreams = this.pianoEngine.activeStreamCount();
    if (!result.ok) {
      this.showTopNotice(this.errorText(result.error));
    }
  }

  private async stopPianoSounds(): Promise<void> {
    if (this.pianoEngine === undefined) {
      return;
    }
    const result = await this.pianoEngine.stopAll();
    this.pianoActiveStreams = 0;
    if (!result.ok) {
      this.showTopNotice(this.errorText(result.error));
    }
  }

  private changePianoTranspose(delta: number): void {
    const nextValue: number = this.pianoTranspose + delta;
    if (nextValue < -12 || nextValue > 12) {
      this.showTopNotice('移调范围为 -12 到 +12 半音');
      return;
    }
    this.stopPianoSounds();
    this.pianoTranspose = nextValue;
    this.showTopNotice(nextValue === 0 ? '已恢复原调' :
      '当前移调：' + (nextValue > 0 ? '+' : '') + nextValue.toString() + ' 半音');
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
    // 跟练与编辑入口已隐藏，遗留调用统一回落到工作台，避免切到没有 Tab 的路由。
    const target: AppRoute = (route === AppRoute.TRAINING || route === AppRoute.EDITOR) ?
      AppRoute.WORKBENCH : route;
    if (target !== AppRoute.WORKBENCH) {
      this.stopCapture();
    }
    if (target !== AppRoute.ARCHIVES || this.route === AppRoute.WORKBENCH) {
      this.stopArchivePlayback(false);
    }
    // 跟练、编辑页面已不再可达，离开任何页面时顺手收掉它们的播放状态。
    this.stopTrainingSession(false);
    this.stopPianoSounds();
    this.stopEditorPreview();
    this.route = target;
    if (target === AppRoute.WORKBENCH) {
      const recording = this.pendingCapture ?? this.savedRecording;
      if (recording !== undefined && this.timelineArchiveId !== recording.id) {
        this.loadArchiveTimeline(recording);
      } else if (recording === undefined && this.timelineArchiveId.length > 0) {
        this.stopArchivePlayback(true);
      }
      this.scheduleTimelineDraw();
    }
    this.selectedTabIndex = this.tabIndexForRoute(target);
    if (target === AppRoute.ARCHIVES) {
      this.refreshArchives();
    }
  }

  @Builder
  private trainingBody() {
    Scroll() {
      Column({ space: 14 }) {
      Row() {
        Column({ space: 3 }) {
          Text('88 键钢琴')
            .fontSize(30)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
          Text('A0–C8 · 钢琴音源 · 学习测试')
            .fontSize(12)
            .fontColor($r('app.color.text_secondary'))
        }
        .alignItems(HorizontalAlign.Start)
        Blank()
        Text(this.pianoLoadedCount.toString() + '/88')
          .fontSize(13)
          .fontColor(this.pianoReady ? '#1D7A46' : '#687386')
      }
      .width('100%')

      if (this.pendingCapture !== undefined) {
        Text('录音待保存，请到工作台处理')
          .fontSize(11)
          .fontColor('#B42318')
      }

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
            (this.capturing || (this.practiceActive && this.pendingCapture === undefined)))
          .backgroundColor(this.capturing ? '#B42318' : '#315EFB')
          .onClick(() => {
            if (this.capturing) {
              this.stopCapture('', true);
            } else {
              this.startCapture();
            }
          })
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
      .padding({ left: 16, right: 16, top: 20, bottom: BOTTOM_BAR_CONTENT_INSET })
    }
    .width('100%')
    .height('100%')
    .scrollable(ScrollDirection.Vertical)
    .scrollBar(BarState.Auto)
    .backgroundColor($r('app.color.page_background'))
  }

  @Builder
  private archivesBody() {
Column({ space: 12 }) {
      Row({ space: 12 }) {
        Column({ space: 6 }) {
          Text(this.archiveItems.length.toString() + ' 个录音')
            .fontSize(12)
            .fontColor($r('app.color.text_secondary'))
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Row({ space: 8 }) {
          Button('备份')
            .fontSize(12)
            .height(40)
            .padding({ left: 14, right: 14 })
            .backgroundColor($r('app.color.surface_background'))
            .fontColor($r('app.color.accent_color'))
            .border({ width: 1, color: $r('app.color.divider_color') })
            .borderRadius(13)
            .onClick(() => {
              this.backupSheetVisible = true;
            })
          Button({ type: ButtonType.Circle }) {
            Image($r('app.media.workbench_reset'))
              .width(18)
              .height(18)
              .fillColor($r('app.color.text_secondary'))
              .draggable(false)
          }
          .width(40)
          .height(40)
          .backgroundColor($r('app.color.surface_background'))
          .border({ width: 1, color: $r('app.color.divider_color') })
          .onClick(() => {
            this.refreshArchives();
          })
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // 概览
      Row({ space: 12 }) {
        Column() {
          Text('♪')
            .fontSize(21)
            .fontColor($r('app.color.accent_color'))
        }
        .width(42)
        .height(42)
        .backgroundColor($r('app.color.accent_soft'))
        .borderRadius(13)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)

        Column({ space: 4 }) {
          Text(this.archiveItems.length.toString() + ' 个存档')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
          Text('共 ' + this.formatArchiveDuration(this.archiveTotalDurationMs()) + ' · ' +
            this.formatFileSize(this.archiveTotalBytes()))
            .fontSize(10)
            .fontColor($r('app.color.text_secondary'))
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
      }
      .width('100%')
      .padding({ left: 15, right: 15, top: 13, bottom: 13 })
      .backgroundColor($r('app.color.surface_background'))
      .border({ width: 1, color: $r('app.color.divider_color') })
      .borderRadius(20)
      .shadow({ radius: 16, color: '#0E000000', offsetY: 6 })

      Search({ value: this.archiveSearchText, placeholder: '搜索存档标题' })
        .width('100%')
        .height(48)
        .backgroundColor($r('app.color.surface_background'))
        .placeholderColor($r('app.color.text_tertiary'))
        .placeholderFont({ size: 13 })
        .textFont({ size: 13 })
        .border({ width: 1, color: $r('app.color.divider_color') })
        .borderRadius(16)
        .onChange((value: string) => {
          this.archiveSearchText = value;
        })
        .onSubmit(() => {
          this.refreshArchives();
        })

      if (this.archiveLoading) {
        Column({ space: 8 }) {
          Text('正在读取存档…')
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'))
        }
        .width('100%')
        .padding({ top: 40, bottom: 40 })
        .alignItems(HorizontalAlign.Center)
      } else if (this.archiveItems.length === 0) {
        this.archiveEmptyState()
      } else {
        List({ space: 0 }) {
          ForEach(this.archiveListRows(), (row: ArchiveListRow) => {
            ListItem() {
              if (row.isHeader) {
                Row() {
                  Text(row.label)
                    .fontSize(12)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('app.color.text_primary'))
                  Blank()
                  Text(row.count.toString() + ' 个录音')
                    .fontSize(10)
                    .fontColor($r('app.color.text_tertiary'))
                }
                .width('100%')
                .padding({ left: 2, right: 2, top: 14, bottom: 8 })
              } else {
                this.archiveCard(row.item)
              }
            }
            // 卡片向左滑出抽屉式的操作面板；表头行不给操作。
            .swipeAction({
              end: {
                builder: () => {
                  if (!row.isHeader) {
                    this.archiveSwipeActions(row.item)
                  }
                }
              }
            })
          }, (row: ArchiveListRow) => row.key + '@' + this.archiveSwipeEpoch.toString())
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
        .alignListItem(ListItemAlign.Start)
      }
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16, top: 20, bottom: BOTTOM_BAR_CONTENT_INSET })
    .backgroundColor($r('app.color.page_background'))
    .bindSheet(this.backupSheetVisible, this.backupSheet(), {
      height: SheetSize.FIT_CONTENT,
      preferType: SheetType.BOTTOM,
      showClose: true,
      title: {
        title: '备份与恢复',
        subtitle: '完整备份可携带录音、波形、音高轨迹与自编曲'
      },
      onDisappear: (): void => {
        this.backupSheetVisible = false;
      }
    })
  }

  @Builder
  private archiveEmptyState() {
    Column({ space: 8 }) {
      Column() {
        Text('♪')
          .fontSize(26)
          .fontColor($r('app.color.text_tertiary'))
      }
      .width(58)
      .height(58)
      .backgroundColor($r('app.color.surface_secondary'))
      .borderRadius(19)
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)

      Text(this.archiveSearchText.trim().length > 0 ? '没有找到相关存档' : '暂无存档')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))
        .margin({ top: 7 })
      Text(this.archiveSearchText.trim().length > 0 ?
        '试试其他标题，或清空搜索查看全部录音。' :
        '完成一次录音并保存后，会在这里显示。')
        .fontSize(11)
        .lineHeight(18)
        .fontColor($r('app.color.text_secondary'))
        .textAlign(TextAlign.Center)
    }
    .width('100%')
    .padding({ left: 24, right: 24, top: 46, bottom: 46 })
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  private archiveCard(item: ArchiveIndexRecord) {
    Column() {
      // 标题行：标题 + 「时间 · 时长 · 采样率 · 大小」，点进详情。
      Row({ space: 11 }) {
        Column({ space: 4 }) {
          Text(item.title)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
          Text(this.archiveTimeLabel(item.createdAtEpochMs) + ' · ' +
            this.formatArchiveDuration(item.durationMs) + ' · ' +
            (item.sampleRateHz / 1000).toFixed(1) + ' kHz · ' +
            this.formatFileSize(item.audioByteLength))
            .fontSize(10)
            .fontColor($r('app.color.text_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        .onClick(() => {
          this.openArchiveDetail(item);
        })
      }
      .width('100%')

      // 播放按钮在左，波形铺满剩余宽度、柱体贴住卡片下沿（超出裁剪）。
      Row({ space: 12 }) {
        Button() {
          Image(this.playbackActive && this.playbackArchiveId === item.id && !this.playbackPaused ?
            $r('app.media.workbench_pause') : $r('app.media.workbench_play'))
            .width(15)
            .height(15)
            .fillColor(Color.White)
            .draggable(false)
        }
        .width(32)
        .height(32)
        .type(ButtonType.Circle)
        .backgroundColor($r('app.color.accent_color'))
        .enabled(this.archiveOperationId.length === 0 && !this.archiveTimelineLoading)
        .margin({ bottom: 10 })
        .onClick(() => {
          this.toggleArchivePlayback(item);
        })

        Row({ space: 2 }) {
          ForEach(this.archiveWaveHeights(item), (height: number, index: number) => {
            Text('')
              .width(3)
              .height(height)
              .borderRadius({ topLeft: 2, topRight: 2 })
              .backgroundColor(this.playbackArchiveId === item.id &&
                index / (ARCHIVE_WAVE_BARS - 1) <= this.archivePlayRatio(item) ?
                $r('app.color.accent_color') : $r('app.color.surface_tertiary'))
          }, (height: number, index: number) => item.id + ':' + index.toString())
        }
        .height(32)
        .alignItems(VerticalAlign.Bottom)
        .layoutWeight(1)
        .clip(true)
      }
      .width('100%')
      .alignItems(VerticalAlign.Bottom)
      .margin({ top: 10 })

      if (this.renamingArchiveId === item.id) {
        Row({ space: 7 }) {
          TextInput({ text: this.renameDraft, placeholder: '请输入存档标题' })
            .layoutWeight(1)
            .height(38)
            .fontSize(12)
            .backgroundColor($r('app.color.surface_secondary'))
            .border({ width: 1, color: $r('app.color.divider_color') })
            .borderRadius(11)
            .onChange((value: string) => {
              this.renameDraft = value;
            })
          Button(this.archiveOperationId === item.id ? '保存中' : '保存')
            .height(38)
            .fontSize(11)
            .padding({ left: 12, right: 12 })
            .enabled(this.archiveOperationId.length === 0)
            .backgroundColor($r('app.color.accent_soft'))
            .fontColor($r('app.color.accent_color'))
            .borderRadius(11)
            .onClick(() => {
              this.saveRename(item);
            })
          Button('取消')
            .height(38)
            .fontSize(11)
            .padding({ left: 12, right: 12 })
            .enabled(this.archiveOperationId.length === 0)
            .backgroundColor($r('app.color.surface_secondary'))
            .fontColor($r('app.color.text_secondary'))
            .borderRadius(11)
            .onClick(() => {
              this.cancelRename();
            })
        }
        .width('100%')
        .margin({ top: 12, bottom: 14 })
        .padding({ top: 12 })
        .border({ width: { top: 1 }, color: $r('app.color.divider_color') })
      }
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 12, bottom: 0 })
    .margin({ bottom: 10 })
    .clip(true)
    .backgroundColor($r('app.color.surface_background'))
    .border({
      width: 1,
      color: this.playbackArchiveId === item.id && this.playbackActive ?
        $r('app.color.accent_color') : $r('app.color.divider_color')
    })
    .borderRadius(20)
    .shadow({ radius: 14, color: '#0B000000', offsetY: 5 })
  }

  /** 左滑抽屉里的操作：重命名 / 导出 / 删除，圆形图标按钮，样式同刷新按钮。 */
  @Builder
  private archiveSwipeActions(item: ArchiveIndexRecord) {
    Row({ space: 8 }) {
      Button({ type: ButtonType.Circle }) {
        Image($r('app.media.workbench_rename'))
          .width(18)
          .height(18)
          .fillColor($r('app.color.text_secondary'))
          .draggable(false)
      }
      .width(40)
      .height(40)
      .backgroundColor($r('app.color.surface_background'))
      .border({ width: 1, color: $r('app.color.divider_color') })
      .onClick(() => {
        this.closeArchiveSwipe();
        this.beginRename(item);
      })

      Button({ type: ButtonType.Circle }) {
        Image($r('app.media.workbench_export'))
          .width(18)
          .height(18)
          .fillColor($r('app.color.accent_color'))
          .draggable(false)
      }
      .width(40)
      .height(40)
      .backgroundColor($r('app.color.surface_background'))
      .border({ width: 1, color: $r('app.color.divider_color') })
      .onClick(() => {
        this.closeArchiveSwipe();
        this.exportArchive(item);
      })

      Button({ type: ButtonType.Circle }) {
        Image($r('app.media.workbench_trash'))
          .width(18)
          .height(18)
          .fillColor($r('app.color.record_color'))
          .draggable(false)
      }
      .width(40)
      .height(40)
      .backgroundColor($r('app.color.record_soft'))
      .border({ width: 1, color: $r('app.color.divider_color') })
      .onClick(() => {
        this.closeArchiveSwipe();
        this.requestDelete(item);
      })
    }
    .height('100%')
    .padding({ left: 8, right: 8 })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private backupSheet() {
    Column({ space: 12 }) {
      if (this.backupProgress.length > 0) {
        Text(this.backupProgress)
          .fontSize(12)
          .fontColor($r('app.color.accent_color'))
          .width('100%')
          .textAlign(TextAlign.Center)
      }

      Text('备份文件由你主动选择保存或导入的位置；应用不会自动上传任何内容。')
        .fontSize(12)
        .fontColor($r('app.color.text_secondary'))
        .lineHeight(19)
        .width('100%')

      Column({ space: 5 }) {
        Button(this.backupBusy ? '处理中…' : '导出完整备份')
          .width('100%')
          .height(48)
          .fontSize(14)
          .enabled(!this.backupBusy)
          .backgroundColor($r('app.color.accent_color'))
          .borderRadius(15)
          .onClick(() => {
            this.exportFullBackup();
          })
        Text('生成一个可转移的完整备份文件')
          .fontSize(10)
          .fontColor($r('app.color.text_tertiary'))
          .width('100%')
          .textAlign(TextAlign.Center)
      }
      .width('100%')
      .padding(12)
      .backgroundColor($r('app.color.surface_secondary'))
      .borderRadius(17)

      Column({ space: 5 }) {
        Button(this.backupBusy ? '处理中…' : '导入完整备份')
          .width('100%')
          .height(48)
          .fontSize(14)
          .enabled(!this.backupBusy)
          .backgroundColor($r('app.color.success_color'))
          .borderRadius(15)
          .onClick(() => {
            this.importFullBackup();
          })
        Text('恢复存档与自编曲，不覆盖同名已有文件')
          .fontSize(10)
          .fontColor($r('app.color.text_tertiary'))
          .width('100%')
          .textAlign(TextAlign.Center)
      }
      .width('100%')
      .padding(12)
      .backgroundColor($r('app.color.surface_secondary'))
      .borderRadius(17)

      Row({ space: 10 }) {
        Column({ space: 3 }) {
          Text('同时恢复备份设置')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .width('100%')
          Text('关闭时只导入存档和自编曲')
            .fontSize(11)
            .fontColor($r('app.color.text_secondary'))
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
      .padding(14)
      .backgroundColor($r('app.color.surface_secondary'))
      .borderRadius(17)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 4, bottom: 24 })
  }

  @Builder
  private archiveDetailBody() {
    Scroll() {
      Column({ space: 12 }) {
        if (this.archiveTimelineLoading) {
          Row({ space: 9 }) {
            LoadingProgress()
              .width(20)
              .height(20)
              .color($r('app.color.accent_color'))
            Text('正在读取完整波形与音高轨迹…')
              .fontSize(12)
              .fontColor($r('app.color.text_secondary'))
          }
          .width('100%')
          .padding(14)
          .backgroundColor($r('app.color.surface_background'))
          .borderRadius(16)
        }

        ForEach(this.archiveItems.filter((item: ArchiveIndexRecord): boolean =>
          item.id === this.selectedArchiveId), (item: ArchiveIndexRecord) => {
          this.archiveDetailContent(item)
        }, (item: ArchiveIndexRecord) => item.id)

        if (!this.archiveLoading && !this.archiveItems.some((item: ArchiveIndexRecord): boolean =>
          item.id === this.selectedArchiveId)) {
          Column({ space: 8 }) {
            Text('该存档已不存在')
              .fontSize(18)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
            Text('它可能已被删除，请返回存档列表。')
              .fontSize(12)
              .fontColor($r('app.color.text_secondary'))
          }
          .width('100%')
          .padding(24)
          .backgroundColor($r('app.color.surface_background'))
          .borderRadius(20)
        }
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 10, bottom: 24 })
    }
    .width('100%')
    .height('100%')
    .scrollable(ScrollDirection.Vertical)
    .scrollBar(BarState.Auto)
    .backgroundColor($r('app.color.page_background'))
  }

@Builder
  private archiveDetailContent(item: ArchiveIndexRecord) {
    // 标题已由导航栏承载，这里只保留来源与时间信息。
    Text('原始录音 · ' + this.archiveTimeLabel(item.createdAtEpochMs) + ' · ' +
      this.formatArchiveDuration(item.durationMs))
      .fontSize(10)
      .fontColor($r('app.color.text_secondary'))
      .maxLines(1)
      .width('100%')

    // 声音波形 + 回放
    Column({ space: 10 }) {
      Row() {
        Text('声音波形')
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
        Blank()
        Text((item.sampleRateHz / 1000).toFixed(1) + ' kHz · ' +
          (item.channelCount > 1 ? '立体声' : '单声道') + ' · ' + item.bitDepth.toString() + ' bit')
          .fontSize(9)
          .fontColor($r('app.color.text_secondary'))
      }
      .width('100%')

      Canvas(this.archiveWaveformContext)
        .width('100%')
        .height(76)
        .onReady((): void => this.drawArchiveWaveform())
        .onAreaChange((): void => this.scheduleTimelineDraw())
        // 点击定位，横向拖动持续定位：播放中松手即从新位置继续播放。
        .onClick((event: ClickEvent) => {
          this.commitDetailSeek(item, this.detailSeekMsFromX(item, event.x));
        })
        .gesture(
          PanGesture({ direction: PanDirection.Horizontal, distance: 2 })
            .onActionStart((event: GestureEvent) => {
              if (event.fingerList.length === 0) {
                return;
              }
              this.previewDetailSeek(item, this.detailSeekMsFromX(item, event.fingerList[0].localX));
            })
            .onActionUpdate((event: GestureEvent) => {
              if (event.fingerList.length === 0) {
                return;
              }
              this.previewDetailSeek(item, this.detailSeekMsFromX(item, event.fingerList[0].localX));
            })
            .onActionEnd((event: GestureEvent) => {
              if (event.fingerList.length === 0) {
                return;
              }
              this.commitDetailSeek(item, this.detailSeekMsFromX(item, event.fingerList[0].localX));
            })
            .onActionCancel(() => {
              this.detailSeekMs = -1;
              this.cancelTimelineSeek();
            })
        )

      Row({ space: 10 }) {
        Button() {
          Image(this.playbackActive && this.playbackArchiveId === item.id && !this.playbackPaused ?
            $r('app.media.workbench_pause') : $r('app.media.workbench_play'))
            .width(16)
            .height(16)
            .fillColor(Color.White)
            .draggable(false)
        }
        .width(32)
        .height(32)
        .type(ButtonType.Circle)
        .backgroundColor($r('app.color.accent_color'))
        .enabled(!this.transportBusy && !this.archiveTimelineLoading && this.archiveOperationId.length === 0)
        .onClick(() => {
          this.toggleArchivePlayback(item);
        })

        Text(this.formatClock(this.detailPositionMs(item)))
          .fontSize(10)
          .fontColor($r('app.color.text_secondary'))

        Slider({
          value: this.detailPositionMs(item),
          min: 0,
          max: Math.max(1, item.durationMs),
          step: 1,
          style: SliderStyle.OutSet
        })
          .layoutWeight(1)
          .height(28)
          .trackThickness(3)
          .blockSize({ width: 12, height: 12 })
          .blockColor($r('app.color.surface_background'))
          .selectedColor($r('app.color.accent_color'))
          .trackColor($r('app.color.surface_secondary'))
          .enabled(!this.transportBusy && !this.archiveTimelineLoading)
          .onChange((value: number, mode: SliderChangeMode) => {
            if (mode === SliderChangeMode.Begin || mode === SliderChangeMode.Moving) {
              this.previewDetailSeek(item, value);
            } else if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
              this.commitDetailSeek(item, value);
            }
          })

        Text(this.formatClock(item.durationMs))
          .fontSize(10)
          .fontColor($r('app.color.text_secondary'))
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding({ left: 15, right: 15, top: 13, bottom: 13 })
    .backgroundColor($r('app.color.surface_background'))
    .border({ width: 1, color: $r('app.color.divider_color') })
    .borderRadius(22)
    .shadow({ radius: 16, color: '#0E000000', offsetY: 6 })

    // 音高轨迹
    Column({ space: 10 }) {
      Row() {
        Text('音高轨迹')
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
        Blank()
        Text(this.timelineArchiveId === item.id ?
          '完整 · ' + this.timelinePitchPoints.length.toString() + ' 个音高点' :
          (item.state === ArchiveState.INCOMPLETE ? '轨迹不完整' : '完整'))
          .fontSize(9)
          .fontColor($r('app.color.text_secondary'))
      }
      .width('100%')

      Column() {
        this.timelineCanvas(this.archivePitchContext)
      }
      .width('100%')
      .height(380)
      .backgroundColor($r('app.color.page_background'))
      .borderRadius(16)
      .clip(true)

      Row({ space: 5 }) {
        Text('')
          .width(5)
          .height(5)
          .borderRadius(3)
          .backgroundColor($r('app.color.success_color'))
        Text('实唱音高')
          .fontSize(9)
          .fontColor($r('app.color.text_secondary'))
        Blank()
        Text(this.formatArchiveDuration(item.durationMs))
          .fontSize(9)
          .fontColor($r('app.color.text_tertiary'))
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding(15)
    .backgroundColor($r('app.color.surface_background'))
    .border({ width: 1, color: $r('app.color.divider_color') })
    .borderRadius(22)
    .shadow({ radius: 16, color: '#0E000000', offsetY: 6 })

    // 原始数据
    Column({ space: 10 }) {
      Row() {
        Text('原始数据')
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
        Blank()
        Text('Archive Manifest')
          .fontSize(9)
          .fontColor($r('app.color.text_secondary'))
      }
      .width('100%')
      Row({ space: 8 }) {
        this.archiveDetailDataItem('来源', this.archiveSourceLabel(item.sourceMode))
        this.archiveDetailDataItem('时长', this.formatArchiveDuration(item.durationMs))
      }
      .width('100%')
      Row({ space: 8 }) {
        this.archiveDetailDataItem('采样率', (item.sampleRateHz / 1000).toFixed(1) + ' kHz')
        this.archiveDetailDataItem('音频大小', this.formatFileSize(item.audioByteLength))
      }
      .width('100%')
      Row({ space: 8 }) {
        this.archiveDetailDataItem('声道 / 位深', item.channelCount.toString() + ' / ' + item.bitDepth.toString())
        this.archiveDetailDataItem('创建时间', this.archiveDayLabel(item.createdAtEpochMs) + ' ' +
          this.archiveTimeLabel(item.createdAtEpochMs))
      }
      .width('100%')
    }
    .width('100%')
    .padding(15)
    .backgroundColor($r('app.color.surface_background'))
    .border({ width: 1, color: $r('app.color.divider_color') })
    .borderRadius(22)
  }

  @Builder
  private archiveDetailDataItem(label: string, value: string) {
    Column({ space: 5 }) {
      Text(label)
        .fontSize(9)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')
      Text(value)
        .fontSize(12)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
    }
    .layoutWeight(1)
    .padding(11)
    .alignItems(HorizontalAlign.Start)
    .backgroundColor($r('app.color.surface_secondary'))
    .borderRadius(12)
  }

  @Builder
  private drawFloatingInfo() {
    Row() {
      Circle()
        .width(4)
        .height(4)
        .fill(this.pitchHz > 0 ? '#34D778' : '#74808F')
        .alignSelf(ItemAlign.Start)
        .margin({ top: 3 })
      Text(this.noteName)
        .fontSize(this.noteName.length > 2 ? 17 : 21)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.darkTheme ? '#F4F7FB' : '#1D1D1F')
        .maxLines(1)
      Column({ space: 1 }) {
        Text(this.pitchHz > 0 ? this.pitchHz.toFixed(2) + ' Hz' : '-- Hz')
          .fontSize(9)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.darkTheme ? '#E0E7F0' : '#3A4450')
        Text(this.pitchHz > 0 ? (this.currentCents() >= 0 ? '+' : '') +
          this.currentCents().toString() + ' 音分' : '-- 音分')
          .fontSize(8)
          .fontWeight(FontWeight.Medium)
          .fontColor(PITCH_BLUE)
      }
      .alignItems(HorizontalAlign.End)
    }
    .justifyContent(FlexAlign.SpaceBetween)
    .width(96)
    .padding({ left: 6, right: 8 })
    .height(30)
    .backgroundColor(this.darkTheme ? '#B52F3945' : '#E6FFFFFF')
    .backdropBlur(10)
    .border({ width: 1, color: this.darkTheme ? '#18FFFFFF' : '#14000000' })
    .borderRadius(9)
    .hitTestBehavior(HitTestMode.None)
  }

  @Builder
  private timelineProgress() {
    Row({ space: 6 }) {
      Text(this.formatClock(this.chartPositionMs))
        .fontSize(12)
        .fontColor(this.darkTheme ? '#E2EAF4' : '#3A4450')
        .maxLines(1)
      Slider({
        value: this.chartPositionMs,
        min: 0,
        max: Math.max(1, this.chartDurationMs),
        step: 1
      })
        .layoutWeight(1)
        .trackThickness(4)
        .trackColor(this.chartColors().sliderTrack)
        .selectedColor(PITCH_BLUE)
        .blockColor(PITCH_BLUE)
        .blockSize({ width: 13, height: 13 })
        .onChange((value: number, mode: SliderChangeMode): void => {
          this.previewTimeline(value * this.timelineSampleRateHz / 1000);
          if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
            this.commitTimelineSeek();
          }
        })
      Text(this.formatClock(this.chartDurationMs))
        .fontSize(12)
        .fontColor(this.darkTheme ? '#A9B5C4' : '#5B6675')
        .maxLines(1)
    }
    .height(30)
    .width('100%')
  }

  @Builder
  private timelineCanvas(context: CanvasRenderingContext2D) {
    Column({ space: 6 }) {
      Stack({ alignContent: Alignment.TopEnd }) {
        Canvas(context)
          .width('100%')
          .height('100%')
          .gesture(
            GestureGroup(GestureMode.Exclusive,
              PinchGesture({ fingers: 2, distance: 3 })
                .onActionStart((): void => {
                  this.timelinePinchStartSeconds = this.timelineVisibleSampleCount / this.timelineSampleRateHz;
                  this.pitchPinchStartSpan = this.chartPitchSpan;
                })
                .onActionUpdate((event: GestureEvent): void => this.updateTimelinePinch(event.scale)),
              PanGesture({ fingers: 1, direction: PanDirection.All, distance: 3 })
                .onActionStart((): void => this.beginTimelinePan())
                .onActionUpdate((event: GestureEvent): void => {
                  this.updateTimelinePan(event.offsetX, event.offsetY, context.width - 2 * LABEL_GUTTER,
                    context.height - CHART_TOP_PADDING - CHART_BOTTOM_PADDING);
                })
                .onActionEnd((): void => { this.commitTimelineSeek(); })
                .onActionCancel((): void => this.cancelTimelineSeek()),
              // 双击：缩放回到默认大小并把游标带回录音末尾；单击：把该时刻移到画布中间。
              TapGesture({ count: 2, fingers: 1 })
                .onAction((): void => { this.resetTimelineToEnd(); }),
              TapGesture()
                .onAction((event: GestureEvent): void => {
                  if (event.fingerList.length > 0) {
                    this.centerTimelineAt(event.fingerList[0].localX, context.width);
                  }
                })
            )
          )
          .onReady((): void => this.drawTimeline())
          .onAreaChange((): void => this.scheduleTimelineDraw())
        // 浮动信息卡覆盖在图表上层，不参与布局，图表可用区域保持完整。
        if (this.userSettings.showLivePitch) {
          Column() {
            this.drawFloatingInfo()
          }
          .padding({ top: 2, right: 2 })
          .hitTestBehavior(HitTestMode.None)
        }
      }
      .width('100%')
      .layoutWeight(1)

      this.timelineProgress()
    }
    .alignItems(HorizontalAlign.End)
    .width('100%')
    .height('100%')
    .padding(16)
    .backgroundColor(this.chartColors().background)
    .borderRadius(24)
    .clip(true)
  }

  private hasRecording(): boolean {
    return this.pendingCapture !== undefined || this.savedRecording !== undefined;
  }

  /** 回到开头/播放：无录音时禁用，录音进行中禁用，暂停录音（有已录内容）时可用。 */
  private canPlaybackRecording(): boolean {
    if (this.capturing) {
      return this.capturePaused && this.timelineTotalSampleCount > 0;
    }
    return this.hasRecording();
  }

  private isPlayingRecording(): boolean {
    if (this.playbackArchiveId === LIVE_CAPTURE_PLAYBACK_ID) {
      return this.playbackActive && !this.playbackPaused;
    }
    return this.playbackActive && !this.playbackPaused &&
      this.playbackArchiveId === (this.pendingCapture ?? this.savedRecording)?.id;
  }

  @Builder
  private recordingAction(icon: Resource, label: string, available: () => boolean, action: () => void,
    playback: boolean = false) {
    Button({ type: ButtonType.Normal }) {
      Image(playback && this.isPlayingRecording() ? $r('app.media.workbench_pause') : icon)
        .width(20)
        .height(20)
        .fillColor(playback ? $r('app.color.accent_color') : $r('app.color.text_secondary'))
    }
    .width('47%')
    .constraintSize({ maxWidth: 44 })
    .height(48)
    .padding(0)
    .borderRadius(14)
    .backgroundColor(playback ? $r('app.color.accent_soft') : $r('app.color.surface_secondary'))
    .accessibilityText(playback && this.isPlayingRecording() ? '暂停' : label)
    .enabled(available() && !this.captureTransitioning && !this.savingArchive && !this.transportBusy)
    .onClick(action)
  }

  private recordButtonText(): string {
    if (this.savingArchive) {
      return '保存中…';
    }
    if (this.captureTransitioning) {
      return '处理中…';
    }
    if (this.capturing) {
      return this.capturePaused ? '继续录音' : '暂停录音';
    }
    // 已有录音但尚未保存/停止时，不能在语义上显示成"开始录音"。
    if (this.pendingCapture !== undefined) {
      return '开始新录音';
    }
    return '开始录音';
  }

  @Builder
  private recordingCard() {
    Row({ space: 8 }) {
      Row({ space: 4 }) {
        this.recordingAction($r('app.media.workbench_rewind'), '回到开始',
          (): boolean => this.canPlaybackRecording(), (): void => { this.controlRecording(true); })
        this.recordingAction($r('app.media.workbench_play'), '播放',
          (): boolean => this.canPlaybackRecording(), (): void => { this.controlRecording(false); }, true)
      }
      .layoutWeight(1)
      .justifyContent(FlexAlign.Start)

      Column({ space: 6 }) {
        Row({ space: 6 }) {
          Text('录音时长')
            .fontSize(8)
            .fontColor($r('app.color.text_secondary'))
          Text(this.formatClock(this.elapsedMs))
            .fontSize(13)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
        }
        Button({ type: ButtonType.Capsule }) {
          Row({ space: 7 }) {
            Image(this.capturing && !this.capturePaused ? $r('app.media.workbench_pause') : $r('app.media.workbench_mic'))
              .width(20)
              .height(20)
              .fillColor(Color.White)
            Text(this.recordButtonText())
              .fontSize(12)
              .fontWeight(FontWeight.Bold)
              .fontColor(Color.White)
              .maxLines(1)
          }
        }
        .width('100%')
        .height(50)
        .padding(0)
        .enabled(!this.captureTransitioning && !this.transportBusy && !this.savingArchive &&
          this.exportingArchiveId.length === 0)
        .backgroundColor(this.capturing && !this.capturePaused ? $r('app.color.record_color') : $r('app.color.accent_color'))
        .shadow({ radius: 18,
          color: this.capturing && !this.capturePaused ? $r('app.color.record_soft') : $r('app.color.accent_soft'),
          offsetY: 7 })
        .onClick((): void => { this.onRecordButton(); })
      }
      .width('36%')
      .constraintSize({ minWidth: 96, maxWidth: 124 })

      Row({ space: 4 }) {
        if (this.pendingCapture !== undefined && !this.savingArchive) {
          this.recordingAction($r('app.media.workbench_save'), '保存未存档录音',
            (): boolean => this.exportingArchiveId.length === 0,
            (): void => { this.saveCurrentCapture(); })
        } else {
          this.recordingAction($r('app.media.workbench_stop'), '停止录音并自动保存',
            (): boolean => this.capturing, (): void => { this.stopCapture('', true); })
        }
        this.recordingAction($r('app.media.workbench_export'), '导出音频',
          (): boolean => this.hasRecording() && this.exportingArchiveId.length === 0,
          (): void => { this.exportCurrentRecording(); })
      }
      .layoutWeight(1)
      .justifyContent(FlexAlign.End)
    }
    .width('100%')
    .alignItems(VerticalAlign.Bottom)
    .padding({ left: 14, right: 14, top: 12, bottom: 12 })
    .backgroundColor($r('app.color.surface_background'))
    .border({ width: 1, color: $r('app.color.divider_color') })
    .borderRadius(22)
    .shadow({ radius: 18, color: '#10000000', offsetY: 7 })
  }

  @Builder
  private workbenchBody() {
    Column({ space: 12 }) {
      if (this.userSettings.showWaveform) {
        Column() {
          Canvas(this.waveformContext)
            .width('100%')
            .height('100%')
            .gesture(
              PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 2 })
                .onActionStart((): void => {
                  this.beginTimelinePan();
                })
                .onActionUpdate((event: GestureEvent): void => {
                  this.updateTimelinePan(event.offsetX, 0, this.waveformContext.width, 0);
                })
                .onActionEnd((): void => { this.commitTimelineSeek(); })
                .onActionCancel((): void => this.cancelTimelineSeek())
            )
            .onReady((): void => this.drawWaveform())
            .onAreaChange((): void => this.scheduleTimelineDraw())
        }
        .width('100%')
        .height(76)
        .padding({ left: 7, right: 7, top: 6, bottom: 6 })
        .backgroundColor($r('app.color.surface_background'))
        .border({ width: 1, color: $r('app.color.divider_color') })
        .borderRadius(20)
        .shadow({ radius: 18, color: '#10000000', offsetY: 7 })
      }

      Column() {
        this.timelineCanvas(this.timelineContext)
      }
      .width('100%')
      .layoutWeight(1)

      this.recordingCard()
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16, top: 20, bottom: BOTTOM_BAR_CONTENT_INSET })
    .backgroundColor($r('app.color.page_background'))
  }

  @Builder
  private settingsSwitchRow(label: string, description: string, field: string, value: boolean) {
    Row({ space: 12 }) {
      Column({ space: 3 }) {
        Text(label)
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
          .width('100%')
        Text(description)
          .fontSize(12)
          .fontColor($r('app.color.text_secondary'))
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
    .padding(12)
    .backgroundColor($r('app.color.surface_background'))
    .border({ width: 1, color: $r('app.color.divider_color') })
    .borderRadius(14)
  }

  @Builder
  private editorBody() {
    Scroll() {
      Column({ space: 12 }) {
        Row() {
          Column({ space: 2 }) {
            Text('简谱编辑器')
              .fontSize(30)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.text_primary'))
            Text('JSON 曲谱 · 稳定事件 ID · 可直接试听与跟练')
              .fontSize(11)
              .fontColor($r('app.color.text_secondary'))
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
      .padding({ left: 16, right: 16, top: 20, bottom: BOTTOM_BAR_CONTENT_INSET })
    }
    .width('100%')
    .height('100%')
    .scrollable(ScrollDirection.Vertical)
    .scrollBar(BarState.Auto)
    .backgroundColor($r('app.color.page_background'))
  }

  @Builder
  private themeOption(mode: ThemeMode, label: string) {
    Button(label)
      .layoutWeight(1)
      .height(40)
      .fontSize(13)
      .fontWeight(this.userSettings.themeMode === mode ? FontWeight.Bold : FontWeight.Normal)
      .backgroundColor(this.userSettings.themeMode === mode ?
        $r('app.color.accent_color') : $r('app.color.surface_secondary'))
      .fontColor(this.userSettings.themeMode === mode ? Color.White : $r('app.color.text_primary'))
      .onClick((): void => {
        this.updateThemeMode(mode);
      })
  }

  @Builder
  private settingsBody() {
    Column({ space: 10 }) {
      Row() {
        Column({ space: 3 }) {
          Text('设置')
            .fontSize(30)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
          Text('显示与录音偏好')
            .fontSize(12)
            .fontColor($r('app.color.text_secondary'))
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
          Text('外观')
            .fontSize(13)
            .fontColor('#315EFB')
            .width('100%')
          Row({ space: 6 }) {
            this.themeOption(ThemeMode.LIGHT, '明亮')
            this.themeOption(ThemeMode.DARK, '黑暗')
            this.themeOption(ThemeMode.SYSTEM, '跟随系统')
          }
          .width('100%')
          .margin({ top: 2 })
          Text('轨迹图与界面配色随选项切换；跟随系统时会自动响应设备的深浅色设置。')
            .fontSize(12)
            .fontColor($r('app.color.text_secondary'))
            .width('100%')
            .margin({ top: 4, bottom: 4 })

          Text('显示')
            .fontSize(13)
            .fontColor('#315EFB')
            .width('100%')
            .margin({ top: 6 })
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
                this.updateReceiveThreshold(value, mode === SliderChangeMode.End);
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

          Button('使用与隐私说明')
            .width('100%')
            .backgroundColor('#EEF1F6')
            .fontColor('#273247')
            .margin({ top: 12 })
            .onClick(() => {
              this.pathStack.pushPathByName('about', null);
            })

          if (this.restoreSettingsConfirm) {
            Column({ space: 8 }) {
              Text('确认恢复全部默认设置？当前设置会被替换。')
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
        .padding({ bottom: BOTTOM_BAR_CONTENT_INSET })
      }
      .layoutWeight(1)
      .width('100%')
      .scrollable(ScrollDirection.Vertical)
      .scrollBar(BarState.Auto)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16, top: 20, bottom: 0 })
    .backgroundColor($r('app.color.page_background'))
  }

  @Builder
  private aboutBody() {
    Scroll() {
      Column({ space: 14 }) {
        Text('使用与隐私说明')
          .fontSize(24)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .width('100%')
        Text('本应用不要求账号，不包含会员、订阅、支付、广告或云服务。')
          .fontSize(15)
          .fontColor($r('app.color.text_primary'))
          .width('100%')
        Text('麦克风只在你主动开始测音或录音后使用，用于实时音高检测和生成 WAV；进入后台会安全停止，不进行后台录音。')
          .fontSize(15)
          .fontColor($r('app.color.text_primary'))
          .width('100%')
        Text('录音、音高轨迹、自编曲、设置和索引默认保存在应用数据目录，不自动上传，也不声明网络能力。')
          .fontSize(15)
          .fontColor($r('app.color.text_primary'))
          .width('100%')
        Text('“导出 WAV”只把副本写入系统 Download，应用内原件保留；完整备份的目标位置和导入文件均由你主动选择。')
          .fontSize(15)
          .fontColor($r('app.color.text_primary'))
          .width('100%')
        Text('当前内置钢琴音源来自原 APK，仅用于开发学习和真机测试，不用于公开分发或商业用途。')
          .fontSize(15)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')
      }
      .width('100%')
      .padding(18)
      .alignItems(HorizontalAlign.Start)
      .backgroundColor($r('app.color.surface_background'))
      .border({ width: 1, color: $r('app.color.divider_color') })
      .borderRadius(22)
    }
    .width('100%')
    .height('100%')
    .scrollable(ScrollDirection.Vertical)
    .scrollBar(BarState.Auto)
    .padding({ left: 16, right: 16, top: 12, bottom: 24 })
    .backgroundColor($r('app.color.page_background'))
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
        Text('欢迎使用音高练习')
          .fontSize(24)
          .fontWeight(FontWeight.Bold)
          .width('100%')
        Text('使用与隐私说明')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor('#315EFB')
          .width('100%')
        Text('本应用不需要登录，也不包含会员、订阅、支付、广告或云服务。')
          .fontSize(14)
          .width('100%')
        Text('只有在你主动开始测音或录音后才会申请并使用麦克风；录音与音高数据不会自动上传，进入后台会安全停止。')
          .fontSize(14)
          .width('100%')
        Text('WAV 导出只复制到系统 Download；完整备份和导入均由你主动选择文件。')
          .fontSize(14)
          .width('100%')
        Text('原 APK 钢琴音源仅限开发学习和真机测试。')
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
        Text('麦克风用于实时测音、音高检测和生成 WAV 录音。音频不会自动上传，应用进入后台时会安全停止录音。')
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
      Navigation(this.pathStack) {
        HdsTabs({ barPosition: BarPosition.End, index: this.selectedTabIndex,}) {
          TabContent() {
            this.workbenchBody()
          }
          .tabBar(this.bottomTabStyle($r('app.media.tab_workbench'), '工作台'))

          TabContent() {
            this.archivesBody()
          }
          .tabBar(this.bottomTabStyle($r('app.media.tab_archive'), '存档'))

          TabContent() {
            this.settingsBody()
          }
          .tabBar(this.bottomTabStyle($r('app.media.tab_settings'), '设置'))
        }
        .width('100%')
        .height('100%')
        .vertical(false)
        .barMode(BarMode.Fixed)
        .barHeight(60)
        .barBackgroundColor($r('app.color.tab_bar_background'))
        .barBackgroundBlurStyle(BlurStyle.COMPONENT_THICK)
        .animationDuration(220)
        .scrollable(false)
        .barOverlap(true)
        .barPosition(BarPosition.End)
        .barFloatingStyle({
          barBottomMargin: 8,
          gradientMask: { maskColor: '#66ffffff', maskHeight: 92 },
          systemMaterialEffect: {
            materialType: hdsMaterial.MaterialType.IMMERSIVE,
            materialLevel: hdsMaterial.MaterialLevel.ADAPTIVE
          }
        })
        .onContentWillChange((currentIndex: number, comingIndex: number): boolean =>
          this.canChangeTab(currentIndex, comingIndex))
        .onChange((index: number): void => {
          this.selectedTabIndex = index;
          if (this.route !== this.routeForTabIndex(index)) {
            this.navigateResolved(this.routeForTabIndex(index));
          }
        })
      }
      // .width('100%')
      // .height('100%')
      .hideTitleBar(true)
      .mode(NavigationMode.Stack)
      .navDestination(this.pathMap)
      .backgroundColor($r('app.color.page_background'))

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
