import { describe, expect, it } from '@ohos/hypium';
import { PCM16_WAV_HEADER_SIZE } from '../main/ets/domain/archive/Pcm16Wav';
import { resolveRecoverableWorkingSampleCount } from
  '../main/ets/services/archive/WorkingRecordingRecoveryService';
import {
  isSafeWorkingRecordingSessionId,
  parseWorkingRecordingMarkerJson,
  WorkingRecordingMarkerState
} from '../main/ets/services/archive/WorkingRecordingMarkerService';

export default function workingRecordingRecoveryTest() {
  describe('Working recording recovery', () => {
    it('derives complete mono PCM16 samples from an interrupted WAV length', 0, () => {
      expect(resolveRecoverableWorkingSampleCount(PCM16_WAV_HEADER_SIZE + 2000)).assertEqual(1000);
      expect(resolveRecoverableWorkingSampleCount(PCM16_WAV_HEADER_SIZE + 1)).assertEqual(-1);
      expect(resolveRecoverableWorkingSampleCount(PCM16_WAV_HEADER_SIZE - 1)).assertEqual(-1);
    });

    it('accepts only a versioned and typed recovery marker', 0, () => {
      const marker = parseWorkingRecordingMarkerJson(
        '{"schemaVersion":1,"sessionId":"session-1","sampleRateHz":22050,' +
        '"createdAtEpochMs":1,"updatedAtEpochMs":2,"state":"ACTIVE"}');
      expect(marker !== undefined).assertTrue();
      expect(marker?.state).assertEqual(WorkingRecordingMarkerState.ACTIVE);
      expect(parseWorkingRecordingMarkerJson(
        '{"schemaVersion":2,"sessionId":"session-1","sampleRateHz":22050,' +
        '"createdAtEpochMs":1,"updatedAtEpochMs":2,"state":"ACTIVE"}') === undefined).assertTrue();
      expect(isSafeWorkingRecordingSessionId('capture-123-1')).assertTrue();
      expect(isSafeWorkingRecordingSessionId('../capture-123-1')).assertFalse();
      expect(parseWorkingRecordingMarkerJson(
        '{"schemaVersion":1,"sessionId":"../session-1","sampleRateHz":22050,' +
        '"createdAtEpochMs":1,"updatedAtEpochMs":2,"state":"ACTIVE"}') === undefined).assertTrue();
    });
  });
}
