import { describe, expect, it } from '@ohos/hypium';
import {
  applyTriplet,
  cloneScore,
  createEmptyUserScore,
  decodeUserScoreJson,
  encodeUserScoreJson,
  insertEvents,
  makeEditorEvent,
  pitchForDegree,
  replaceSelection,
  ScoreUndoStack,
  validateUserScore
} from '../main/ets/domain/score/MusicEditorModel';
import { Score, ScoreEvent } from '../main/ets/domain/score/ScoreModel';
import { buildUserScorePracticePlan, PracticePlanOptions, PracticeSequenceDirection } from '../main/ets/domain/score/PracticePlan';

export default function musicEditorModelTest() {
  describe('MusicEditorModel', () => {
    it('maps numbered notation and persists stable event ids', 0, () => {
      expect(pitchForDegree('C', 1, 0, 0)).assertEqual(39);
      expect(pitchForDegree('D', 1, 0, 0)).assertEqual(41);
      expect(pitchForDegree('C', 7, 1, 1)).assertEqual(63);
      const score: Score = createEmptyUserScore('score-1', '练习', 1);
      const first = makeEditorEvent('event-a', 1, 'C', 1);
      const rest = makeEditorEvent('event-b', 0, 'C', 0.5);
      expect(first.ok).assertTrue();
      expect(rest.ok).assertTrue();
      if (first.value === undefined || rest.value === undefined) {
        return;
      }
      const inserted = insertEvents(score, 0, [first.value, rest.value]);
      expect(inserted.ok).assertTrue();
      expect(inserted.value?.events[1].startBeat).assertEqual(1);
      const encoded: string | undefined = encodeUserScoreJson(inserted.value as Score);
      expect(encoded === undefined).assertFalse();
      const decoded = decodeUserScoreJson(encoded as string);
      expect(decoded.value?.events[0].id).assertEqual('event-a');
      expect(decoded.value?.events[1].id).assertEqual('event-b');
    });

    it('copies, replaces, triplet-groups and undoes immutable snapshots', 0, () => {
      let score: Score = createEmptyUserScore('score-2', '三连音', 1);
      const events: ScoreEvent[] = [];
      for (let index: number = 0; index < 3; index++) {
        const made = makeEditorEvent('event-' + index.toString(), index + 1, 'C', 1);
        if (made.value !== undefined) {
          events.push(made.value);
        }
      }
      score = insertEvents(score, 0, events).value as Score;
      const history = new ScoreUndoStack(2);
      history.push(score);
      const triplet = applyTriplet(score, { startIndex: 0, endIndex: 2 }, 'triplet-a');
      expect(triplet.ok).assertTrue();
      expect(triplet.value?.events[0].durationBeats).assertEqual(2 / 3);
      const replacement = makeEditorEvent('replacement', 7, 'C', 2);
      const replaced = replaceSelection(triplet.value as Score, { startIndex: 1, endIndex: 2 },
        [replacement.value as ScoreEvent]);
      expect(replaced.value?.events.length).assertEqual(2);
      expect(history.pop()?.events.length).assertEqual(3);
      expect(cloneScore(score).events[0] === score.events[0]).assertFalse();
    });

    it('validates ties and compiles user scores into multi-group practice', 0, () => {
      let score: Score = createEmptyUserScore('score-3', '连线', 1);
      const first = makeEditorEvent('a', 1, 'C', 1).value as ScoreEvent;
      const second = makeEditorEvent('b', 1, 'C', 1).value as ScoreEvent;
      second.tieFromPrevious = true;
      score = insertEvents(score, 0, [first, second]).value as Score;
      expect(validateUserScore(score).ok).assertTrue();
      const options: PracticePlanOptions = {
        groupCount: 2,
        direction: PracticeSequenceDirection.ASCENDING,
        bpm: 120,
        baseTransposeSemitones: 0,
        targetOctave: 0
      };
      const plan = buildUserScorePracticePlan(score, options);
      expect(plan.ok).assertTrue();
      expect(plan.value?.groups.length).assertEqual(2);
      expect(plan.value?.compiled.totalDurationMs).assertEqual(2000);
      expect(plan.value?.compiled.targetSegments.length).assertEqual(2);
    });

    it('gives a single grace note 30 percent without changing total duration', 0, () => {
      let score: Score = createEmptyUserScore('score-4', '倚音', 1);
      const event = makeEditorEvent('main', 3, 'C', 1).value as ScoreEvent;
      event.gracePitchSemitone = 41;
      score = insertEvents(score, 0, [event]).value as Score;
      const options: PracticePlanOptions = {
        groupCount: 1,
        direction: PracticeSequenceDirection.NONE,
        bpm: 60,
        baseTransposeSemitones: 0,
        targetOctave: 0
      };
      const plan = buildUserScorePracticePlan(score, options);
      expect(plan.value?.compiled.totalDurationMs).assertEqual(1000);
      expect(plan.value?.compiled.audioEvents.length).assertEqual(2);
      expect(plan.value?.compiled.audioEvents[0].durationMs).assertEqual(300);
      expect(plan.value?.compiled.audioEvents[1].durationMs).assertEqual(700);
    });
  });
}
