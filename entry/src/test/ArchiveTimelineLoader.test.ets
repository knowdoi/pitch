import { describe, expect, it } from '@ohos/hypium';
import { parseArchivePitchLine } from '../main/ets/services/archive/ArchiveTimelineLoader';

export default function archiveTimelineLoaderTest() {
  describe('ArchiveTimelineLoader', () => {
    it('parses a valid versioned pitch point', 0, () => {
      const parsed = parseArchivePitchLine(
        '{"version":1,"sessionId":"session-1","sampleIndex":22050,"hz":440,"confidence":0.9}',
        44100, -1);
      expect(parsed !== undefined).assertTrue();
      expect(parsed?.point.sessionId).assertEqual('session-1');
      expect(parsed?.point.sampleIndex).assertEqual(22050);
      expect(parsed?.point.hz).assertEqual(440);
    });

    it('rejects out-of-order, out-of-range and malformed pitch points', 0, () => {
      expect(parseArchivePitchLine(
        '{"version":1,"sessionId":"session-1","sampleIndex":99,"hz":440,"confidence":1}',
        1000, 100) === undefined).assertTrue();
      expect(parseArchivePitchLine(
        '{"version":1,"sessionId":"session-1","sampleIndex":1001,"hz":440,"confidence":1}',
        1000, -1) === undefined).assertTrue();
      expect(parseArchivePitchLine(
        '{"version":2,"sessionId":"session-1","sampleIndex":1,"hz":440,"confidence":1}',
        1000, -1) === undefined).assertTrue();
    });
  });
}
