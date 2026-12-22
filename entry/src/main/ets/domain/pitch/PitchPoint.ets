import { SessionId } from '../audio/AudioFrame';

/** Valid detected pitch only. Silence and rejected frames have no PitchPoint. */
export interface PitchPoint {
  sessionId: SessionId;
  sampleIndex: number;
  hz: number;
  confidence: number;
}

export function isValidPitchPoint(point: PitchPoint): boolean {
  return point.sessionId.length > 0 &&
    Number.isInteger(point.sampleIndex) &&
    point.sampleIndex >= 0 &&
    Number.isFinite(point.hz) &&
    point.hz > 0 &&
    Number.isFinite(point.confidence) &&
    point.confidence >= 0 &&
    point.confidence <= 1;
}
