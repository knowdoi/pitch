import { audio } from '@kit.AudioKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { AudioFrame, SessionId } from '../../domain/audio/AudioFrame';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';
import { PitchPoint } from '../../domain/pitch/PitchPoint';
import { AudioCapturePort, CaptureConfig, CaptureHandle, CaptureListener } from '../contracts/AudioCapturePort';
import { AudioFrameAssembler } from './AudioFrameAssembler';
import { PitchDetector } from './PitchDetector';

/** Permission is requested by the UI/ability layer and injected to keep context out of the domain port. */
export type MicrophonePermissionRequester = () => Promise<boolean>;

interface ActiveCapture {
  sessionId: SessionId;
  capturer: audio.AudioCapturer;
  readDataCallback: (buffer: ArrayBuffer) => void;
  stateChangeCallback: (state: audio.AudioState) => void;
  interruptCallback: (event: audio.InterruptEvent) => void;
  inputDeviceChangeCallback: (devices: audio.AudioDeviceDescriptors) => void;
  assembler: AudioFrameAssembler;
  listener: CaptureListener;
  sampleRateHz: number;
  frameSampleCount: number;
  paused: boolean;
  stopping: boolean;
  failureNotified: boolean;
}

/** HarmonyOS microphone adapter. The readData callback only copies and processes PCM promptly. */
export class HarmonyAudioCaptureAdapter implements AudioCapturePort {
  private readonly permissionRequester: MicrophonePermissionRequester;
  private readonly detector: PitchDetector;
  private receiveThreshold: number;
  private activeCapture?: ActiveCapture;
  private nextSessionNumber: number = 1;

  constructor(permissionRequester: MicrophonePermissionRequester, detector: PitchDetector = new PitchDetector(),
    receiveThreshold: number = 0) {
    this.permissionRequester = permissionRequester;
    this.detector = detector;
    this.receiveThreshold = receiveThreshold;
  }

  setReceiveThreshold(receiveThreshold: number): void {
    if (Number.isFinite(receiveThreshold) && receiveThreshold >= 0 && receiveThreshold <= 100) {
      this.receiveThreshold = receiveThreshold;
    }
  }

  async requestPermission(): Promise<OperationResult<boolean>> {
    try {
      const granted: boolean = await this.permissionRequester();
      if (!granted) {
        return failure<boolean>(this.makeError(AppErrorCode.PERMISSION_DENIED, 'requestPermission', 'Microphone permission was denied.', true));
      }
      return success<boolean>(true);
    } catch (err) {
      const error: BusinessError = err as BusinessError;
      return failure<boolean>(this.makeError(AppErrorCode.PERMISSION_DENIED, 'requestPermission', error.message, true, error.code));
    }
  }

  async start(config: CaptureConfig, listener: CaptureListener): Promise<OperationResult<CaptureHandle>> {
    if (this.activeCapture !== undefined) {
      return failure<CaptureHandle>(this.makeError(AppErrorCode.DEVICE_BUSY, 'start', 'A microphone capture session is already active.', true));
    }
    if (!Number.isInteger(config.sampleRateHz) || config.sampleRateHz <= 0 ||
      !Number.isInteger(config.frameSampleCount) || config.frameSampleCount < 64) {
      return failure<CaptureHandle>(this.makeError(AppErrorCode.INVALID_INPUT, 'start', 'Capture sample rate and frame size are invalid.', false));
    }

    try {
      const streamInfo: audio.AudioStreamInfo = {
        samplingRate: config.sampleRateHz,
        channels: audio.AudioChannel.CHANNEL_1,
        sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
        encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW
      };
      const capturerInfo: audio.AudioCapturerInfo = {
        source: audio.SourceType.SOURCE_TYPE_MIC,
        capturerFlags: 0
      };
      const capturer: audio.AudioCapturer = await audio.createAudioCapturer({ streamInfo: streamInfo, capturerInfo: capturerInfo });
      const sessionId: SessionId = `capture-${Date.now()}-${this.nextSessionNumber}`;
      this.nextSessionNumber += 1;
      const assembler: AudioFrameAssembler = new AudioFrameAssembler(sessionId, config.sampleRateHz, config.frameSampleCount);
      const state: ActiveCapture = {
        sessionId: sessionId,
        capturer: capturer,
        readDataCallback: (buffer: ArrayBuffer): void => {
          this.onReadData(state, buffer);
        },
        stateChangeCallback: (audioState: audio.AudioState): void => {
          this.onStateChange(state, audioState);
        },
        interruptCallback: (event: audio.InterruptEvent): void => {
          this.onAudioInterrupt(state, event);
        },
        inputDeviceChangeCallback: (_devices: audio.AudioDeviceDescriptors): void => {
          this.onInputDeviceChange(state);
        },
        assembler: assembler,
        listener: listener,
        sampleRateHz: config.sampleRateHz,
        frameSampleCount: config.frameSampleCount,
        paused: false,
        stopping: false,
        failureNotified: false
      };
      this.activeCapture = state;
      capturer.on('readData', state.readDataCallback);
      capturer.on('stateChange', state.stateChangeCallback);
      capturer.on('audioInterrupt', state.interruptCallback);
      capturer.on('inputDeviceChange', state.inputDeviceChangeCallback);
      await capturer.start();
      return success<CaptureHandle>({ sessionId: sessionId });
    } catch (err) {
      const error: BusinessError = err as BusinessError;
      const code: AppErrorCode = error.code === 6800301 ? AppErrorCode.DEVICE_BUSY : AppErrorCode.AUDIO_UNAVAILABLE;
      const failedCapture: ActiveCapture | undefined = this.activeCapture;
      if (failedCapture !== undefined) {
        this.activeCapture = undefined;
        await this.releaseCapturer(failedCapture);
      }
      return failure<CaptureHandle>(this.makeError(code, 'start', error.message, true, error.code));
    }
  }

  async setPaused(sessionId: SessionId, paused: boolean): Promise<OperationResult<void>> {
    const state = this.activeCapture;
    if (state === undefined || state.sessionId !== sessionId || state.stopping) {
      return failure<void>(this.makeError(AppErrorCode.INVALID_INPUT, 'setPaused', '当前没有可操作的录音', true));
    }
    if (state.paused === paused) {
      return success<void>(undefined);
    }
    // Stop only the microphone stream. The assembler and file writers keep their sample offsets.
    state.paused = paused;
    try {
      if (paused) {
        await state.capturer.stop();
        this.flushPartialFrame(state);
      } else {
        await state.capturer.start();
      }
      return success<void>(undefined);
    } catch (err) {
      const error = err as BusinessError;
      state.paused = state.capturer.state !== audio.AudioState.STATE_RUNNING;
      if (state.paused === paused) {
        return success<void>(undefined);
      }
      return failure<void>(this.makeError(AppErrorCode.AUDIO_UNAVAILABLE, 'setPaused',
        paused ? '暂停录音失败，请重试' : '无法继续录音，请重试或停止保存', true, error.code));
    }
  }

  async stop(sessionId: SessionId): Promise<OperationResult<void>> {
    const state: ActiveCapture | undefined = this.activeCapture;
    if (state === undefined || state.sessionId !== sessionId) {
      return failure<void>(this.makeError(AppErrorCode.INVALID_INPUT, 'stop', 'Capture session was not found.', false));
    }
    if (state.stopping) {
      return failure<void>(this.makeError(AppErrorCode.DEVICE_BUSY, 'stop', 'Capture session is already stopping.', true));
    }
    state.stopping = true;
    let stopError: AppError | undefined;
    try {
      if (!state.paused && state.capturer.state === audio.AudioState.STATE_RUNNING) {
        await state.capturer.stop();
      }
    } catch (err) {
      const error: BusinessError = err as BusinessError;
      stopError = this.makeError(AppErrorCode.AUDIO_UNAVAILABLE, 'stop', error.message, true, error.code);
    }
    this.detachReadListener(state);
    if (this.activeCapture === state) {
      this.activeCapture = undefined;
    }
    this.flushPartialFrame(state);
    await this.releaseCapturer(state);
    if (stopError !== undefined) {
      return failure<void>(stopError);
    }
    return success<void>(undefined);
  }

  private flushPartialFrame(state: ActiveCapture): void {
    const tail = state.assembler.finish();
    if (tail !== undefined) {
      this.deliverFrame(state, tail);
    }
  }

  private onReadData(state: ActiveCapture, buffer: ArrayBuffer): void {
    if (this.activeCapture !== state || state.paused || buffer.byteLength < 2) {
      return;
    }
    if (buffer.byteLength % 2 !== 0) {
      state.listener.onFailure(this.makeError(AppErrorCode.UNSUPPORTED_FORMAT, 'readData',
        'PCM16 capture returned an odd byte count.', true));
      return;
    }
    // The platform may reuse this buffer as soon as the callback returns.
    const copied: Int16Array = new Int16Array(buffer.slice(0));
    const frames: AudioFrame[] = state.assembler.push(copied, copied.length);
    for (let i = 0; i < frames.length; i++) {
      this.deliverFrame(state, frames[i]);
    }
  }

  private onStateChange(state: ActiveCapture, audioState: audio.AudioState): void {
    if (this.activeCapture !== state || state.stopping) {
      return;
    }
    if (audioState === audio.AudioState.STATE_STOPPED &&
      (state.paused || state.capturer.state === audio.AudioState.STATE_RUNNING)) {
      return;
    }
    if (audioState === audio.AudioState.STATE_STOPPED || audioState === audio.AudioState.STATE_RELEASED ||
      audioState === audio.AudioState.STATE_PAUSED || audioState === audio.AudioState.STATE_INVALID) {
      this.notifyCaptureFailure(state, this.makeError(
        AppErrorCode.AUDIO_UNAVAILABLE, 'stateChange', '录音设备已被系统中断，当前录音将安全收尾。', true));
    }
  }

  private onAudioInterrupt(state: ActiveCapture, event: audio.InterruptEvent): void {
    if (this.activeCapture !== state || state.stopping) {
      return;
    }
    if (event.eventType !== audio.InterruptType.INTERRUPT_TYPE_BEGIN) {
      return;
    }
    // 暂停期间麦克风流已经停止，此时应用内回放已录片段会让本应用重新申请音频焦点，
    // 系统会给本会话发 INTERRUPT_TYPE_BEGIN；这不代表设备被抢占，不能因此结束会话，
    // 否则"继续录音"会退化成"开始录音"。恢复录音时由 setPaused(false) 重新启动采集。
    if (state.paused) {
      return;
    }
    this.notifyCaptureFailure(state, this.makeError(
      AppErrorCode.DEVICE_BUSY, 'audioInterrupt', '麦克风被其他应用或系统事件占用，当前录音将安全收尾。', true));
  }

  private onInputDeviceChange(state: ActiveCapture): void {
    if (this.activeCapture !== state || state.stopping) {
      return;
    }
    this.notifyCaptureFailure(state, this.makeError(
      AppErrorCode.AUDIO_UNAVAILABLE, 'inputDeviceChange', '录音输入设备已切换，当前录音将安全收尾。', true));
  }

  private notifyCaptureFailure(state: ActiveCapture, error: AppError): void {
    if (state.failureNotified) {
      return;
    }
    state.failureNotified = true;
    state.listener.onFailure(error);
  }

  private deliverFrame(state: ActiveCapture, frame: AudioFrame): void {
    try {
      state.listener.onFrame(frame);
      const detection = this.detector.detect(frame, this.receiveThreshold);
      if (detection.pitchPoint !== undefined) {
        const point: PitchPoint = detection.pitchPoint;
        state.listener.onPitchPoint(point);
      }
    } catch (err) {
      const error: BusinessError = err as BusinessError;
      state.listener.onFailure(this.makeError(AppErrorCode.UNKNOWN, 'processFrame', error.message, true, error.code));
    }
  }

  private async releaseCapturer(state: ActiveCapture): Promise<void> {
    this.detachReadListener(state);
    try {
      if (state.capturer.state === audio.AudioState.STATE_RUNNING) {
        await state.capturer.stop();
      }
    } catch (err) {
      // Continue to release even when stop/off reports an already-stopped state.
    }
    try {
      await state.capturer.release();
    } catch (err) {
      // The device may already have released the capturer after a start failure.
    }
  }

  private detachReadListener(state: ActiveCapture): void {
    try {
      state.capturer.off('readData', state.readDataCallback);
    } catch (err) {
      // The capturer may already be released after an interrupted session.
    }
    try {
      state.capturer.off('stateChange', state.stateChangeCallback);
    } catch (err) {
      // Continue cleanup when the platform has already removed state listeners.
    }
    try {
      state.capturer.off('audioInterrupt');
    } catch (err) {
      // Continue cleanup when the platform has already removed interruption listeners.
    }
    try {
      state.capturer.off('inputDeviceChange', state.inputDeviceChangeCallback);
    } catch (err) {
      // Continue cleanup when the platform has already removed device listeners.
    }
  }

  private makeError(code: AppErrorCode, operation: string, message: string, recoverable: boolean, causeCode?: number): AppError {
    const error: AppError = {
      code: code,
      message: message,
      operation: operation,
      recoverable: recoverable,
      causeCode: causeCode
    };
    return error;
  }
}
