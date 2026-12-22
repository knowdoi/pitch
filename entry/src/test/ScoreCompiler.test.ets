import { describe, expect, it } from '@ohos/hypium';
import { CompiledScore, SCORE_SCHEMA_VERSION, Score, ScoreEvent, ScoreEventKind, ScoreOrigin } from '../main/ets/domain/score/ScoreModel';
import { PracticeScore, PracticeScoreNode } from '../main/ets/domain/score/PracticeScoreModel';
import { noteNameToSemitoneIndex } from '../main/ets/services/score/BuiltInScoreAdapter';
import { ScoreCompiler } from '../main/ets/services/score/ScoreCompiler';

function song19(): PracticeScore {
  const nodes: PracticeScoreNode[] = [];
  const hint: PracticeScoreNode = { id: '19-0', pitches: [39, 43, 46], pai: 0.5, isStart: true, isRest: false, isKeep: false };
  const c1: PracticeScoreNode = { id: '19-1', pitches: [39], pai: 0.25, isStart: false, isRest: false, isKeep: false };
  const e: PracticeScoreNode = { id: '19-2', pitches: [43], pai: 0.25, isStart: false, isRest: false, isKeep: false };
  const g: PracticeScoreNode = { id: '19-3', pitches: [46], pai: 0.25, isStart: false, isRest: false, isKeep: false };
  const e2: PracticeScoreNode = { id: '19-4', pitches: [43], pai: 0.25, isStart: false, isRest: false, isKeep: false };
  const c2: PracticeScoreNode = { id: '19-5', pitches: [39], pai: 0.25, isStart: false, isRest: false, isKeep: false };
  const rest: PracticeScoreNode = { id: '19-6', pitches: [39], pai: 0.25, isStart: false, isRest: true, isKeep: false };
  nodes.push(hint, c1, e, g, e2, c2, rest);
  const score: PracticeScore = { id: 'builtin-19', title: '练声 - 大调短琶音上下行', sourcePosition: 19, defaultBpm: 90, paiType: 0.25, nodes: nodes };
  return score;
}

function editorExample(): Score {
  const events: ScoreEvent[] = [];
  const durations: number[] = [1.5, 1 / 3, 1 / 3, 1 / 3, 1, 1, 1];
  for (let index: number = 0; index < durations.length; index++) {
    const event: ScoreEvent = {
      id: 'editor-' + index.toString(),
      kind: ScoreEventKind.NOTE,
      startBeat: 0,
      durationBeats: durations[index],
      pitchSemitone: 39 + index
    };
    events.push(event);
  }
  const score: Score = {
    schemaVersion: SCORE_SCHEMA_VERSION,
    id: 'editor-golden',
    title: 'editor-golden',
    origin: ScoreOrigin.USER,
    bpm: 120,
    beatsPerBar: 4,
    beatUnit: 4,
    events: events
  };
  return score;
}

export default function scoreCompilerTest() {
  describe('ScoreCompiler', () => {
    it('maps the full A0-C8 note-name range', 0, () => {
      expect(noteNameToSemitoneIndex('A0')).assertEqual(0);
      expect(noteNameToSemitoneIndex('C4')).assertEqual(39);
      expect(noteNameToSemitoneIndex('#C4')).assertEqual(40);
      expect(noteNameToSemitoneIndex('C8')).assertEqual(87);
      expect(noteNameToSemitoneIndex('D8')).assertEqual(-1);
    });

    it('compiles song 19 from one shared accompaniment and target timeline', 0, () => {
      const result = new ScoreCompiler().compilePractice(song19(), 90, 0);
      expect(result.ok).assertTrue();
      if (result.value === undefined) {
        return;
      }
      const compiled: CompiledScore = result.value;
      expect(compiled.totalDurationMs).assertEqual(5328);
      expect(compiled.audioEvents[0].durationMs).assertEqual(1332);
      expect(compiled.audioEvents[0].kind).assertEqual(ScoreEventKind.CHORD_HINT);
      expect(compiled.targetSegments[0].startMs).assertEqual(1332);
      expect(compiled.targetSegments[0].pitchSemitone).assertEqual(39);
      expect(compiled.audioEvents[6].startMs).assertEqual(4662);
      expect(compiled.audioEvents[6].kind).assertEqual(ScoreEventKind.REST);
    });

    it('uses per-item flooring for the 120 BPM editor example', 0, () => {
      const result = new ScoreCompiler().compile(editorExample(), 120, 0);
      expect(result.ok).assertTrue();
      if (result.value === undefined) {
        return;
      }
      expect(result.value.audioEvents[0].durationMs).assertEqual(750);
      expect(result.value.audioEvents[1].durationMs).assertEqual(166);
      expect(result.value.totalDurationMs).assertEqual(2748);
    });

    it('rejects transposition beyond the 88-key range before playback', 0, () => {
      const result = new ScoreCompiler().compilePractice(song19(), 90, -40);
      expect(result.ok).assertFalse();
    });

    it('rejects a practice tie whose pitch differs from the preceding note', 0, () => {
      const nodes: PracticeScoreNode[] = [];
      nodes.push({ id: 'note', pitches: [39], pai: 0.25, isStart: false, isRest: false, isKeep: false });
      nodes.push({ id: 'tie', pitches: [40], pai: 0.25, isStart: false, isRest: false, isKeep: true });
      const score: PracticeScore = {
        id: 'bad-tie', title: 'bad-tie', sourcePosition: 1, defaultBpm: 90, paiType: 0.25, nodes: nodes
      };
      expect(new ScoreCompiler().compilePractice(score, 90, 0).ok).assertFalse();
    });
  });
}
