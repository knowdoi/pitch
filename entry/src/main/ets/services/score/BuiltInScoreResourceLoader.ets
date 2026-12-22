import { resourceManager } from '@kit.LocalizationKit';
import { util } from '@kit.ArkTS';
import { BuiltInScoreNode, BuiltInScoreRecord, PracticeScore } from '../../domain/score/PracticeScoreModel';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';
import { adaptBuiltInScore, noteNameToSemitoneIndex } from './BuiltInScoreAdapter';

const RAWFILE_NAME: string = 'scores.json';
const EXPECTED_NOTE_COUNT: number = 88;
const EXPECTED_SCORE_COUNT: number = 34;

function catalogError(message: string): AppError {
  return {
    code: AppErrorCode.FILE_CORRUPT,
    message: message,
    operation: 'loadBuiltInScores',
    recoverable: false
  };
}

function isRecord(value: Object): boolean {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function isPositiveNumber(value: Object): boolean {
  return typeof value === 'number' && Number.isFinite(value) && value > 0;
}

function isBoolean(value: Object): boolean {
  return typeof value === 'boolean';
}

/** Parses and validates the complete built-in score catalogue before exposing any score. */
export function parseBuiltInScoreResource(jsonText: string): OperationResult<PracticeScore[]> {
  let root: Record<string, Object>;
  try {
    root = JSON.parse(jsonText) as Record<string, Object>;
  } catch (_error) {
    return failure<PracticeScore[]>(catalogError('Built-in score JSON is malformed'));
  }
  if (!isRecord(root) || !Array.isArray(root['keys']) || !Array.isArray(root['songs'])) {
    return failure<PracticeScore[]>(catalogError('Built-in score catalogue must contain keys and songs arrays'));
  }

  const keys: Object[] = root['keys'] as Object[];
  if (keys.length !== EXPECTED_NOTE_COUNT) {
    return failure<PracticeScore[]>(catalogError('Built-in score catalogue must contain 88 ordered note keys'));
  }
  for (let keyIndex: number = 0; keyIndex < keys.length; keyIndex++) {
    if (typeof keys[keyIndex] !== 'string' || noteNameToSemitoneIndex(keys[keyIndex] as string) !== keyIndex) {
      return failure<PracticeScore[]>(catalogError('Built-in score note keys are invalid or out of order'));
    }
  }

  const songs: Object[] = root['songs'] as Object[];
  if (songs.length !== EXPECTED_SCORE_COUNT) {
    return failure<PracticeScore[]>(catalogError('Built-in score catalogue must contain exactly 34 songs'));
  }
  const result: PracticeScore[] = [];
  for (let songIndex: number = 0; songIndex < songs.length; songIndex++) {
    const songValue: Object = songs[songIndex];
    if (!isRecord(songValue)) {
      return failure<PracticeScore[]>(catalogError('Built-in score entry must be an object'));
    }
    const song: Record<string, Object> = songValue as Record<string, Object>;
    const position: Object = song['position'];
    const title: Object = song['title'];
    const groupMs: Object = song['groupMs'];
    const musicValue: Object = song['musicScore'];
    if (typeof position !== 'number' || position !== songIndex + 1 || typeof title !== 'string' || title.length === 0 ||
      !isPositiveNumber(groupMs) || !isRecord(musicValue)) {
      return failure<PracticeScore[]>(catalogError('Built-in score identity or metadata is invalid'));
    }

    const music: Record<string, Object> = musicValue as Record<string, Object>;
    const speed: Object = music['speed'];
    const paiType: Object = music['paiType'];
    const nodeValues: Object = music['songData'];
    if (!isPositiveNumber(speed) || !isPositiveNumber(paiType) || !Array.isArray(nodeValues) || nodeValues.length === 0) {
      return failure<PracticeScore[]>(catalogError('Built-in score timing or node list is invalid'));
    }

    const nodes: BuiltInScoreNode[] = [];
    const beatMs: number = Math.floor(60000 / (speed as number));
    let durationMs: number = 0;
    for (let nodeIndex: number = 0; nodeIndex < nodeValues.length; nodeIndex++) {
      const nodeValue: Object = nodeValues[nodeIndex];
      if (!isRecord(nodeValue)) {
        return failure<PracticeScore[]>(catalogError('Built-in score node must be an object'));
      }
      const node: Record<string, Object> = nodeValue as Record<string, Object>;
      const notesValue: Object = node['notes'];
      const pai: Object = node['pai'];
      const isStart: Object = node['isStart'];
      const isRest: Object = node['isRest'];
      const isKeep: Object = node['isKeep'];
      if (!Array.isArray(notesValue) || notesValue.length === 0 || !isPositiveNumber(pai) || !isBoolean(isStart) ||
        !isBoolean(isRest) || !isBoolean(isKeep)) {
        return failure<PracticeScore[]>(catalogError('Built-in score node fields are invalid'));
      }
      const notes: string[] = [];
      for (let noteIndex: number = 0; noteIndex < notesValue.length; noteIndex++) {
        const noteValue: Object = notesValue[noteIndex];
        if (typeof noteValue !== 'string' || noteNameToSemitoneIndex(noteValue as string) < 0) {
          return failure<PracticeScore[]>(catalogError('Built-in score contains a note outside A0-C8'));
        }
        notes.push(noteValue as string);
      }
      durationMs += Math.floor((pai as number) / (paiType as number) * beatMs);
      nodes.push({
        notes: notes,
        pai: pai as number,
        isStart: isStart as boolean,
        isRest: isRest as boolean,
        isKeep: isKeep as boolean
      });
    }
    if (durationMs !== (groupMs as number)) {
      return failure<PracticeScore[]>(catalogError('Built-in score duration does not match its nodes'));
    }

    const record: BuiltInScoreRecord = {
      title: title as string,
      position: position as number,
      groupMs: groupMs as number,
      musicScore: {
        speed: speed as number,
        paiType: paiType as number,
        songData: nodes
      }
    };
    const adapted: OperationResult<PracticeScore> = adaptBuiltInScore(record);
    if (!adapted.ok || adapted.value === undefined) {
      return failure<PracticeScore[]>(catalogError('Built-in score entry could not be adapted'));
    }
    result.push(adapted.value);
  }
  return success<PracticeScore[]>(result);
}

/** Loads scores.json from module rawfile resources and validates it as one atomic catalogue. */
export function loadBuiltInScores(manager: resourceManager.ResourceManager): OperationResult<PracticeScore[]> {
  try {
    const bytes: Uint8Array = manager.getRawFileContentSync(RAWFILE_NAME);
    const jsonText: string = util.TextDecoder.create('utf-8', { ignoreBOM: true }).decodeToString(bytes);
    return parseBuiltInScoreResource(jsonText);
  } catch (_error) {
    return failure<PracticeScore[]>(catalogError('Could not read built-in score rawfile'));
  }
}
