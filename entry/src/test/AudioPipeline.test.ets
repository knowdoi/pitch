import { describe, it, expect } from '@ohos/hypium';
import { AudioFrame } from '../main/ets/domain/audio/AudioFrame';
import { AudioFrameAssembler } from '../main/ets/services/audio/AudioFrameAssembler';
import { PitchDetector } from '../main/ets/services/audio/PitchDetector';
import { frequencyToScientificNoteName } from '../main/ets/services/audio/PitchFormatter';

function makeToneFrame(frequencyHz: number, firstSampleIndex: number = 0): AudioFrame {
  const sampleRateHz: number = 22050;
  const sampleCount: number = 1024;
  const samples: Int16Array = new Int16Array(sampleCount);
  for (let i = 0; i < sampleCount; i++) {
    samples[i] = Math.round(Math.sin(2 * Math.PI * frequencyHz * i / sampleRateHz) * 11468);
  }
  const frame: AudioFrame = {
    sessionId: 'fixture-session',
    firstSampleIndex: firstSampleIndex,
    validSampleCount: sampleCount,
    sampleRateHz: sampleRateHz,
    channelCount: 1,
    samples: samples
  };
  return frame;
}

export default function audioPipelineTest() {
  describe('AudioFrameAssembler', () => {
    it('continues from the last recorded sample after multiple pauses without inserting silence', 0, () => {
      const assembler = new AudioFrameAssembler('resume', 22050, 4);
      assembler.push(new Int16Array([1, 2, 3]), 3);
      const first = assembler.finish();
      expect(first?.validSampleCount).assertEqual(3);
      expect(assembler.finish() === undefined).assertTrue();
      const resumed = assembler.push(new Int16Array([4, 5, 6, 7, 8]), 5);
      expect(resumed[0].sessionId).assertEqual('resume');
      expect(resumed[0].firstSampleIndex).assertEqual(3);
      expect(resumed[0].samples[0]).assertEqual(4);
      expect(assembler.finish()?.firstSampleIndex).assertEqual(7);
      assembler.push(new Int16Array([9, 10]), 2);
      const last = assembler.finish();
      expect(last?.firstSampleIndex).assertEqual(8);
      expect(last?.validSampleCount).assertEqual(2);
      expect(assembler.finish() === undefined).assertTrue();
    });

    it('assembles ordered frames and preserves a short tail without padding', 0, () => {
      const assembler: AudioFrameAssembler = new AudioFrameAssembler('session-a', 22050, 4);
      const input: Int16Array = new Int16Array([1, 2, 3, 4, 5, 6, 7]);
      const fullFrames = assembler.push(input, input.length);
      expect(fullFrames.length).assertEqual(1);
      expect(fullFrames[0].firstSampleIndex).assertEqual(0);
      expect(fullFrames[0].validSampleCount).assertEqual(4);
      const tail = assembler.finish();
      expect(tail?.firstSampleIndex).assertEqual(4);
      expect(tail?.validSampleCount).assertEqual(3);
      expect(tail?.samples.length).assertEqual(3);
    });
  });

  describe('PitchDetector', () => {
    it('formats valid frequencies as scientific note names', 0, () => {
      expect(frequencyToScientificNoteName(440)).assertEqual('A4');
      expect(frequencyToScientificNoteName(261.6256)).assertEqual('C4');
      expect(frequencyToScientificNoteName(0)).assertEqual('--');
    });

    it('returns no pitch for silence and relative level zero', 0, () => {
      const samples: Int16Array = new Int16Array(1024);
      const frame: AudioFrame = {
        sessionId: 'silent',
        firstSampleIndex: 0,
        validSampleCount: samples.length,
        sampleRateHz: 22050,
        channelCount: 1,
        samples: samples
      };
      const result = new PitchDetector().detect(frame, 0);
      expect(result.relativeLevel).assertEqual(0);
      expect(result.pitchPoint === undefined).assertTrue();
    });

    it('detects stable 110 to 1760 Hz fixture tones within pitch tolerance', 0, () => {
      const detector: PitchDetector = new PitchDetector();
      const frequencies: number[] = [110, 220, 440, 880, 1760];
      const expectedSemitones: number[] = [25, 37, 49, 61, 73];
      for (let i = 0; i < frequencies.length; i++) {
        let validCount: number = 0;
        let absoluteErrors: number[] = [];
        for (let frameIndex = 0; frameIndex < 10; frameIndex++) {
          const frame: AudioFrame = makeToneFrame(frequencies[i], frameIndex * 1024);
          const result = detector.detect(frame, 0);
          if (result.pitchPoint !== undefined) {
            validCount++;
            const pitchSemitone: number = 69 + 12 * Math.log2(result.pitchPoint.hz / 440) - 20;
            absoluteErrors.push(Math.abs(pitchSemitone - expectedSemitones[i]));
          }
        }
        expect(validCount >= 9).assertTrue();
        absoluteErrors.sort((a: number, b: number) => a - b);
        expect(absoluteErrors[Math.floor(absoluteErrors.length / 2)] <= 0.1).assertTrue();
        expect(absoluteErrors[Math.floor(absoluteErrors.length * 0.95)] <= 0.25).assertTrue();
      }
    });

    it('uses the original relative level normalization', 0, () => {
      const samples: Int16Array = new Int16Array(1024);
      for (let i = 0; i < samples.length; i++) {
        samples[i] = i % 2 === 0 ? 16384 : -16384;
      }
      const level: number = new PitchDetector().calculateRelativeLevel(samples, samples.length);
      expect(Math.abs(level - 90.9691) < 0.0001).assertTrue();
    });
  });
}
