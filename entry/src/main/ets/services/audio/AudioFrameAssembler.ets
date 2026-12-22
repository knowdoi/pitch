import { AudioFrame, SessionId } from '../../domain/audio/AudioFrame';

/** Converts arbitrary PCM reads into ordered detection-sized frames. */
export class AudioFrameAssembler {
  private readonly frameSampleCount: number;
  private readonly sampleRateHz: number;
  private readonly sessionId: SessionId;
  private buffer: Int16Array;
  private bufferedCount: number = 0;
  private nextSampleIndex: number;

  constructor(sessionId: SessionId, sampleRateHz: number, frameSampleCount: number, firstSampleIndex: number = 0) {
    this.sessionId = sessionId;
    this.sampleRateHz = sampleRateHz;
    this.frameSampleCount = frameSampleCount;
    this.nextSampleIndex = firstSampleIndex;
    this.buffer = new Int16Array(frameSampleCount);
  }

  push(samples: Int16Array, validSampleCount: number): AudioFrame[] {
    if (validSampleCount < 0 || validSampleCount > samples.length) {
      throw new Error('validSampleCount must be within the input buffer');
    }
    const frames: AudioFrame[] = [];
    let sourceOffset: number = 0;
    while (sourceOffset < validSampleCount) {
      const available: number = this.frameSampleCount - this.bufferedCount;
      const copyCount: number = Math.min(available, validSampleCount - sourceOffset);
      this.buffer.set(samples.subarray(sourceOffset, sourceOffset + copyCount), this.bufferedCount);
      this.bufferedCount += copyCount;
      sourceOffset += copyCount;
      if (this.bufferedCount === this.frameSampleCount) {
        frames.push(this.makeFrame(this.frameSampleCount));
        this.bufferedCount = 0;
      }
    }
    return frames;
  }

  /** Return the actual tail sample count; never pads a partial tail with zero. */
  finish(): AudioFrame | undefined {
    if (this.bufferedCount === 0) {
      return undefined;
    }
    const tail: AudioFrame = this.makeFrame(this.bufferedCount);
    this.bufferedCount = 0;
    return tail;
  }

  private makeFrame(validSampleCount: number): AudioFrame {
    const frame: AudioFrame = {
      sessionId: this.sessionId,
      firstSampleIndex: this.nextSampleIndex,
      validSampleCount: validSampleCount,
      sampleRateHz: this.sampleRateHz,
      channelCount: 1,
      samples: this.buffer.slice(0, validSampleCount)
    };
    this.nextSampleIndex += validSampleCount;
    return frame;
  }
}
