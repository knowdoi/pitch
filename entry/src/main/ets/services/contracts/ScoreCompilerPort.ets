import { CompiledScore, Score } from '../../domain/score/ScoreModel';
import { OperationResult } from '../../domain/common/OperationResult';

export interface ScoreCompilerPort {
  compile(score: Score, bpm: number, transposeSemitones: number): OperationResult<CompiledScore>;
}

export interface TrainingSchedulerPort {
  start(compiled: CompiledScore): Promise<OperationResult<string>>;
  stop(sessionId: string): Promise<OperationResult<void>>;
}
