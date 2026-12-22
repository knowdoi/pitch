import { AppError, AppErrorCode, failure, OperationResult, success } from '../common/OperationResult';
import {
  SCORE_SCHEMA_VERSION,
  Score,
  ScoreEvent,
  ScoreEventKind,
  ScoreOrigin
} from './ScoreModel';

export const EDITOR_LOWEST_PITCH: number = 0;
export const EDITOR_HIGHEST_PITCH: number = 87;
export const EDITOR_DEFAULT_PITCH: number = 39;
export const EDITOR_UNDO_LIMIT: number = 100;

const DEGREE_OFFSETS: number[] = [0, 0, 2, 4, 5, 7, 9, 11];
const KEY_NAMES: string[] = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'];

export interface ScoreSelection {
  startIndex: number;
  endIndex: number;
}

function editorError(operation: string, message: string): AppError {
  return {
    code: AppErrorCode.INVALID_INPUT,
    operation: operation,
    message: message,
    recoverable: true
  };
}

export function cloneScoreEvent(source: ScoreEvent): ScoreEvent {
  const event: ScoreEvent = {
    id: source.id,
    kind: source.kind,
    startBeat: source.startBeat,
    durationBeats: source.durationBeats
  };
  if (source.pitchSemitone !== undefined) {
    event.pitchSemitone = source.pitchSemitone;
  }
  if (source.scaleDegree !== undefined) {
    event.scaleDegree = source.scaleDegree;
  }
  if (source.octaveOffset !== undefined) {
    event.octaveOffset = source.octaveOffset;
  }
  if (source.accidental !== undefined) {
    event.accidental = source.accidental;
  }
  if (source.tieFromPrevious !== undefined) {
    event.tieFromPrevious = source.tieFromPrevious;
  }
  if (source.tupletGroupId !== undefined) {
    event.tupletGroupId = source.tupletGroupId;
  }
  if (source.dotted !== undefined) {
    event.dotted = source.dotted;
  }
  if (source.gracePitchSemitone !== undefined) {
    event.gracePitchSemitone = source.gracePitchSemitone;
  }
  return event;
}

export function cloneScore(source: Score): Score {
  const score: Score = {
    schemaVersion: source.schemaVersion,
    id: source.id,
    title: source.title,
    origin: source.origin,
    bpm: source.bpm,
    beatsPerBar: source.beatsPerBar,
    beatUnit: source.beatUnit,
    events: source.events.map((event: ScoreEvent): ScoreEvent => cloneScoreEvent(event))
  };
  if (source.sourcePosition !== undefined) {
    score.sourcePosition = source.sourcePosition;
  }
  if (source.keySignature !== undefined) {
    score.keySignature = source.keySignature;
  }
  if (source.createdAtEpochMs !== undefined) {
    score.createdAtEpochMs = source.createdAtEpochMs;
  }
  if (source.updatedAtEpochMs !== undefined) {
    score.updatedAtEpochMs = source.updatedAtEpochMs;
  }
  return score;
}

export function createEmptyUserScore(id: string, title: string, nowEpochMs: number): Score {
  return {
    schemaVersion: SCORE_SCHEMA_VERSION,
    id: id,
    title: title,
    origin: ScoreOrigin.USER,
    bpm: 90,
    beatsPerBar: 4,
    beatUnit: 4,
    keySignature: 'C',
    createdAtEpochMs: nowEpochMs,
    updatedAtEpochMs: nowEpochMs,
    events: []
  };
}

export function keyPitchClass(keySignature: string): number {
  const index: number = KEY_NAMES.indexOf(keySignature);
  return index < 0 ? 0 : index;
}

export function pitchForDegree(keySignature: string, degree: number, octaveOffset: number,
  accidental: number): number | undefined {
  if (!Number.isInteger(degree) || degree < 1 || degree > 7 ||
    !Number.isInteger(octaveOffset) || octaveOffset < -3 || octaveOffset > 3 ||
    !Number.isInteger(accidental) || accidental < -2 || accidental > 2) {
    return undefined;
  }
  const pitch: number = EDITOR_DEFAULT_PITCH + keyPitchClass(keySignature) + DEGREE_OFFSETS[degree] +
    octaveOffset * 12 + accidental;
  return pitch >= EDITOR_LOWEST_PITCH && pitch <= EDITOR_HIGHEST_PITCH ? pitch : undefined;
}

export function normalizeScoreTimeline(source: Score): Score {
  const score: Score = cloneScore(source);
  let cursorBeat: number = 0;
  for (let index: number = 0; index < score.events.length; index++) {
    score.events[index].startBeat = cursorBeat;
    cursorBeat += score.events[index].durationBeats;
  }
  return score;
}

export function makeEditorEvent(id: string, degree: number, keySignature: string,
  durationBeats: number, octaveOffset: number = 0, accidental: number = 0): OperationResult<ScoreEvent> {
  if (!Number.isFinite(durationBeats) || durationBeats <= 0) {
    return failure<ScoreEvent>(editorError('makeEditorEvent', '音符时值必须大于 0'));
  }
  if (degree === 0) {
    return success<ScoreEvent>({
      id: id,
      kind: ScoreEventKind.REST,
      startBeat: 0,
      durationBeats: durationBeats,
      scaleDegree: 0,
      octaveOffset: 0,
      accidental: 0
    });
  }
  const pitch: number | undefined = pitchForDegree(keySignature, degree, octaveOffset, accidental);
  if (pitch === undefined) {
    return failure<ScoreEvent>(editorError('makeEditorEvent', '音高超出 A0–C8 或简谱参数无效'));
  }
  return success<ScoreEvent>({
    id: id,
    kind: ScoreEventKind.NOTE,
    startBeat: 0,
    durationBeats: durationBeats,
    pitchSemitone: pitch,
    scaleDegree: degree,
    octaveOffset: octaveOffset,
    accidental: accidental
  });
}

export function replaceSelection(score: Score, selection: ScoreSelection,
  replacement: ScoreEvent[]): OperationResult<Score> {
  const start: number = Math.min(selection.startIndex, selection.endIndex);
  const end: number = Math.max(selection.startIndex, selection.endIndex);
  if (start < 0 || end >= score.events.length || start > end) {
    return failure<Score>(editorError('replaceSelection', '选区无效'));
  }
  const next: Score = cloneScore(score);
  const clonedReplacement: ScoreEvent[] = replacement.map(
    (event: ScoreEvent): ScoreEvent => cloneScoreEvent(event));
  next.events.splice(start, end - start + 1, ...clonedReplacement);
  return success<Score>(normalizeScoreTimeline(next));
}

export function insertEvents(score: Score, insertIndex: number,
  events: ScoreEvent[]): OperationResult<Score> {
  if (insertIndex < 0 || insertIndex > score.events.length || events.length === 0) {
    return failure<Score>(editorError('insertEvents', '插入位置或音符无效'));
  }
  const next: Score = cloneScore(score);
  const copied: ScoreEvent[] = events.map((event: ScoreEvent): ScoreEvent => cloneScoreEvent(event));
  next.events.splice(insertIndex, 0, ...copied);
  return success<Score>(normalizeScoreTimeline(next));
}

export function applyTriplet(score: Score, selection: ScoreSelection,
  groupId: string): OperationResult<Score> {
  const start: number = Math.min(selection.startIndex, selection.endIndex);
  const end: number = Math.max(selection.startIndex, selection.endIndex);
  if (end - start + 1 !== 3 || start < 0 || end >= score.events.length) {
    return failure<Score>(editorError('applyTriplet', '三连音必须恰好选择连续 3 个音符或休止符'));
  }
  const next: Score = cloneScore(score);
  const baseDuration: number = next.events[start].durationBeats;
  if (baseDuration <= 0 || next.events[start + 1].durationBeats !== baseDuration ||
    next.events[start + 2].durationBeats !== baseDuration) {
    return failure<Score>(editorError('applyTriplet', '三连音的 3 个事件必须具有相同时值'));
  }
  for (let index: number = start; index <= end; index++) {
    next.events[index].durationBeats = baseDuration * 2 / 3;
    next.events[index].tupletGroupId = groupId;
  }
  return success<Score>(normalizeScoreTimeline(next));
}

export function validateUserScore(score: Score, allowEmpty: boolean = false): OperationResult<Score> {
  if (score.schemaVersion !== SCORE_SCHEMA_VERSION || score.origin !== ScoreOrigin.USER ||
    score.id.trim().length === 0 || score.title.trim().length === 0) {
    return failure<Score>(editorError('validateUserScore', '曲谱标识、标题或版本无效'));
  }
  if (!Number.isInteger(score.bpm) || score.bpm < 20 || score.bpm > 400 ||
    !Number.isInteger(score.beatsPerBar) || score.beatsPerBar < 1 || score.beatsPerBar > 16 ||
    ![2, 4, 8, 16].includes(score.beatUnit)) {
    return failure<Score>(editorError('validateUserScore', '速度或拍号无效'));
  }
  if (score.events.length === 0 && !allowEmpty) {
    return failure<Score>(editorError('validateUserScore', '曲谱至少需要一个音符或休止符'));
  }
  const ids: Set<string> = new Set<string>();
  let cursorBeat: number = 0;
  for (let index: number = 0; index < score.events.length; index++) {
    const event: ScoreEvent = score.events[index];
    if (event.id.trim().length === 0 || ids.has(event.id) ||
      !Number.isFinite(event.durationBeats) || event.durationBeats <= 0 ||
      !Number.isFinite(event.startBeat) || Math.abs(event.startBeat - cursorBeat) > 0.000001) {
      return failure<Score>(editorError('validateUserScore', '曲谱事件 ID、时值或时间线无效'));
    }
    ids.add(event.id);
    if (event.kind === ScoreEventKind.NOTE) {
      if (event.pitchSemitone === undefined || !Number.isInteger(event.pitchSemitone) ||
        event.pitchSemitone < EDITOR_LOWEST_PITCH || event.pitchSemitone > EDITOR_HIGHEST_PITCH) {
        return failure<Score>(editorError('validateUserScore', '音符超出 A0–C8'));
      }
    } else if (event.kind !== ScoreEventKind.REST && event.kind !== ScoreEventKind.CHORD_HINT) {
      return failure<Score>(editorError('validateUserScore', '曲谱包含不支持的事件类型'));
    }
    if (event.tieFromPrevious === true) {
      if (index === 0 || event.kind !== ScoreEventKind.NOTE ||
        score.events[index - 1].kind !== ScoreEventKind.NOTE ||
        score.events[index - 1].pitchSemitone !== event.pitchSemitone) {
        return failure<Score>(editorError('validateUserScore', '连线必须连接前后两个同音高音符'));
      }
      if (event.gracePitchSemitone !== undefined) {
        return failure<Score>(editorError('validateUserScore', '连线延续音不能同时设置倚音'));
      }
    }
    if (event.gracePitchSemitone !== undefined &&
      (!Number.isInteger(event.gracePitchSemitone) || event.gracePitchSemitone < EDITOR_LOWEST_PITCH ||
        event.gracePitchSemitone > EDITOR_HIGHEST_PITCH || event.kind !== ScoreEventKind.NOTE)) {
      return failure<Score>(editorError('validateUserScore', '倚音音高无效'));
    }
    cursorBeat += event.durationBeats;
  }
  return success<Score>(cloneScore(score));
}

export function encodeUserScoreJson(score: Score): string | undefined {
  if (!validateUserScore(score, true).ok) {
    return undefined;
  }
  return JSON.stringify(score);
}

export function decodeUserScoreJson(jsonText: string): OperationResult<Score> {
  try {
    const score: Score = JSON.parse(jsonText) as Score;
    return validateUserScore(score, true);
  } catch (_error) {
    return failure<Score>(editorError('decodeUserScoreJson', '自编曲 JSON 无法解析'));
  }
}

export class ScoreUndoStack {
  private readonly limit: number;
  private readonly items: Score[] = [];

  constructor(limit: number = EDITOR_UNDO_LIMIT) {
    this.limit = Math.max(1, limit);
  }

  push(score: Score): void {
    this.items.push(cloneScore(score));
    if (this.items.length > this.limit) {
      this.items.splice(0, this.items.length - this.limit);
    }
  }

  pop(): Score | undefined {
    const score: Score | undefined = this.items.pop();
    return score === undefined ? undefined : cloneScore(score);
  }

  clear(): void {
    this.items.splice(0, this.items.length);
  }

  size(): number {
    return this.items.length;
  }
}
