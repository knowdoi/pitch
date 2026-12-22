import { AudioFrame } from '../../domain/audio/AudioFrame';
import { PitchPoint } from '../../domain/pitch/PitchPoint';

export interface PitchDetectionResult {
  relativeLevel: number;
  pitchPoint?: PitchPoint;
  confidence: number;
  detectedFrequencyHz: number;
}

/**
 * Fast-YIN-shaped detector using the YIN difference function and cumulative
 * mean normalized difference. This is intentionally deterministic and has no
 * platform/audio-device dependency so fixtures can drive it directly.
 */
export class PitchDetector {
  private readonly threshold: number = 0.2;
  private readonly minFrequencyHz: number = 27;
  private readonly maxFrequencyHz: number = 4586;

  detect(frame: AudioFrame, receiveThreshold: number): PitchDetectionResult {
    const result: PitchDetectionResult = {
      relativeLevel: this.calculateRelativeLevel(frame.samples, frame.validSampleCount),
      confidence: 0,
      detectedFrequencyHz: 0
    };
    if (result.relativeLevel < receiveThreshold || frame.validSampleCount < 64) {
      return result;
    }

    const maxTau = Math.min(511, frame.validSampleCount - 2);
    const difference: Float64Array = new Float64Array(maxTau + 1);
    difference[0] = 0;

    for (let tau = 1; tau <= maxTau; tau++) {
      let sum: number = 0;
      const end: number = frame.validSampleCount - tau;
      for (let i = 0; i < end; i++) {
        const delta: number = frame.samples[i] - frame.samples[i + tau];
        sum += delta * delta;
      }
      difference[tau] = sum;
    }

    const normalized: Float64Array = new Float64Array(maxTau + 1);
    normalized[0] = 1;
    let runningSum: number = 0;
    for (let tau = 1; tau <= maxTau; tau++) {
      runningSum += difference[tau];
      normalized[tau] = runningSum > 0 ? difference[tau] * tau / runningSum : 1;
    }

    let candidate: number = -1;
    for (let tau = 2; tau <= maxTau; tau++) {
      if (normalized[tau] < this.threshold) {
        candidate = tau;
        while (candidate < maxTau && normalized[candidate + 1] < normalized[candidate]) {
          candidate++;
        }
        break;
      }
    }
    if (candidate < 0) {
      return result;
    }

    const refinedTau: number = this.refinePeriod(normalized, candidate, maxTau);
    if (refinedTau <= 0) {
      return result;
    }
    const frequencyHz: number = frame.sampleRateHz / refinedTau;
    const confidence: number = Math.max(0, Math.min(1, 1 - normalized[candidate]));
    if (frequencyHz < this.minFrequencyHz || frequencyHz > this.maxFrequencyHz) {
      return result;
    }

    const point: PitchPoint = {
      sessionId: frame.sessionId,
      sampleIndex: frame.firstSampleIndex + Math.floor(frame.validSampleCount / 2),
      hz: frequencyHz,
      confidence: confidence
    };
    result.pitchPoint = point;
    result.confidence = confidence;
    result.detectedFrequencyHz = frequencyHz;
    return result;
  }

  calculateRelativeLevel(samples: Int16Array, validSampleCount: number): number {
    if (validSampleCount <= 0) {
      return 0;
    }
    let squareSum: number = 0;
    for (let i = 0; i < validSampleCount; i++) {
      const sample: number = samples[i];
      squareSum += sample * sample;
    }
    const rms: number = Math.sqrt(squareSum / (2 * validSampleCount));
    if (rms <= 0) {
      return 0;
    }
    return 100 + 20 * Math.log10(rms / 32768);
  }

  private refinePeriod(values: Float64Array, tau: number, maxTau: number): number {
    if (tau <= 1 || tau >= maxTau) {
      return tau;
    }
    const left: number = values[tau - 1];
    const center: number = values[tau];
    const right: number = values[tau + 1];
    const denominator: number = 2 * (2 * center - right - left);
    if (Math.abs(denominator) < 1e-12) {
      return tau;
    }
    const offset: number = (right - left) / denominator;
    if (!Number.isFinite(offset) || Math.abs(offset) > 1) {
      return tau;
    }
    return tau + offset;
  }
}
