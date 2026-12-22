import { describe, expect, it } from '@ohos/hypium';
import {
  buildPracticePlan,
  PracticePlanOptions,
  PracticeSequenceDirection
} from '../main/ets/domain/score/PracticePlan';
import { PracticeScore, PracticeScoreNode } from '../main/ets/domain/score/PracticeScoreModel';

function simpleScore(): PracticeScore {
  const nodes: PracticeScoreNode[] = [];
  nodes.push({ id: 'hint', pitches: [39, 43, 46], pai: 0.25, isStart: true, isRest: false, isKeep: false });
  nodes.push({ id: 'note', pitches: [39], pai: 0.25, isStart: false, isRest: false, isKeep: false });
  return { id: 'simple', title: 'simple', sourcePosition: 1, defaultBpm: 120, paiType: 0.25, nodes: nodes };
}

export default function practicePlanTest() {
  describe('PracticePlan', () => {
    it('builds ascending groups from one compiled timing source', 0, () => {
      const options: PracticePlanOptions = {
        groupCount: 3,
        direction: PracticeSequenceDirection.ASCENDING,
        bpm: 120,
        baseTransposeSemitones: 0,
        targetOctave: 1
      };
      const result = buildPracticePlan(simpleScore(), options);
      expect(result.ok).assertTrue();
      expect(result.value?.groups.length).assertEqual(3);
      expect(result.value?.groups[2].transposeSemitones).assertEqual(2);
      expect(result.value?.compiled.totalDurationMs).assertEqual(3000);
      expect(result.value?.compiled.targetSegments[1].pitchSemitone).assertEqual(52);
    });

    it('rejects a later sequence group that exceeds A0-C8', 0, () => {
      const options: PracticePlanOptions = {
        groupCount: 60,
        direction: PracticeSequenceDirection.ASCENDING,
        bpm: 120,
        baseTransposeSemitones: 0,
        targetOctave: 0
      };
      expect(buildPracticePlan(simpleScore(), options).ok).assertFalse();
    });
  });
}
