import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';
import {
  CompiledAudioEvent,
  CompiledScore,
  Score,
  ScoreEvent,
  ScoreEventKind,
  TargetPitchSegment
} from '../../domain/score/ScoreModel';
import { PracticeScore, PracticeScoreNode } from '../../domain/score/PracticeScoreModel';
import { ScoreCompilerPort } from '../contracts/ScoreCompilerPort';

const LOWEST_PITCH: number = 0;
const HIGHEST_PITCH: number = 87;

function invalidScore(message: string): AppError {
  const error: AppError = {
    code: AppErrorCode.INVALID_INPUT,
    message: message,
    operation: 'ScoreCompiler.compile',
    recoverable: true
  };
  return error;
}

function validPitch(pitch: number): boolean {
  return Number.isInteger(pitch) && pitch >= LOWEST_PITCH && pitch <= HIGHEST_PITCH;
}

function nodeDurationMs(beatMs: number, pai: number, paiType: number): number {
  return Math.floor(pai / paiType * beatMs);
}

export class ScoreCompiler implements ScoreCompilerPort {
  compile(score: Score, bpm: number, transposeSemitones: number,
    targetOctave: number = 0): OperationResult<CompiledScore> {
    if (!Number.isInteger(bpm) || bpm <= 0 || score.events.length === 0) {
      return failure<CompiledScore>(invalidScore('速度或曲谱事件无效'));
    }
    const beatMs: number = Math.floor(60000 / bpm);
    const audioEvents: CompiledAudioEvent[] = [];
    const targetSegments: TargetPitchSegment[] = [];
    let cursorMs: number = 0;

    for (let index: number = 0; index < score.events.length; index++) {
      const event: ScoreEvent = score.events[index];
      const durationMs: number = Math.floor(event.durationBeats * beatMs);
      if (durationMs <= 0) {
        return failure<CompiledScore>(invalidScore('曲谱包含零或负时值'));
      }
      if (event.tieFromPrevious === true) {
        if (audioEvents.length === 0 || targetSegments.length === 0 || event.pitchSemitone === undefined) {
          return failure<CompiledScore>(invalidScore('延音缺少可延续的前一音'));
        }
        const tiedPitch: number = event.pitchSemitone + transposeSemitones;
        const previousAudio: CompiledAudioEvent = audioEvents[audioEvents.length - 1];
        const previousTarget: TargetPitchSegment = targetSegments[targetSegments.length - 1];
        if (previousAudio.kind !== ScoreEventKind.NOTE || previousTarget.pitchSemitone !== tiedPitch) {
          return failure<CompiledScore>(invalidScore('延音与前一音高不一致'));
        }
        previousAudio.durationMs += durationMs;
        previousTarget.endMs += durationMs;
        cursorMs += durationMs;
        continue;
      }

      const pitches: number[] = [];
      if (event.kind !== ScoreEventKind.REST) {
        if (event.pitchSemitone === undefined) {
          return failure<CompiledScore>(invalidScore('发声音符缺少音高'));
        }
        const pitch: number = event.pitchSemitone + transposeSemitones;
        if (!validPitch(pitch)) {
          return failure<CompiledScore>(invalidScore('曲谱音高超出 A0-C8'));
        }
        pitches.push(pitch);
      }
      let mainStartMs: number = cursorMs;
      let mainDurationMs: number = durationMs;
      if (event.kind === ScoreEventKind.NOTE && event.gracePitchSemitone !== undefined) {
        const gracePitch: number = event.gracePitchSemitone + transposeSemitones;
        const graceTargetPitch: number = gracePitch + targetOctave * 12;
        if (!validPitch(gracePitch) || !validPitch(graceTargetPitch) || durationMs < 2) {
          return failure<CompiledScore>(invalidScore('倚音音高或主音时值无效'));
        }
        // The editor exposes one pre-beat grace note only. It receives 30% of
        // the main event while total score duration remains unchanged.
        const graceDurationMs: number = Math.max(1, Math.min(durationMs - 1,
          Math.floor(durationMs * 0.3)));
        audioEvents.push({
          startMs: cursorMs,
          durationMs: graceDurationMs,
          pitches: [gracePitch],
          kind: ScoreEventKind.NOTE
        });
        targetSegments.push({
          startMs: cursorMs,
          endMs: cursorMs + graceDurationMs,
          pitchSemitone: graceTargetPitch,
          sourceEventId: event.id + '-grace'
        });
        mainStartMs += graceDurationMs;
        mainDurationMs -= graceDurationMs;
      }
      const audioEvent: CompiledAudioEvent = {
        startMs: mainStartMs,
        durationMs: mainDurationMs,
        pitches: pitches,
        kind: event.kind
      };
      audioEvents.push(audioEvent);
      if (event.kind === ScoreEventKind.NOTE && pitches.length > 0) {
        const targetPitch: number = pitches[0] + targetOctave * 12;
        if (!validPitch(targetPitch)) {
          return failure<CompiledScore>(invalidScore('目标八度超出 A0-C8'));
        }
        const segment: TargetPitchSegment = {
          startMs: mainStartMs,
          endMs: mainStartMs + mainDurationMs,
          pitchSemitone: targetPitch,
          sourceEventId: event.id
        };
        targetSegments.push(segment);
      }
      cursorMs += durationMs;
    }

    const compiled: CompiledScore = {
      scoreId: score.id,
      totalDurationMs: cursorMs,
      audioEvents: audioEvents,
      targetSegments: targetSegments
    };
    return success<CompiledScore>(compiled);
  }

  compilePractice(score: PracticeScore, bpm: number, transposeSemitones: number, targetOctave: number = 0): OperationResult<CompiledScore> {
    if (!Number.isInteger(bpm) || bpm <= 0 || score.paiType <= 0 || score.nodes.length === 0) {
      return failure<CompiledScore>(invalidScore('练声速度、拍值或节点无效'));
    }
    const beatMs: number = Math.floor(60000 / bpm);
    const audioEvents: CompiledAudioEvent[] = [];
    const targetSegments: TargetPitchSegment[] = [];
    let cursorMs: number = 0;

    for (let index: number = 0; index < score.nodes.length; index++) {
      const node: PracticeScoreNode = score.nodes[index];
      const durationMs: number = nodeDurationMs(beatMs, node.pai, score.paiType);
      if (durationMs <= 0 || node.pitches.length === 0) {
        return failure<CompiledScore>(invalidScore('练声节点时值或音高无效'));
      }
      if (node.isKeep) {
        if (audioEvents.length === 0 || targetSegments.length === 0 || node.pitches.length !== 1) {
          return failure<CompiledScore>(invalidScore('延音缺少可延续的前一音'));
        }
        const previousAudio: CompiledAudioEvent = audioEvents[audioEvents.length - 1];
        const previousTarget: TargetPitchSegment = targetSegments[targetSegments.length - 1];
        const tiedPitch: number = node.pitches[0] + transposeSemitones;
        if (previousAudio.kind !== ScoreEventKind.NOTE || previousAudio.pitches.length !== 1 ||
          previousAudio.pitches[0] !== tiedPitch || node.isRest || node.isStart) {
          return failure<CompiledScore>(invalidScore('延音必须与前一单音音高一致'));
        }
        previousAudio.durationMs += durationMs;
        previousTarget.endMs += durationMs;
        cursorMs += durationMs;
        continue;
      }

      const pitches: number[] = [];
      if (!node.isRest) {
        for (let pitchIndex: number = 0; pitchIndex < node.pitches.length; pitchIndex++) {
          const pitch: number = node.pitches[pitchIndex] + transposeSemitones;
          if (!validPitch(pitch)) {
            return failure<CompiledScore>(invalidScore('练声音高超出 A0-C8'));
          }
          pitches.push(pitch);
        }
      }
      const kind: ScoreEventKind = node.isStart ? ScoreEventKind.CHORD_HINT :
        (node.isRest ? ScoreEventKind.REST : ScoreEventKind.NOTE);
      const audioEvent: CompiledAudioEvent = {
        startMs: cursorMs,
        durationMs: durationMs,
        pitches: pitches,
        kind: kind
      };
      audioEvents.push(audioEvent);

      if (kind === ScoreEventKind.NOTE) {
        const targetPitch: number = node.pitches[0] + transposeSemitones + targetOctave * 12;
        if (!validPitch(targetPitch)) {
          return failure<CompiledScore>(invalidScore('目标八度超出 A0-C8'));
        }
        const segment: TargetPitchSegment = {
          startMs: cursorMs,
          endMs: cursorMs + durationMs,
          pitchSemitone: targetPitch,
          sourceEventId: node.id
        };
        targetSegments.push(segment);
      }
      cursorMs += durationMs;
    }

    const compiled: CompiledScore = {
      scoreId: score.id,
      totalDurationMs: cursorMs,
      audioEvents: audioEvents,
      targetSegments: targetSegments
    };
    return success<CompiledScore>(compiled);
  }
}
