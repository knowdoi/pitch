import { PitchPoint } from '../pitch/PitchPoint';

// Time is measured in seconds from the start of the recording.
export interface PitchSample {
  time: number;
  midi: number;
  valid: boolean;
}

export interface HeldNote {
  start: number;
  end: number;
  midi: number;
}

// Full 88-key piano range: A0 (21) to C8 (108), one row per semitone.
export const LOW_MIDI: number = 21;
export const HIGH_MIDI: number = 108;
export const DEFAULT_WINDOW_SECONDS: number = 12;
const HOLD_SECONDS: number = 0.35;
const HOLD_SPREAD: number = 0.25;

export function pitchRatio(midi: number): number {
  return (HIGH_MIDI - midi) / (HIGH_MIDI - LOW_MIDI);
}

export function windowSeconds(initial: number, scale: number): number {
  return scale > 0 ? Math.max(0.5, Math.min(120, initial / scale)) : initial;
}

export function shiftedTime(center: number, offset: number, width: number, span: number, total: number): number {
  return Math.max(0, Math.min(total, center + offset * span / Math.max(1, width)));
}

// The detector stores frame centers and omits rejected frames. Only extend a
// run to its own frame edges, so a silent frame leaves a real gap.
export function toPitchSamples(points: PitchPoint[], rate: number, frameSize: number, total: number): PitchSample[] {
  const samples: PitchSample[] = [];
  let previous: number = -1;
  for (let i: number = 0; i < points.length; i++) {
    const point = points[i];
    if (point.sampleIndex <= previous) {
      continue;
    }
    const midi: number = 69 + 12 * Math.log2(point.hz / 440);
    const time: number = point.sampleIndex / rate;
    if (previous < 0 || point.sampleIndex - previous > frameSize) {
      if (previous >= 0) {
        samples.push({ time: (previous + frameSize / 2) / rate, midi: samples[samples.length - 1].midi, valid: true });
        samples.push({ time: (previous + point.sampleIndex) / (2 * rate), midi: 0, valid: false });
      }
      const start: number = Math.max(0, point.sampleIndex - frameSize / 2) / rate;
      if (start < time) {
        samples.push({ time: start, midi: midi, valid: true });
      }
    }
    samples.push({ time: time, midi: midi, valid: true });
    previous = point.sampleIndex;
  }
  if (previous >= 0 && previous < total) {
    samples.push({ time: Math.min(total, previous + frameSize / 2) / rate,
      midi: samples[samples.length - 1].midi, valid: true });
  }
  return samples;
}

export function pitchRuns(samples: PitchSample[]): PitchSample[][] {
  const runs: PitchSample[][] = [];
  let run: PitchSample[] = [];
  for (const sample of samples) {
    if (!sample.valid || !Number.isFinite(sample.time) || !Number.isFinite(sample.midi)) {
      run = [];
      continue;
    }
    if (run.length > 0 && sample.time <= run[run.length - 1].time) {
      run = [];
    }
    if (run.length === 0) {
      runs.push(run);
    }
    run.push(sample);
  }
  return runs;
}

export function heldNotes(run: PitchSample[]): HeldNote[] {
  const notes: HeldNote[] = [];
  let start: number = 0;
  while (start < run.length) {
    let min: number = run[start].midi;
    let max: number = min;
    let sum: number = min;
    let end: number = start + 1;
    while (end < run.length) {
      const value: number = run[end].midi;
      min = Math.min(min, value);
      max = Math.max(max, value);
      if (max - min > HOLD_SPREAD) {
        break;
      }
      sum += value;
      end++;
    }
    if (run[end - 1].time - run[start].time >= HOLD_SECONDS) {
      notes.push({ start: run[start].time, end: run[end - 1].time, midi: sum / (end - start) });
    }
    start = end;
  }
  return notes;
}

// Monotone cubic interpolation. The two controls are at 1/3 and 2/3 of
// the time interval, so evaluating at the cursor uses the same curve as Canvas.
function slope(run: PitchSample[], i: number): number {
  if (i === 0 || i === run.length - 1) {
    return 0;
  }
  const left: number = (run[i].midi - run[i - 1].midi) / (run[i].time - run[i - 1].time);
  const right: number = (run[i + 1].midi - run[i].midi) / (run[i + 1].time - run[i].time);
  return left * right <= 0 ? 0 : 2 * left * right / (left + right);
}

export class PitchCurve {
  readonly from: PitchSample;
  readonly to: PitchSample;
  readonly first: number;
  readonly second: number;

  constructor(run: PitchSample[], i: number) {
    this.from = run[i];
    this.to = run[i + 1];
    const third: number = (this.to.time - this.from.time) / 3;
    this.first = this.from.midi + slope(run, i) * third;
    this.second = this.to.midi - slope(run, i + 1) * third;
  }

  midiAt(time: number): number {
    const t: number = (time - this.from.time) / (this.to.time - this.from.time);
    const u: number = 1 - t;
    return u * u * u * this.from.midi + 3 * u * u * t * this.first +
      3 * u * t * t * this.second + t * t * t * this.to.midi;
  }
}

// Pitch under the cursor, using the same curve the chart draws. Used to keep
// the live crosshair centred while recording.
export function pitchAtTime(samples: PitchSample[], time: number): number | undefined {
  for (const run of pitchRuns(samples)) {
    if (run.length === 0) {
      continue;
    }
    if (run.length === 1) {
      if (Math.abs(run[0].time - time) < 0.5 / 1000) {
        return run[0].midi;
      }
      continue;
    }
    for (let i: number = 0; i < run.length - 1; i++) {
      const curve = new PitchCurve(run, i);
      if (curve.from.time <= time && time <= curve.to.time) {
        return curve.midiAt(time);
      }
    }
  }
  return undefined;
}
