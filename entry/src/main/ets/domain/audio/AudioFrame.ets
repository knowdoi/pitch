export type SessionId = string;

/**
 * A PCM16 capture block. firstSampleIndex is the absolute index within the
 * session; validSampleCount excludes any unused capacity in samples.
 */
export interface AudioFrame {
  sessionId: SessionId;
  firstSampleIndex: number;
  validSampleCount: number;
  sampleRateHz: number;
  channelCount: number;
  samples: Int16Array;
}

export function isValidAudioFrame(frame: AudioFrame): boolean {
  return frame.sessionId.length > 0 &&
    Number.isInteger(frame.firstSampleIndex) &&
    frame.firstSampleIndex >= 0 &&
    Number.isInteger(frame.validSampleCount) &&
    frame.validSampleCount > 0 &&
    frame.validSampleCount <= frame.samples.length &&
    Number.isInteger(frame.sampleRateHz) &&
    frame.sampleRateHz > 0 &&
    frame.channelCount === 1;
}
