import { describe, expect, it } from '@ohos/hypium';
import {
  buildPianoKeys,
  midiToPianoIndex,
  midiToScientificNoteName,
  pianoIndexToMidi,
  pianoResourcePathForMidi,
  resolveTransposedPianoMidi
} from '../main/ets/services/piano/PianoKeyMap';

export default function pianoKeyMapTest() {
  describe('PianoKeyMap', () => {
    it('maps the confirmed A0 to C8 resource boundaries', 0, () => {
      expect(midiToPianoIndex(21)).assertEqual(1);
      expect(midiToPianoIndex(108)).assertEqual(88);
      expect(pianoIndexToMidi(1)).assertEqual(21);
      expect(pianoIndexToMidi(88)).assertEqual(108);
      expect(midiToScientificNoteName(21)).assertEqual('A0');
      expect(midiToScientificNoteName(108)).assertEqual('C8');
      expect(pianoResourcePathForMidi(21)).assertEqual('piano/p01.ogg');
      expect(pianoResourcePathForMidi(108)).assertEqual('piano/p88.ogg');
    });

    it('builds 88 unique continuous keys', 0, () => {
      const keys = buildPianoKeys();
      expect(keys.length).assertEqual(88);
      for (let index: number = 0; index < keys.length; index++) {
        expect(keys[index].index).assertEqual(index + 1);
        expect(keys[index].midi).assertEqual(21 + index);
      }
    });

    it('applies semitone transpose and rejects out of range notes', 0, () => {
      expect(resolveTransposedPianoMidi(60, 12)).assertEqual(72);
      expect(resolveTransposedPianoMidi(21, -1) === undefined).assertTrue();
      expect(resolveTransposedPianoMidi(108, 1) === undefined).assertTrue();
      expect(resolveTransposedPianoMidi(60, 0.5) === undefined).assertTrue();
      expect(midiToPianoIndex(20) === undefined).assertTrue();
      expect(pianoIndexToMidi(89) === undefined).assertTrue();
    });
  });
}
