import { systemDateTime } from '@kit.BasicServicesKit';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';
import { PracticePlan } from '../../domain/score/PracticePlan';
import { CompiledAudioEvent } from '../../domain/score/ScoreModel';
import { HarmonyPianoEngine, PianoStreamHandle } from '../piano/HarmonyPianoEngine';

const A0_MIDI: number = 21;
const PROGRESS_INTERVAL_MS: number = 40;

export interface TrainingProgress {
  sessionId: string;
  positionMs: number;
  durationMs: number;
  eventIndex: number;
}

export interface TrainingSchedulerListener {
  onProgress(progress: TrainingProgress): void;
  onEnded(sessionId: string): void;
  onFailure(error: AppError): void;
}

interface ActiveTrainingSession {
  id: string;
  startUptimeMs: number;
  plan: PracticePlan;
  listener: TrainingSchedulerListener;
  timeoutIds: number[];
  progressTimerId: number;
  currentEventIndex: number;
}

/** Uses monotonic uptime and absolute event deadlines; every timer is owned by one cancellable session. */
export class HarmonyTrainingScheduler {
  private readonly pianoEngine: HarmonyPianoEngine;
  private active?: ActiveTrainingSession;
  private nextSessionNumber: number = 1;

  constructor(pianoEngine: HarmonyPianoEngine) {
    this.pianoEngine = pianoEngine;
  }

  async start(plan: PracticePlan,
    listener: TrainingSchedulerListener): Promise<OperationResult<string>> {
    await this.stop();
    const initialized = await this.pianoEngine.initialize();
    if (!initialized.ok) {
      return failure<string>(initialized.error === undefined ?
        this.error('钢琴音源尚未就绪') : initialized.error);
    }
    try {
      const sessionId: string = 'training-' + this.nextSessionNumber.toString();
      this.nextSessionNumber += 1;
      const active: ActiveTrainingSession = {
        id: sessionId,
        startUptimeMs: this.uptimeMs(),
        plan: plan,
        listener: listener,
        timeoutIds: [],
        progressTimerId: -1,
        currentEventIndex: -1
      };
      this.active = active;
      for (let index: number = 0; index < plan.compiled.audioEvents.length; index++) {
        const event: CompiledAudioEvent = plan.compiled.audioEvents[index];
        this.scheduleAt(active, event.startMs, (): void => {
          this.playEvent(active.id, index, event);
        });
      }
      this.scheduleAt(active, plan.compiled.totalDurationMs, (): void => {
        this.finish(active.id);
      });
      active.progressTimerId = setInterval((): void => {
        this.emitProgress(active.id);
      }, PROGRESS_INTERVAL_MS);
      this.emitProgress(active.id);
      return success<string>(sessionId);
    } catch (_error) {
      await this.stop();
      return failure<string>(this.error('无法启动跟练调度'));
    }
  }

  async stop(sessionId?: string): Promise<OperationResult<void>> {
    const active: ActiveTrainingSession | undefined = this.active;
    if (active === undefined || (sessionId !== undefined && sessionId !== active.id)) {
      return success<void>(undefined);
    }
    this.active = undefined;
    for (let index: number = 0; index < active.timeoutIds.length; index++) {
      clearTimeout(active.timeoutIds[index]);
    }
    if (active.progressTimerId >= 0) {
      clearInterval(active.progressTimerId);
    }
    return this.pianoEngine.stopAll();
  }

  private scheduleAt(active: ActiveTrainingSession, offsetMs: number, action: () => void): void {
    const deadlineMs: number = active.startUptimeMs + offsetMs;
    const delayMs: number = Math.max(0, deadlineMs - this.uptimeMs());
    const timeoutId: number = setTimeout(action, delayMs);
    active.timeoutIds.push(timeoutId);
  }

  private async playEvent(sessionId: string, eventIndex: number,
    event: CompiledAudioEvent): Promise<void> {
    const active: ActiveTrainingSession | undefined = this.active;
    if (active === undefined || active.id !== sessionId) {
      return;
    }
    active.currentEventIndex = eventIndex;
    const handles: PianoStreamHandle[] = [];
    for (let index: number = 0; index < event.pitches.length; index++) {
      const result = await this.pianoEngine.press(event.pitches[index] + A0_MIDI, 0);
      if (!result.ok || result.value === undefined) {
        active.listener.onFailure(result.error === undefined ? this.error('伴奏音符播放失败') : result.error);
        await this.stop(sessionId);
        return;
      }
      handles.push(result.value);
    }
    if (handles.length > 0) {
      this.scheduleAt(active, event.startMs + event.durationMs, (): void => {
        this.stopHandles(sessionId, handles);
      });
    }
    this.emitProgress(sessionId);
  }

  private async stopHandles(sessionId: string, handles: PianoStreamHandle[]): Promise<void> {
    const active: ActiveTrainingSession | undefined = this.active;
    if (active === undefined || active.id !== sessionId) {
      return;
    }
    for (let index: number = 0; index < handles.length; index++) {
      await this.pianoEngine.stopStream(handles[index].streamId);
    }
  }

  private emitProgress(sessionId: string): void {
    const active: ActiveTrainingSession | undefined = this.active;
    if (active === undefined || active.id !== sessionId) {
      return;
    }
    const durationMs: number = active.plan.compiled.totalDurationMs;
    const positionMs: number = Math.min(durationMs,
      Math.max(0, this.uptimeMs() - active.startUptimeMs));
    active.listener.onProgress({
      sessionId: active.id,
      positionMs: positionMs,
      durationMs: durationMs,
      eventIndex: active.currentEventIndex
    });
  }

  private async finish(sessionId: string): Promise<void> {
    const active: ActiveTrainingSession | undefined = this.active;
    if (active === undefined || active.id !== sessionId) {
      return;
    }
    this.emitProgress(sessionId);
    const listener: TrainingSchedulerListener = active.listener;
    await this.stop(sessionId);
    listener.onEnded(sessionId);
  }

  private uptimeMs(): number {
    return systemDateTime.getUptime(systemDateTime.TimeType.STARTUP, false);
  }

  private error(message: string): AppError {
    return {
      code: AppErrorCode.PLAYBACK,
      operation: 'trainingScheduler',
      message: message,
      recoverable: true
    };
  }
}
