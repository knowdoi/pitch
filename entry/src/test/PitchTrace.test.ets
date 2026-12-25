import { describe, expect, it } from '@ohos/hypium';
import { PitchPoint } from '../main/ets/domain/pitch/PitchPoint';
import {
  heldNotes, PitchCurve, pitchAtTime, pitchRatio, pitchRuns, PitchSample, shiftedTime, toPitchSamples,
  windowSeconds
} from '../main/ets/domain/timeline/PitchTrace';

function sample(time: number, midi: number, valid: boolean = true): PitchSample {
  return { time: time, midi: midi, valid: valid };
}

function detection(index: number): PitchPoint {
  return { sessionId: 'test', sampleIndex: index, hz: 440, confidence: 1 };
}

export default function pitchTraceTest() {
  describe('PitchTrace', () => {
    it('maps the full 88-key range from A0 at the bottom to C8 at the top', 0, () => {
      expect(pitchRatio(21)).assertEqual(1);
      expect(pitchRatio(108)).assertEqual(0);
      expect(pitchRatio(64.5)).assertAlmostEqual(0.5, 0.0001);
      expect(pitchRatio(20) > 1).assertTrue();
      expect(pitchRatio(109) < 0).assertTrue();
    });

    it('splits valid runs at silence and nonfinite measurements', 0, () => {
      const runs = pitchRuns([sample(0, 73), sample(0.1, 75), sample(0.2, 72, false),
        sample(0.3, 75), sample(0.4, Number.NaN), sample(0.5, 78)]);
      expect(runs.length).assertEqual(3);
      expect(runs[0].length).assertEqual(2);
      expect(runs[2][0].midi).assertEqual(78);
    });

    it('preserves a missing detector frame and covers the end of the current frame', 0, () => {
      const runs = pitchRuns(toPitchSamples([detection(512), detection(1536), detection(3584)],
        22050, 1024, 4096));
      expect(runs.length).assertEqual(2);
      expect(runs[0][0].midi).assertEqual(69);
      expect(runs[0][runs[0].length - 1].time).assertEqual(2048 / 22050);
      expect(runs[1][0].time).assertEqual(3072 / 22050);
      expect(runs[1][runs[1].length - 1].time).assertEqual(4096 / 22050);
    });

    it('measures stable notes in fractional MIDI and ignores short changes', 0, () => {
      const notes = heldNotes([sample(0, 73.1), sample(0.2, 73.2), sample(0.4, 73.15),
        sample(0.5, 76), sample(0.6, 76)]);
      expect(notes.length).assertEqual(1);
      expect(notes[0].end).assertEqual(0.4);
      expect(Math.abs(notes[0].midi - 73.15) < 0.001).assertTrue();
    });

    it('intersects the smooth curve without overshooting a local peak', 0, () => {
      const curve = new PitchCurve([sample(0, 72), sample(1, 80), sample(1.1, 75)], 0);
      expect(curve.midiAt(0)).assertEqual(72);
      expect(curve.midiAt(0.5)).assertEqual(76);
      expect(curve.midiAt(1)).assertEqual(80);
      expect(curve.second).assertEqual(80);
    });

    it('reads the live pitch under the cursor for the centred crosshair', 0, () => {
      const samples: PitchSample[] = [sample(0, 60), sample(1, 62), sample(2, 62, false),
        sample(3, 64), sample(4, 64)];
      expect(pitchAtTime(samples, 0.5)).assertEqual(61);
      expect(pitchAtTime(samples, 3.5)).assertEqual(64);
      const gap: number | undefined = pitchAtTime(samples, 2.5);
      expect(gap === undefined).assertTrue();
    });

    it('keeps the center anchored during zoom and clamps horizontal seeks', 0, () => {
      expect(windowSeconds(12, 2)).assertEqual(6);
      expect(windowSeconds(12, 100)).assertEqual(0.5);
      expect(windowSeconds(12, 0.01)).assertEqual(120);
      expect(shiftedTime(6, 0, 300, 6, 12)).assertEqual(6);
      expect(shiftedTime(6, 50, 300, 12, 12)).assertEqual(8);
      expect(shiftedTime(6, -200, 300, 12, 12)).assertEqual(0);
      expect(shiftedTime(6, 200, 300, 12, 12)).assertEqual(12);
    });
  });
}
