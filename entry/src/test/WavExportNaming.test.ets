import { describe, expect, it } from '@ohos/hypium';
import {
  sanitizeWavFileStem,
  wavFileNameForCollision
} from '../main/ets/services/export/WavExportNaming';

export default function wavExportNamingTest() {
  describe('WavExportNaming', () => {
    it('removes path separators and an existing wav suffix', 0, () => {
      expect(sanitizeWavFileStem('  练习/一\\take:01.WAV  ')).assertEqual('练习_一_take_01');
    });

    it('uses a stable fallback for an empty unsafe title', 0, () => {
      expect(sanitizeWavFileStem('  ...  ')).assertEqual('知唱录音');
    });

    it('limits the stem length before adding collision suffixes', 0, () => {
      const source: string = 'a'.repeat(120);
      expect(sanitizeWavFileStem(source).length).assertEqual(80);
      expect(wavFileNameForCollision('take', 0)).assertEqual('take.wav');
      expect(wavFileNameForCollision('take', 2)).assertEqual('take (2).wav');
    });
  });
}
