import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit';
import { AudioFrame, SessionId } from '../domain/audio/AudioFrame';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../domain/common/OperationResult';
import { PitchPoint } from '../domain/pitch/PitchPoint';
import { CaptureHandle, CaptureListener } from '../services/contracts/AudioCapturePort';
import { HarmonyAudioCaptureAdapter } from '../services/audio/HarmonyAudioCaptureAdapter';
import { FinalizedWorkingWav, WorkingWavWriter } from '../services/archive/WorkingWavWriter';
import { FinalizedCaptureSession } from '../services/archive/RecordingSource';
import {
  FinalizedRecordingSidecars,
  RecordingSidecarWriter
} from '../services/archive/RecordingSidecarWriter';
import { WorkingRecordingMarkerService } from '../services/archive/WorkingRecordingMarkerService';
import {
  RecoveredWorkingRecording,
  WorkingRecordingRecoveryScan,
  WorkingRecordingRecoveryService
} from '../services/archive/WorkingRecordingRecoveryService';
import {
  RECORDING_RUNTIME_MIN_FREE_BYTES,
  RECORDING_START_MIN_FREE_BYTES,
  StorageCapacityGuard
} from '../services/files/StorageCapacityGuard';

export { FinalizedCaptureSession } from '../services/archive/RecordingSource';

const DEFAULT_SAMPLE_RATE_HZ: number = 22050;
const DEFAULT_FRAME_SAMPLE_COUNT: number = 1024;
const STORAGE_CHECK_INTERVAL_SAMPLES: number = DEFAULT_SAMPLE_RATE_HZ * 5;

export interface SessionControllerListener {
  onFrame(frame: AudioFrame): void;
  onPitchPoint(point: PitchPoint): void;
  onFailure(error: AppError): void;
}

class ControllerCaptureListener implements CaptureListener {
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

export class SessionController {
  private readonly capture: HarmonyAudioCaptureAdapter;
  private readonly workingDirectory: string;
  private readonly markerService: WorkingRecordingMarkerService;
  private readonly recoveryService: WorkingRecordingRecoveryService;
  private readonly storageCapacity: StorageCapacityGuard;
  private activeSessionId?: SessionId;
  private stopping: boolean = false;
  private writer?: WorkingWavWriter;
  private sidecarWriter?: RecordingSidecarWriter;
  private writeFailure?: AppError;
  private pendingFrames: AudioFrame[] = [];
  private pendingPitchPoints: PitchPoint[] = [];
  private nextStorageCheckSampleIndex: number = STORAGE_CHECK_INTERVAL_SAMPLES;

  constructor(context: common.UIAbilityContext, storageCapacity?: StorageCapacityGuard) {
    this.workingDirectory = context.filesDir + '/recordings/working';
    this.markerService = new WorkingRecordingMarkerService(this.workingDirectory);
    this.recoveryService = new WorkingRecordingRecoveryService(this.workingDirectory);
    this.storageCapacity = storageCapacity === undefined ?
      new StorageCapacityGuard(context.filesDir) : storageCapacity;
    this.capture = new HarmonyAudioCaptureAdapter(async (): Promise<boolean> => {
      const manager = abilityAccessCtrl.createAtManager();
      const permissions: Permissions[] = ['ohos.permission.MICROPHONE'];
      const result = await manager.requestPermissionsFromUser(context, permissions);
      return result.authResults.length > 0 &&
        result.authResults[0] === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
    });
  }

  isCapturing(): boolean {
    return this.activeSessionId !== undefined;
  }

  setReceiveThreshold(receiveThreshold: number): void {
    this.capture.setReceiveThreshold(receiveThreshold);
  }

  recoverInterruptedCaptures(): OperationResult<FinalizedCaptureSession[]> {
    const recovered = this.recoveryService.scanAndRecover();
    if (!recovered.ok || recovered.value === undefined) {
      return failure<FinalizedCaptureSession[]>(recovered.error === undefined ?
        this.error(AppErrorCode.FILE_IO, 'recoverInterruptedCaptures', '无法扫描中断录音') : recovered.error);
    }
    const scan: WorkingRecordingRecoveryScan = recovered.value;
    const captures: FinalizedCaptureSession[] = [];
    for (let index: number = 0; index < scan.recordings.length; index++) {
      const recording: RecoveredWorkingRecording = scan.recordings[index];
      captures.push({
        wav: recording.wav,
        sidecars: recording.sidecars,
        pitchComplete: recording.pitchComplete
      });
    }
    if (scan.issueCount > 0 && captures.length === 0) {
      return failure<FinalizedCaptureSession[]>(this.error(
        AppErrorCode.FILE_CORRUPT, 'recoverInterruptedCaptures',
        '发现中断录音，但没有可恢复的完整 PCM16 数据；原始文件已保留'));
    }
    return success<FinalizedCaptureSession[]>(captures);
  }

  async start(listener: SessionControllerListener): Promise<OperationResult<CaptureHandle>> {
    if (this.activeSessionId !== undefined || this.stopping) {
      return failure<CaptureHandle>(this.error(AppErrorCode.DEVICE_BUSY, 'start', '已有测音会话正在运行'));
    }
    this.pendingFrames = [];
    this.pendingPitchPoints = [];
    this.writeFailure = undefined;
    this.nextStorageCheckSampleIndex = STORAGE_CHECK_INTERVAL_SAMPLES;
    const capacity = this.storageCapacity.check(0, RECORDING_START_MIN_FREE_BYTES,
      'startRecording', '可用空间不足 64 MiB，无法开始录音');
    if (!capacity.ok) {
      return failure<CaptureHandle>(capacity.error === undefined ?
        this.error(AppErrorCode.STORAGE_FULL, 'startRecording', '存储空间不足，无法开始录音') : capacity.error);
    }
    const permission = await this.capture.requestPermission();
    if (!permission.ok) {
      return failure<CaptureHandle>(permission.error === undefined ?
        this.error(AppErrorCode.PERMISSION_DENIED, 'start', '未获得麦克风权限') : permission.error);
    }
    const captureListener: CaptureListener = new ControllerCaptureListener(
      (frame: AudioFrame): void => {
        this.onCapturedFrame(frame, listener);
      },
      (point: PitchPoint): void => {
        this.onCapturedPitchPoint(point, listener);
        listener.onPitchPoint(point);
      },
      (error: AppError): void => {
        listener.onFailure(error);
      }
    );
    const result = await this.capture.start({
      sampleRateHz: DEFAULT_SAMPLE_RATE_HZ,
      frameSampleCount: DEFAULT_FRAME_SAMPLE_COUNT
    }, captureListener);
    if (result.ok && result.value !== undefined) {
      this.activeSessionId = result.value.sessionId;
      try {
        const markerResult = this.markerService.begin(result.value.sessionId, DEFAULT_SAMPLE_RATE_HZ);
        if (!markerResult.ok) {
          throw new Error(markerResult.error === undefined ?
            'Unable to create recording recovery marker' : markerResult.error.message);
        }
        this.writer = new WorkingWavWriter(result.value.sessionId, DEFAULT_SAMPLE_RATE_HZ, this.workingDirectory);
        this.sidecarWriter = new RecordingSidecarWriter(
          result.value.sessionId, DEFAULT_SAMPLE_RATE_HZ, this.workingDirectory);
        for (let index: number = 0; index < this.pendingFrames.length; index++) {
          this.writeFrame(this.pendingFrames[index], listener);
        }
        for (let index: number = 0; index < this.pendingPitchPoints.length; index++) {
          this.writePitchPoint(this.pendingPitchPoints[index], listener);
        }
        this.pendingFrames = [];
        this.pendingPitchPoints = [];
      } catch (err) {
        const setupError: Error = err as Error;
        await this.capture.stop(result.value.sessionId);
        if (this.writer !== undefined) {
          this.writer.closeIncomplete();
          this.writer = undefined;
        }
        if (this.sidecarWriter !== undefined) {
          this.sidecarWriter.closeIncomplete();
          this.sidecarWriter = undefined;
        }
        this.activeSessionId = undefined;
        this.pendingFrames = [];
        this.pendingPitchPoints = [];
        this.markerService.cleanupFailedSession(result.value.sessionId);
        return failure<CaptureHandle>(this.error(AppErrorCode.FILE_IO, 'start',
          '无法创建应用内录音文件：' + setupError.message));
      }
    }
    return result;
  }

  async setPaused(paused: boolean): Promise<OperationResult<void>> {
    if (this.activeSessionId === undefined || this.stopping) {
      return failure<void>(this.error(AppErrorCode.INVALID_INPUT, 'setPaused', '当前没有可操作的录音'));
    }
    return this.capture.setPaused(this.activeSessionId, paused);
  }

  /** 暂停中的录音：把已写入时长回填进 WAV 头，供半成品回放使用。 */
  snapshotWorkingWav(): OperationResult<FinalizedWorkingWav> {
    if (this.writer === undefined || this.activeSessionId === undefined || this.stopping) {
      return failure<FinalizedWorkingWav>(
        this.error(AppErrorCode.INVALID_INPUT, 'snapshotWorkingWav', '当前没有进行中的录音'));
    }
    return this.writer.snapshot();
  }

  async stop(): Promise<OperationResult<FinalizedCaptureSession | undefined>> {
    if (this.activeSessionId === undefined) {
      return success<FinalizedCaptureSession | undefined>(undefined);
    }
    if (this.stopping) {
      return failure<FinalizedCaptureSession | undefined>(
        this.error(AppErrorCode.DEVICE_BUSY, 'stop', '测音会话正在停止'));
    }
    this.stopping = true;
    const sessionId: SessionId = this.activeSessionId;
    const result = await this.capture.stop(sessionId);
    let finalizeResult: OperationResult<FinalizedWorkingWav> | undefined;
    let sidecarFinalizeResult: OperationResult<FinalizedRecordingSidecars> | undefined;
    if (this.writer !== undefined) {
      finalizeResult = this.writer.finalize();
      this.writer = undefined;
    }
    if (this.sidecarWriter !== undefined) {
      sidecarFinalizeResult = this.sidecarWriter.finalize();
      this.sidecarWriter = undefined;
    }
    this.activeSessionId = undefined;
    this.stopping = false;
    if (this.writeFailure !== undefined) {
      const writeError: AppError = this.writeFailure;
      this.writeFailure = undefined;
      return failure<FinalizedCaptureSession | undefined>(writeError);
    }
    if (finalizeResult !== undefined && !finalizeResult.ok) {
      return failure<FinalizedCaptureSession | undefined>(finalizeResult.error === undefined ?
        this.error(AppErrorCode.FILE_IO, 'stop', '录音文件收尾失败') : finalizeResult.error);
    }
    if (sidecarFinalizeResult !== undefined && !sidecarFinalizeResult.ok) {
      return failure<FinalizedCaptureSession | undefined>(sidecarFinalizeResult.error === undefined ?
        this.error(AppErrorCode.FILE_IO, 'stop', '录音侧车文件收尾失败') : sidecarFinalizeResult.error);
    }
    if (!result.ok) {
      return failure<FinalizedCaptureSession | undefined>(result.error === undefined ?
        this.error(AppErrorCode.AUDIO_UNAVAILABLE, 'stop', '无法停止音频采集') : result.error);
    }
    if (finalizeResult === undefined || finalizeResult.value === undefined ||
      sidecarFinalizeResult === undefined || sidecarFinalizeResult.value === undefined) {
      return failure<FinalizedCaptureSession | undefined>(
        this.error(AppErrorCode.FILE_IO, 'stop', '录音文件未完整生成'));
    }
    const finalized: FinalizedCaptureSession = {
      wav: finalizeResult.value,
      sidecars: sidecarFinalizeResult.value,
      pitchComplete: true
    };
    this.markerService.markFinalized(sessionId, finalizeResult.value.sampleRateHz);
    return success<FinalizedCaptureSession | undefined>(finalized);
  }

  cleanupCapture(capture: FinalizedCaptureSession): OperationResult<void> {
    return this.markerService.cleanup(capture.wav, capture.sidecars);
  }

  private onCapturedFrame(frame: AudioFrame, listener: SessionControllerListener): void {
    if (this.writer === undefined || this.sidecarWriter === undefined) {
      this.pendingFrames.push(frame);
    } else {
      this.writeFrame(frame, listener);
    }
    listener.onFrame(frame);
  }

  private onCapturedPitchPoint(point: PitchPoint, listener: SessionControllerListener): void {
    if (this.sidecarWriter === undefined) {
      this.pendingPitchPoints.push(point);
      return;
    }
    this.writePitchPoint(point, listener);
  }

  private writeFrame(frame: AudioFrame, listener: SessionControllerListener): void {
    if (this.writer === undefined || this.writeFailure !== undefined) {
      return;
    }
    if (frame.firstSampleIndex >= this.nextStorageCheckSampleIndex) {
      this.nextStorageCheckSampleIndex = frame.firstSampleIndex + STORAGE_CHECK_INTERVAL_SAMPLES;
      const capacity = this.storageCapacity.check(0, RECORDING_RUNTIME_MIN_FREE_BYTES,
        'recordingRuntime', '可用空间不足 32 MiB，录音已安全停止');
      if (!capacity.ok) {
        this.writeFailure = capacity.error === undefined ?
          this.error(AppErrorCode.STORAGE_FULL, 'recordingRuntime', '存储空间不足，录音已安全停止') :
          capacity.error;
        listener.onFailure(this.writeFailure);
        return;
      }
    }
    const writeResult = this.writer.append(frame);
    if (!writeResult.ok) {
      this.writeFailure = writeResult.error === undefined ?
        this.error(AppErrorCode.FILE_IO, 'append', '录音写入失败') : writeResult.error;
      listener.onFailure(this.writeFailure);
      return;
    }
    if (this.sidecarWriter !== undefined) {
      const sidecarResult = this.sidecarWriter.appendFrame(frame);
      if (!sidecarResult.ok) {
        this.writeFailure = sidecarResult.error === undefined ?
          this.error(AppErrorCode.FILE_IO, 'appendFrame', '波形写入失败') : sidecarResult.error;
        listener.onFailure(this.writeFailure);
      }
    }
  }

  private writePitchPoint(point: PitchPoint, listener: SessionControllerListener): void {
    if (this.sidecarWriter === undefined || this.writeFailure !== undefined) {
      return;
    }
    const result = this.sidecarWriter.appendPitchPoint(point);
    if (!result.ok) {
      this.writeFailure = result.error === undefined ?
        this.error(AppErrorCode.FILE_IO, 'appendPitchPoint', '音高轨迹写入失败') : result.error;
      listener.onFailure(this.writeFailure);
    }
  }

  private error(code: AppErrorCode, operation: string, message: string): AppError {
    const value: AppError = {
      code: code,
      operation: operation,
      message: message,
      recoverable: true
    };
    return value;
  }
}
