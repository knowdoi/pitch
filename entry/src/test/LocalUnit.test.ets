import { describe, it, expect } from '@ohos/hypium';
import { AudioFrame, isValidAudioFrame } from '../main/ets/domain/audio/AudioFrame';
import { isValidPitchPoint, PitchPoint } from '../main/ets/domain/pitch/PitchPoint';
import { ARCHIVE_SCHEMA_VERSION } from '../main/ets/domain/archive/ArchiveModel';
import { SCORE_SCHEMA_VERSION, Score, ScoreOrigin } from '../main/ets/domain/score/ScoreModel';
import { success } from '../main/ets/domain/common/OperationResult';

export default function localUnitTest() {
  describe('core contracts', () => {
    it('validates sample-indexed mono PCM frames', 0, () => {
      const frame: AudioFrame = {
        sessionId: 'session-1',
        firstSampleIndex: 1024,
        validSampleCount: 12,
        sampleRateHz: 22050,
        channelCount: 1,
        samples: new Int16Array(16)
      };
      expect(isValidAudioFrame(frame)).assertTrue();
      frame.validSampleCount = 17;
      expect(isValidAudioFrame(frame)).assertFalse();
    });

    it('accepts only finite, bounded pitch points', 0, () => {
      const point: PitchPoint = { sessionId: 'session-1', sampleIndex: 512, hz: 440, confidence: 0.9 };
      expect(isValidPitchPoint(point)).assertTrue();
      point.confidence = 1.1;
      expect(isValidPitchPoint(point)).assertFalse();
    });

    it('keeps explicit schema versions and typed operation results', 0, () => {
      const score: Score = {
        schemaVersion: SCORE_SCHEMA_VERSION,
        id: 'test-score',
        title: 'test',
        origin: ScoreOrigin.USER,
        bpm: 90,
        beatsPerBar: 4,
        beatUnit: 4,
        events: []
      };
      const result = success(score);
      expect(ARCHIVE_SCHEMA_VERSION).assertEqual(1);
      expect(result.ok).assertTrue();
      if (result.value !== undefined) {
        expect(result.value.id).assertEqual('test-score');
      }
    });
  });
}
