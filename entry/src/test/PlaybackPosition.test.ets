import { describe, expect, it } from '@ohos/hypium';
import {
  playbackPositionMs,
  resolvePlaybackStartSample
} from '../main/ets/services/playback/PlaybackPosition';
import { HarmonyWavPlaybackService } from '../main/ets/services/playback/HarmonyWavPlaybackService';

export default function playbackPositionTest() {
  describe('PlaybackPosition', () => {
    it('keeps a cursor with 501 ms remaining', 0, () => {
      expect(resolvePlaybackStartSample(499, 1000, 1000)).assertEqual(499);
    });

    it('restarts at exactly 500 ms remaining', 0, () => {
      expect(resolvePlaybackStartSample(500, 1000, 1000)).assertEqual(0);
    });

    it('restarts with 499 ms remaining', 0, () => {
      expect(resolvePlaybackStartSample(501, 1000, 1000)).assertEqual(0);
    });

    it('rejects invalid cursors and uses integer sample time', 0, () => {
      expect(resolvePlaybackStartSample(-1, 1000, 1000) === undefined).assertTrue();
      expect(resolvePlaybackStartSample(1001, 1000, 1000) === undefined).assertTrue();
      expect(playbackPositionMs(2205, 22050)).assertEqual(100);
      expect(new HarmonyWavPlaybackService().isPlaying()).assertFalse();
    });
  });
}
