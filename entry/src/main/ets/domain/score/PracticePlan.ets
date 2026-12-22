import { AppError, AppErrorCode, failure, OperationResult, success } from '../common/OperationResult';
import { CompiledAudioEvent, CompiledScore, Score, TargetPitchSegment } from './ScoreModel';
import { PracticeScore } from './PracticeScoreModel';
import { ScoreCompiler } from '../../services/score/ScoreCompiler';

export enum PracticeSequenceDirection {
  NONE = 'NONE',
  ASCENDING = 'ASCENDING',
  DESCENDING = 'DESCENDING'
}

export interface PracticePlanOptions {
  groupCount: number;
  direction: PracticeSequenceDirection;
  bpm: number;
  baseTransposeSemitones: number;
  targetOctave: number;
}

export interface PracticePlanGroup {
  index: number;
  startMs: number;
  endMs: number;
  transposeSemitones: number;
}

export interface PracticePlan {
  scoreId: string;
  scoreTitle: string;
  options: PracticePlanOptions;
  groups: PracticePlanGroup[];
  compiled: CompiledScore;
}

function planError(message: string): AppError {
  return {
    code: AppErrorCode.INVALID_INPUT,
    operation: 'buildPracticePlan',
    message: message,
    recoverable: true
  };
}

export function practiceGroupTranspose(options: PracticePlanOptions, groupIndex: number): number {
  if (options.direction === PracticeSequenceDirection.ASCENDING) {
    return options.baseTransposeSemitones + groupIndex;
  }
  if (options.direction === PracticeSequenceDirection.DESCENDING) {
    return options.baseTransposeSemitones - groupIndex;
  }
  return options.baseTransposeSemitones;
}

/** Compiles all groups before scheduling so an out-of-range later group cannot fail mid-practice. */
export function buildPracticePlan(score: PracticeScore, options: PracticePlanOptions,
  compiler: ScoreCompiler = new ScoreCompiler()): OperationResult<PracticePlan> {
  if (!Number.isInteger(options.groupCount) || options.groupCount < 1 || options.groupCount > 100 ||
    !Number.isInteger(options.bpm) || options.bpm < 20 || options.bpm > 400 ||
    !Number.isInteger(options.baseTransposeSemitones) || !Number.isInteger(options.targetOctave) ||
    options.targetOctave < -7 || options.targetOctave > 7) {
    return failure<PracticePlan>(planError('跟练组数、速度、基调或目标八度无效'));
  }
  const audioEvents: CompiledAudioEvent[] = [];
  const targetSegments: TargetPitchSegment[] = [];
  const groups: PracticePlanGroup[] = [];
  let cursorMs: number = 0;
  for (let groupIndex: number = 0; groupIndex < options.groupCount; groupIndex++) {
    const transpose: number = practiceGroupTranspose(options, groupIndex);
    const result = compiler.compilePractice(score, options.bpm, transpose, options.targetOctave);
    if (!result.ok || result.value === undefined) {
      const reason: string = result.error === undefined ? '曲谱编译失败' : result.error.message;
      return failure<PracticePlan>(planError('第 ' + (groupIndex + 1).toString() + ' 组无法开始：' + reason));
    }
    const compiled: CompiledScore = result.value;
    for (let eventIndex: number = 0; eventIndex < compiled.audioEvents.length; eventIndex++) {
      const event: CompiledAudioEvent = compiled.audioEvents[eventIndex];
      const shifted: CompiledAudioEvent = {
        startMs: event.startMs + cursorMs,
        durationMs: event.durationMs,
        pitches: event.pitches.slice(),
        kind: event.kind
      };
      audioEvents.push(shifted);
    }
    for (let segmentIndex: number = 0; segmentIndex < compiled.targetSegments.length; segmentIndex++) {
      const segment: TargetPitchSegment = compiled.targetSegments[segmentIndex];
      const shifted: TargetPitchSegment = {
        startMs: segment.startMs + cursorMs,
        endMs: segment.endMs + cursorMs,
        pitchSemitone: segment.pitchSemitone,
        sourceEventId: 'group-' + groupIndex.toString() + '-' + segment.sourceEventId
      };
      targetSegments.push(shifted);
    }
    const group: PracticePlanGroup = {
      index: groupIndex,
      startMs: cursorMs,
      endMs: cursorMs + compiled.totalDurationMs,
      transposeSemitones: transpose
    };
    groups.push(group);
    cursorMs += compiled.totalDurationMs;
  }
  const combined: CompiledScore = {
    scoreId: score.id,
    totalDurationMs: cursorMs,
    audioEvents: audioEvents,
    targetSegments: targetSegments
  };
  return success<PracticePlan>({
    scoreId: score.id,
    scoreTitle: score.title,
    options: options,
    groups: groups,
    compiled: combined
  });
}

/** Builds the same cancellable multi-group plan for a persisted editor score. */
export function buildUserScorePracticePlan(score: Score, options: PracticePlanOptions,
  compiler: ScoreCompiler = new ScoreCompiler()): OperationResult<PracticePlan> {
  if (!Number.isInteger(options.groupCount) || options.groupCount < 1 || options.groupCount > 100 ||
    !Number.isInteger(options.bpm) || options.bpm < 20 || options.bpm > 400 ||
    !Number.isInteger(options.baseTransposeSemitones) || !Number.isInteger(options.targetOctave) ||
    options.targetOctave < -7 || options.targetOctave > 7 || score.events.length === 0) {
    return failure<PracticePlan>(planError('自编曲跟练参数或曲谱内容无效'));
  }
  const audioEvents: CompiledAudioEvent[] = [];
  const targetSegments: TargetPitchSegment[] = [];
  const groups: PracticePlanGroup[] = [];
  let cursorMs: number = 0;
  for (let groupIndex: number = 0; groupIndex < options.groupCount; groupIndex++) {
    const transpose: number = practiceGroupTranspose(options, groupIndex);
    const result = compiler.compile(score, options.bpm, transpose, options.targetOctave);
    if (!result.ok || result.value === undefined) {
      const reason: string = result.error === undefined ? '曲谱编译失败' : result.error.message;
      return failure<PracticePlan>(planError('第 ' + (groupIndex + 1).toString() + ' 组无法开始：' + reason));
    }
    const compiled: CompiledScore = result.value;
    for (let eventIndex: number = 0; eventIndex < compiled.audioEvents.length; eventIndex++) {
      const event: CompiledAudioEvent = compiled.audioEvents[eventIndex];
      audioEvents.push({
        startMs: event.startMs + cursorMs,
        durationMs: event.durationMs,
        pitches: event.pitches.slice(),
        kind: event.kind
      });
    }
    for (let segmentIndex: number = 0; segmentIndex < compiled.targetSegments.length; segmentIndex++) {
      const segment: TargetPitchSegment = compiled.targetSegments[segmentIndex];
      targetSegments.push({
        startMs: segment.startMs + cursorMs,
        endMs: segment.endMs + cursorMs,
        pitchSemitone: segment.pitchSemitone,
        sourceEventId: 'group-' + groupIndex.toString() + '-' + segment.sourceEventId
      });
    }
    groups.push({
      index: groupIndex,
      startMs: cursorMs,
      endMs: cursorMs + compiled.totalDurationMs,
      transposeSemitones: transpose
    });
    cursorMs += compiled.totalDurationMs;
  }
  return success<PracticePlan>({
    scoreId: score.id,
    scoreTitle: score.title,
    options: options,
    groups: groups,
    compiled: {
      scoreId: score.id,
      totalDurationMs: cursorMs,
      audioEvents: audioEvents,
      targetSegments: targetSegments
    }
  });
}
