import { common } from '@kit.AbilityKit';
import { audio } from '@kit.AudioKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { resourceManager } from '@kit.LocalizationKit';
import { media } from '@kit.MediaKit';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';
import {
  buildPianoKeys,
  PianoKey,
  resolveTransposedPianoMidi
} from './PianoKeyMap';

const MAX_PIANO_STREAMS: number = 10;

export interface PianoLoadListener {
  onProgress(loadedCount: number, totalCount: number, noteName: string): void;
}

export interface PianoStreamHandle {
  streamId: number;
  inputMidi: number;
  soundingMidi: number;
  noteName: string;
}

/** Loads the 88 bundled samples and owns all SoundPool streams for the piano UI. */
export class HarmonyPianoEngine {
  private readonly context: common.UIAbilityContext;
  private pool?: media.SoundPool;
  private readonly soundIds: Map<number, number> = new Map<number, number>();
  private readonly activeStreams: PianoStreamHandle[] = [];
  private initializing?: Promise<OperationResult<number>>;
  private closed: boolean = false;

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  loadedCount(): number {
    return this.soundIds.size;
  }

  activeStreamCount(): number {
    return this.activeStreams.length;
  }

  initialize(listener?: PianoLoadListener): Promise<OperationResult<number>> {
    if (this.soundIds.size === 88 && this.pool !== undefined) {
      return Promise.resolve(success<number>(this.soundIds.size));
    }
    if (this.initializing !== undefined) {
      return this.initializing;
    }
    this.closed = false;
    this.initializing = this.initializeInternal(listener);
    return this.initializing;
  }

  private async initializeInternal(listener?: PianoLoadListener): Promise<OperationResult<number>> {
    try {
      const rendererInfo: audio.AudioRendererInfo = {
        usage: audio.StreamUsage.STREAM_USAGE_MUSIC,
        rendererFlags: 0
      };
      const pool: media.SoundPool = await media.createSoundPool(MAX_PIANO_STREAMS, rendererInfo);
      if (this.closed) {
        await pool.release();
        return failure<number>(this.error(AppErrorCode.CANCELLED, 'initialize', '钢琴初始化已取消'));
      }
      this.pool = pool;
      pool.on('playFinishedWithStreamId', (streamId: number): void => {
        this.removeActiveStream(streamId);
      });
      const keys: PianoKey[] = buildPianoKeys();
      for (let index: number = 0; index < keys.length; index++) {
        if (this.closed) {
          await this.releasePoolResources();
          return failure<number>(this.error(AppErrorCode.CANCELLED, 'initialize', '钢琴初始化已取消'));
        }
        const key: PianoKey = keys[index];
        const soundId: number = await this.loadRawSound(pool, key.resourcePath);
        this.soundIds.set(key.midi, soundId);
        if (listener !== undefined) {
          listener.onProgress(this.soundIds.size, keys.length, key.noteName);
        }
      }
      return success<number>(this.soundIds.size);
    } catch (err) {
      await this.releasePoolResources();
      return failure<number>(this.fromException('initialize', '无法加载钢琴音源', err));
    } finally {
      this.initializing = undefined;
    }
  }

  async press(inputMidi: number, transposeSemitones: number = 0): Promise<OperationResult<PianoStreamHandle>> {
    const soundingMidi: number | undefined = resolveTransposedPianoMidi(inputMidi, transposeSemitones);
    if (soundingMidi === undefined) {
      return failure<PianoStreamHandle>(this.error(AppErrorCode.INVALID_INPUT, 'press',
        '移调后的音高超出 A0–C8'));
    }
    const initialized: OperationResult<number> = await this.initialize();
    if (!initialized.ok || this.pool === undefined) {
      return failure<PianoStreamHandle>(initialized.error === undefined ?
        this.error(AppErrorCode.AUDIO_UNAVAILABLE, 'press', '钢琴音源尚未就绪') : initialized.error);
    }
    const soundId: number | undefined = this.soundIds.get(soundingMidi);
    if (soundId === undefined) {
      return failure<PianoStreamHandle>(this.error(AppErrorCode.AUDIO_UNAVAILABLE, 'press',
        '未找到对应钢琴音源'));
    }
    try {
      if (this.activeStreams.length >= MAX_PIANO_STREAMS) {
        const oldest: PianoStreamHandle | undefined = this.activeStreams.shift();
        if (oldest !== undefined) {
          await this.pool.stop(oldest.streamId);
        }
      }
      const streamId: number = await this.pool.play(soundId, {
        loop: 0,
        leftVolume: 1,
        rightVolume: 1,
        priority: 1
      });
      const key: PianoKey | undefined = buildPianoKeys()[soundingMidi - 21];
      const handle: PianoStreamHandle = {
        streamId: streamId,
        inputMidi: inputMidi,
        soundingMidi: soundingMidi,
        noteName: key === undefined ? soundingMidi.toString() : key.noteName
      };
      this.activeStreams.push(handle);
      return success<PianoStreamHandle>(handle);
    } catch (err) {
      return failure<PianoStreamHandle>(this.fromException('press', '钢琴按键播放失败', err));
    }
  }

  async releaseKey(inputMidi: number): Promise<OperationResult<void>> {
    if (this.pool === undefined) {
      return success<void>(undefined);
    }
    const streamIds: number[] = [];
    for (let index: number = this.activeStreams.length - 1; index >= 0; index--) {
      const handle: PianoStreamHandle = this.activeStreams[index];
      if (handle.inputMidi === inputMidi) {
        streamIds.push(handle.streamId);
        this.activeStreams.splice(index, 1);
      }
    }
    try {
      for (let index: number = 0; index < streamIds.length; index++) {
        await this.pool.stop(streamIds[index]);
      }
      return success<void>(undefined);
    } catch (err) {
      return failure<void>(this.fromException('releaseKey', '无法停止钢琴按键声音', err));
    }
  }

  async stopStream(streamId: number): Promise<OperationResult<void>> {
    const pool: media.SoundPool | undefined = this.pool;
    this.removeActiveStream(streamId);
    if (pool === undefined) {
      return success<void>(undefined);
    }
    try {
      await pool.stop(streamId);
      return success<void>(undefined);
    } catch (err) {
      return failure<void>(this.fromException('stopStream', '无法停止练声音符', err));
    }
  }

  async stopAll(): Promise<OperationResult<void>> {
    const pool: media.SoundPool | undefined = this.pool;
    const streamIds: number[] = this.activeStreams.map((item: PianoStreamHandle): number => item.streamId);
    this.activeStreams.splice(0, this.activeStreams.length);
    if (pool === undefined) {
      return success<void>(undefined);
    }
    let firstError: AppError | undefined;
    for (let index: number = 0; index < streamIds.length; index++) {
      try {
        await pool.stop(streamIds[index]);
      } catch (err) {
        if (firstError === undefined) {
          firstError = this.fromException('stopAll', '无法停止全部钢琴声音', err);
        }
      }
    }
    return firstError === undefined ? success<void>(undefined) : failure<void>(firstError);
  }

  async close(): Promise<OperationResult<void>> {
    this.closed = true;
    const stopped: OperationResult<void> = await this.stopAll();
    try {
      await this.releasePoolResources();
      return stopped;
    } catch (err) {
      return failure<void>(this.fromException('close', '无法释放钢琴音频资源', err));
    }
  }

  private async loadRawSound(pool: media.SoundPool, resourcePath: string): Promise<number> {
    const descriptor: resourceManager.RawFileDescriptor =
      await this.context.resourceManager.getRawFd(resourcePath);
    try {
      return await pool.load(descriptor.fd, descriptor.offset, descriptor.length);
    } finally {
      await this.context.resourceManager.closeRawFd(resourcePath);
    }
  }

  private removeActiveStream(streamId: number): void {
    for (let index: number = this.activeStreams.length - 1; index >= 0; index--) {
      if (this.activeStreams[index].streamId === streamId) {
        this.activeStreams.splice(index, 1);
      }
    }
  }

  private async releasePoolResources(): Promise<void> {
    const pool: media.SoundPool | undefined = this.pool;
    this.pool = undefined;
    const soundIds: number[] = Array.from(this.soundIds.values());
    this.soundIds.clear();
    if (pool === undefined) {
      return;
    }
    try {
      pool.off('playFinishedWithStreamId');
    } catch (_err) {
    }
    for (let index: number = 0; index < soundIds.length; index++) {
      try {
        await pool.unload(soundIds[index]);
      } catch (_err) {
      }
    }
    await pool.release();
  }

  private fromException(operation: string, message: string, err: Object): AppError {
    const businessError: BusinessError = err as BusinessError;
    return this.error(AppErrorCode.PLAYBACK, operation, message, businessError.code);
  }

  private error(code: AppErrorCode, operation: string, message: string, causeCode?: number): AppError {
    const result: AppError = {
      code: code,
      operation: operation,
      message: message,
      recoverable: true
    };
    if (causeCode !== undefined) {
      result.causeCode = causeCode;
    }
    return result;
  }
}
