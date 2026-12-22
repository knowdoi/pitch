import { BuiltInScoreRecord, PracticeScore, PracticeScoreNode } from '../../domain/score/PracticeScoreModel';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';

const A0_MIDI: number = 21;
const C8_MIDI: number = 108;

function invalidInput(operation: string, message: string): AppError {
  const error: AppError = {
    code: AppErrorCode.INVALID_INPUT,
    message: message,
    operation: operation,
    recoverable: true
  };
  return error;
}

function naturalOffset(letter: string): number {
  switch (letter) {
    case 'C':
      return 0;
    case 'D':
      return 2;
    case 'E':
      return 4;
    case 'F':
      return 5;
    case 'G':
      return 7;
    case 'A':
      return 9;
    case 'B':
      return 11;
    default:
      return -100;
  }
}

/** Converts APK note names such as A0, C4 and #C4 into A0-based indices. */
export function noteNameToSemitoneIndex(noteName: string): number {
  if (noteName.length < 2 || noteName.length > 4) {
    return -1;
  }
  let cursor: number = 0;
  let accidental: number = 0;
  if (noteName.charAt(0) === '#') {
    accidental = 1;
    cursor = 1;
  } else if (noteName.charAt(0) === 'b') {
    accidental = -1;
    cursor = 1;
  }
  if (cursor + 1 >= noteName.length) {
    return -1;
  }
  const offset: number = naturalOffset(noteName.charAt(cursor));
  if (offset < 0) {
    return -1;
  }
  const octaveText: string = noteName.substring(cursor + 1);
  const octave: number = Number.parseInt(octaveText);
  if (!Number.isInteger(octave) || octave.toString() !== octaveText) {
    return -1;
  }
  const midi: number = (octave + 1) * 12 + offset + accidental;
  if (midi < A0_MIDI || midi > C8_MIDI) {
    return -1;
  }
  return midi - A0_MIDI;
}

export function adaptBuiltInScore(record: BuiltInScoreRecord): OperationResult<PracticeScore> {
  if (record.position <= 0 || record.musicScore.speed <= 0 || record.musicScore.paiType <= 0) {
    return failure<PracticeScore>(invalidInput('adaptBuiltInScore', '曲谱位置、速度或拍值无效'));
  }
  const nodes: PracticeScoreNode[] = [];
  for (let index: number = 0; index < record.musicScore.songData.length; index++) {
    const source = record.musicScore.songData[index];
    if (source.pai <= 0 || source.notes.length === 0) {
      return failure<PracticeScore>(invalidInput('adaptBuiltInScore', '曲谱节点时值或音名为空'));
    }
    const pitches: number[] = [];
    for (let noteIndex: number = 0; noteIndex < source.notes.length; noteIndex++) {
      const pitch: number = noteNameToSemitoneIndex(source.notes[noteIndex]);
      if (pitch < 0) {
        return failure<PracticeScore>(invalidInput('adaptBuiltInScore', '曲谱包含超出 A0-C8 的音名'));
      }
      pitches.push(pitch);
    }
    const node: PracticeScoreNode = {
      id: 'builtin-' + record.position.toString() + '-node-' + index.toString(),
      pitches: pitches,
      pai: source.pai,
      isStart: source.isStart,
      isRest: source.isRest,
      isKeep: source.isKeep
    };
    nodes.push(node);
  }
  const score: PracticeScore = {
    id: 'builtin-' + record.position.toString(),
    title: record.title,
    sourcePosition: record.position,
    defaultBpm: record.musicScore.speed,
    paiType: record.musicScore.paiType,
    nodes: nodes
  };
  return success<PracticeScore>(score);
}
