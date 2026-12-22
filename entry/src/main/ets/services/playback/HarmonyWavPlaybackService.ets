import { audio } from '@kit.AudioKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import {
  PCM16_WAV_HEADER_SIZE,
  Pcm16WavInfo,
  readPcm16WavInfo
} from '../../domain/archive/Pcm16Wav';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';
import { playbackPositionMs, resolvePlaybackStartSample } from './PlaybackPosition';

const PROGRESS_INTERVAL_MS: number = 50;

export interface PlaybackProgress {
  token: number;
  sampleIndex: number;
  positionMs: number;
  totalSampleCount: number;
  durationMs: number;
}

export interface PlaybackHandle {
  token: number;
  startSampleIndex: number;
  totalSampleCount: number;
  sampleRateHz: number;
  durationMs: number;
}

export interface PlaybackListener {
  onProgress(progress: PlaybackProgress): void;
  onEnded(token: number): void;
  onFailure(error: AppError): void;
}

interface PreparedWav {
  file: fileIo.File;
  info: Pcm16WavInfo;
  startSampleIndex: number;
}

interface ActivePlayback {
  token: number;
  renderer: audio.AudioRenderer;
  file: fileIo.File;
  info: Pcm16WavInfo;
  startSampleIndex: number;
  submittedSampleIndex: number;
  listener: PlaybackListener;
  writeDataCallback: audio.AudioRendererWriteDataCallback;
  progressTimer: number;
  paused: boolean;
  ending: boolean;
}

/** Streams a validated local mono PCM16 WAV through AudioRenderer. */
export class HarmonyWavPlaybackService {
  private active?: ActivePlayback;
  private nextToken: number = 1;

  isPlaying(): boolean {
    return this.active !== undefined && !this.active.paused;
  }

  async start(path: string, requestedStartSample: number,
    listener: PlaybackListener): Promise<OperationResult<PlaybackHandle>> {
    if (this.active !== undefined) {
      return failure<PlaybackHandle>(this.error(AppErrorCode.DEVICE_BUSY, 'start',
        '已有录音正在回放'));
    }
    const preparedResult = this.prepareWav(path, requestedStartSample);
    if (!preparedResult.ok || preparedResult.value === undefined) {
      return failure<PlaybackHandle>(preparedResult.error === undefined ?
        this.error(AppErrorCode.FILE_CORRUPT, 'start', '无法读取录音 WAV') : preparedResult.error);
    }
    const prepared: PreparedWav = preparedResult.value;
    let renderer: audio.AudioRenderer | undefined;
    try {
      const options: audio.AudioRendererOptions = {
        streamInfo: {
          samplingRate: prepared.info.sampleRateHz,
          channels: audio.AudioChannel.CHANNEL_1,
          sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
          encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW
        },
        rendererInfo: {
          usage: audio.StreamUsage.STREAM_USAGE_MUSIC,
          rendererFlags: 0
        }
      };
      renderer = await audio.createAudioRenderer(options);
      const token: number = this.nextToken;
      this.nextToken += 1;
      const state: ActivePlayback = {
        token: token,
        renderer: renderer,
        file: prepared.file,
        info: prepared.info,
        startSampleIndex: prepared.startSampleIndex,
        submittedSampleIndex: prepared.startSampleIndex,
        listener: listener,
        writeDataCallback: (data: ArrayBuffer): audio.AudioDataCallbackResult => {
          return this.onWriteData(state, data);
        },
        progressTimer: -1,
        paused: false,
        ending: false
      };
      this.active = state;
      renderer.on('writeData', state.writeDataCallback);
      await renderer.start();
      this.startProgressTimer(state);
      this.emitProgress(state, prepared.startSampleIndex);
      const handle: PlaybackHandle = {
        token: token,
        startSampleIndex: prepared.startSampleIndex,
        totalSampleCount: prepared.info.sampleCount,
        sampleRateHz: prepared.info.sampleRateHz,
        durationMs: prepared.info.durationMs
      };
      return success<PlaybackHandle>(handle);
    } catch (err) {
      if (this.active !== undefined) {
        const failed: ActivePlayback = this.active;
        this.active = undefined;
        await this.releaseState(failed, false);
      } else {
        this.closeFileQuietly(prepared.file);
        if (renderer !== undefined) {
          try {
            await renderer.release();
          } catch (_releaseError) {
          }
        }
      }
      return failure<PlaybackHandle>(this.fromException('start', err));
    }
  }

  async pause(): Promise<OperationResult<void>> {
    const state: ActivePlayback | undefined = this.active;
    if (state === undefined || state.ending) {
      return failure<void>(this.error(AppErrorCode.INVALID_INPUT, 'pause', '没有可暂停的回放'));
    }
    if (state.paused) {
      return success<void>(undefined);
    }
    try {
      await state.renderer.pause();
      state.paused = true;
      this.stopProgressTimer(state);
      this.emitRendererProgress(state);
      return success<void>(undefined);
    } catch (err) {
      return failure<void>(this.fromException('pause', err));
    }
  }

  async resume(): Promise<OperationResult<void>> {
    const state: ActivePlayback | undefined = this.active;
    if (state === undefined || state.ending) {
      return failure<void>(this.error(AppErrorCode.INVALID_INPUT, 'resume', '没有可继续的回放'));
    }
    if (!state.paused) {
      return success<void>(undefined);
    }
    try {
      await state.renderer.start();
      state.paused = false;
      this.startProgressTimer(state);
      return success<void>(undefined);
    } catch (err) {
      return failure<void>(this.fromException('resume', err));
    }
  }

  async stop(): Promise<OperationResult<void>> {
    const state: ActivePlayback | undefined = this.active;
    if (state === undefined) {
      return success<void>(undefined);
    }
    this.active = undefined;
    try {
      await this.releaseState(state, true);
      return success<void>(undefined);
    } catch (err) {
      return failure<void>(this.fromException('stop', err));
    }
  }

  close(): Promise<OperationResult<void>> {
    return this.stop();
  }

  private prepareWav(path: string, requestedStartSample: number): OperationResult<PreparedWav> {
    let file: fileIo.File | undefined;
    try {
      const stat = fileIo.statSync(path);
      if (!stat.isFile() || stat.size < PCM16_WAV_HEADER_SIZE) {
        return failure<PreparedWav>(this.error(AppErrorCode.FILE_CORRUPT, 'prepareWav',
          '录音 WAV 文件不完整'));
      }
      file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      const header: Uint8Array = new Uint8Array(PCM16_WAV_HEADER_SIZE);
      const headerLength: number = fileIo.readSync(file.fd, header.buffer,
        { length: PCM16_WAV_HEADER_SIZE });
      const info: Pcm16WavInfo | undefined = readPcm16WavInfo(header, stat.size);
      if (headerLength !== PCM16_WAV_HEADER_SIZE || info === undefined || info.channelCount !== 1) {
        this.closeFileQuietly(file);
        return failure<PreparedWav>(this.error(AppErrorCode.UNSUPPORTED_FORMAT, 'prepareWav',
          '仅支持单声道 PCM16 WAV 回放'));
      }
      const startSampleIndex: number | undefined = resolvePlaybackStartSample(
        requestedStartSample, info.sampleCount, info.sampleRateHz);
      if (startSampleIndex === undefined) {
        this.closeFileQuietly(file);
        return failure<PreparedWav>(this.error(AppErrorCode.INVALID_INPUT, 'prepareWav',
          '回放游标超出录音范围'));
      }
      fileIo.lseek(file.fd, PCM16_WAV_HEADER_SIZE + startSampleIndex * 2, fileIo.WhenceType.SEEK_SET);
      const prepared: PreparedWav = {
        file: file,
        info: info,
        startSampleIndex: startSampleIndex
      };
      return success<PreparedWav>(prepared);
    } catch (err) {
      if (file !== undefined) {
        this.closeFileQuietly(file);
      }
      return failure<PreparedWav>(this.fromException('prepareWav', err));
    }
  }

  private onWriteData(state: ActivePlayback, data: ArrayBuffer): audio.AudioDataCallbackResult {
    if (this.active !== state || state.ending || state.paused || data.byteLength === 0) {
      return audio.AudioDataCallbackResult.INVALID;
    }
    const remainingSamples: number = state.info.sampleCount - state.submittedSampleIndex;
    if (remainingSamples <= 0) {
      this.scheduleNaturalEnd(state);
      return audio.AudioDataCallbackResult.INVALID;
    }
    const requestedBytes: number = Math.min(data.byteLength, remainingSamples * 2);
    try {
      const readLength: number = fileIo.readSync(state.file.fd, data, { length: requestedBytes });
      if (readLength <= 0 || readLength % 2 !== 0) {
        this.scheduleFailure(state, this.error(AppErrorCode.FILE_CORRUPT, 'writeData',
          '录音数据在回放时提前结束'));
        return audio.AudioDataCallbackResult.INVALID;
      }
      if (readLength < data.byteLength) {
        new Uint8Array(data).fill(0, readLength);
      }
      state.submittedSampleIndex += readLength / 2;
      if (state.submittedSampleIndex >= state.info.sampleCount) {
        this.scheduleNaturalEnd(state);
      }
      return audio.AudioDataCallbackResult.VALID;
    } catch (_error) {
      this.scheduleFailure(state, this.error(AppErrorCode.FILE_IO, 'writeData',
        '读取录音数据失败'));
      return audio.AudioDataCallbackResult.INVALID;
    }
  }

  private scheduleNaturalEnd(state: ActivePlayback): void {
    if (state.ending) {
      return;
    }
    state.ending = true;
    setTimeout(() => {
      this.finishNaturalEnd(state);
    }, 0);
  }

  private scheduleFailure(state: ActivePlayback, error: AppError): void {
    if (state.ending) {
      return;
    }
    state.ending = true;
    setTimeout(() => {
      this.finishFailure(state, error);
    }, 0);
  }

  private async finishNaturalEnd(state: ActivePlayback): Promise<void> {
    if (this.active !== state) {
      return;
    }
    this.stopProgressTimer(state);
    try {
      await state.renderer.drain();
    } catch (_drainError) {
    }
    if (this.active !== state) {
      return;
    }
    this.emitProgress(state, state.info.sampleCount);
    this.active = undefined;
    await this.releaseState(state, true);
    state.listener.onEnded(state.token);
  }

  private async finishFailure(state: ActivePlayback, error: AppError): Promise<void> {
    if (this.active !== state) {
      return;
    }
    this.active = undefined;
    await this.releaseState(state, true);
    state.listener.onFailure(error);
  }

  private startProgressTimer(state: ActivePlayback): void {
    this.stopProgressTimer(state);
    state.progressTimer = setInterval(() => {
      this.emitRendererProgress(state);
    }, PROGRESS_INTERVAL_MS);
  }

  private stopProgressTimer(state: ActivePlayback): void {
    if (state.progressTimer < 0) {
      return;
    }
    clearInterval(state.progressTimer);
    state.progressTimer = -1;
  }

  private emitRendererProgress(state: ActivePlayback): void {
    if (this.active !== state || state.ending) {
      return;
    }
    let sampleIndex: number = state.startSampleIndex;
    try {
      const timestamp: audio.AudioTimestampInfo = state.renderer.getAudioTimestampInfoSync();
      sampleIndex = Math.min(state.info.sampleCount, state.startSampleIndex + Math.max(0, timestamp.framePos));
    } catch (_error) {
      sampleIndex = Math.min(state.info.sampleCount, state.submittedSampleIndex);
    }
    this.emitProgress(state, sampleIndex);
  }

  private emitProgress(state: ActivePlayback, sampleIndex: number): void {
    const progress: PlaybackProgress = {
      token: state.token,
      sampleIndex: sampleIndex,
      positionMs: playbackPositionMs(sampleIndex, state.info.sampleRateHz),
      totalSampleCount: state.info.sampleCount,
      durationMs: state.info.durationMs
    };
    state.listener.onProgress(progress);
  }

  private async releaseState(state: ActivePlayback, stopRenderer: boolean): Promise<void> {
    this.stopProgressTimer(state);
    try {
      state.renderer.off('writeData', state.writeDataCallback);
    } catch (_offError) {
    }
    if (stopRenderer) {
      try {
        if (state.renderer.state === audio.AudioState.STATE_RUNNING ||
          state.renderer.state === audio.AudioState.STATE_PAUSED) {
          await state.renderer.stop();
        }
      } catch (_stopError) {
      }
    }
    try {
      await state.renderer.release();
    } catch (_releaseError) {
    }
    this.closeFileQuietly(state.file);
  }

  private closeFileQuietly(file: fileIo.File): void {
    try {
      fileIo.closeSync(file);
    } catch (_error) {
    }
  }

  private fromException(operation: string, err: Object): AppError {
    const businessError: BusinessError = err as BusinessError;
    const message: string = businessError.message === undefined || businessError.message.length === 0 ?
      '录音回放失败' : '录音回放失败：' + businessError.message;
    return this.error(AppErrorCode.PLAYBACK, operation, message, businessError.code);
  }

  private error(code: AppErrorCode, operation: string, message: string, causeCode?: number): AppError {
    const error: AppError = {
      code: code,
      operation: operation,
      message: message,
      recoverable: true
    };
    if (causeCode !== undefined) {
      error.causeCode = causeCode;
    }
    return error;
  }
}
