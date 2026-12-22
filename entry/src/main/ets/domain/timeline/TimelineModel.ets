import { PitchPoint, isValidPitchPoint } from '../pitch/PitchPoint';

export const TIMELINE_MIN_PITCH_COORDINATE: number = 1;
export const TIMELINE_MAX_PITCH_COORDINATE: number = 88;
export const TIMELINE_DEFAULT_MIN_PITCH: number = 13;
export const TIMELINE_DEFAULT_MAX_PITCH: number = 85;

export interface TimelineWaveformBucket {
  firstSampleIndex: number;
  sampleCount: number;
  minAmplitude: number;
  maxAmplitude: number;
}

export interface TimelineTargetSegment {
  startSampleIndex: number;
  endSampleIndex: number;
  pitchCoordinate: number;
}

export interface TimelinePitchRange {
  minPitchCoordinate: number;
  maxPitchCoordinate: number;
}

export interface TimelineTick {
  sampleIndex: number;
  x: number;
  label: string;
}

export interface TimelineViewport {
  width: number;
  height: number;
  sampleRateHz: number;
  startSampleIndex: number;
  samplesPerPixel: number;
  minPitchCoordinate: number;
  maxPitchCoordinate: number;
}

export function isValidTimelineViewport(viewport: TimelineViewport): boolean {
  return Number.isFinite(viewport.width) && viewport.width > 0 &&
    Number.isFinite(viewport.height) && viewport.height > 0 &&
    Number.isInteger(viewport.sampleRateHz) && viewport.sampleRateHz > 0 &&
    Number.isInteger(viewport.startSampleIndex) && viewport.startSampleIndex >= 0 &&
    Number.isFinite(viewport.samplesPerPixel) && viewport.samplesPerPixel > 0 &&
    Number.isFinite(viewport.minPitchCoordinate) && Number.isFinite(viewport.maxPitchCoordinate) &&
    viewport.maxPitchCoordinate > viewport.minPitchCoordinate;
}

/** Pitch coordinate used by the original data model: A4=49, A3=37, A5=61. */
export function frequencyToPitchCoordinate(frequencyHz: number): number | undefined {
  if (!Number.isFinite(frequencyHz) || frequencyHz <= 0) {
    return undefined;
  }
  return 49 + 12 * Math.log2(frequencyHz / 440);
}

export function sampleIndexToX(sampleIndex: number, startSampleIndex: number,
  samplesPerPixel: number): number | undefined {
  if (!Number.isInteger(sampleIndex) || sampleIndex < 0 ||
    !Number.isInteger(startSampleIndex) || startSampleIndex < 0 ||
    !Number.isFinite(samplesPerPixel) || samplesPerPixel <= 0) {
    return undefined;
  }
  return (sampleIndex - startSampleIndex) / samplesPerPixel;
}

export function xToSampleIndex(x: number, startSampleIndex: number,
  samplesPerPixel: number): number | undefined {
  if (!Number.isFinite(x) || !Number.isInteger(startSampleIndex) || startSampleIndex < 0 ||
    !Number.isFinite(samplesPerPixel) || samplesPerPixel <= 0) {
    return undefined;
  }
  return Math.max(0, startSampleIndex + Math.round(x * samplesPerPixel));
}

export function pitchCoordinateToY(pitchCoordinate: number, minPitchCoordinate: number,
  maxPitchCoordinate: number, height: number): number | undefined {
  if (!Number.isFinite(pitchCoordinate) || !Number.isFinite(minPitchCoordinate) ||
    !Number.isFinite(maxPitchCoordinate) || maxPitchCoordinate <= minPitchCoordinate ||
    !Number.isFinite(height) || height <= 0) {
    return undefined;
  }
  return (maxPitchCoordinate - pitchCoordinate) * height /
    (maxPitchCoordinate - minPitchCoordinate);
}

export function yToPitchCoordinate(y: number, minPitchCoordinate: number,
  maxPitchCoordinate: number, height: number): number | undefined {
  if (!Number.isFinite(y) || !Number.isFinite(minPitchCoordinate) ||
    !Number.isFinite(maxPitchCoordinate) || maxPitchCoordinate <= minPitchCoordinate ||
    !Number.isFinite(height) || height <= 0) {
    return undefined;
  }
  return maxPitchCoordinate - y * (maxPitchCoordinate - minPitchCoordinate) / height;
}

export function visibleEndSample(viewport: TimelineViewport): number | undefined {
  if (!isValidTimelineViewport(viewport)) {
    return undefined;
  }
  return viewport.startSampleIndex + Math.ceil(viewport.width * viewport.samplesPerPixel);
}

export function clipPitchPoints(points: PitchPoint[], startSampleIndex: number,
  endSampleIndex: number): PitchPoint[] {
  const visible: PitchPoint[] = [];
  if (!Number.isInteger(startSampleIndex) || !Number.isInteger(endSampleIndex) ||
    startSampleIndex < 0 || endSampleIndex < startSampleIndex) {
    return visible;
  }
  let low: number = 0;
  let high: number = points.length;
  while (low < high) {
    const middle: number = low + Math.floor((high - low) / 2);
    if (points[middle].sampleIndex < startSampleIndex) {
      low = middle + 1;
    } else {
      high = middle;
    }
  }
  for (let index: number = low; index < points.length; index++) {
    const point: PitchPoint = points[index];
    if (point.sampleIndex > endSampleIndex) {
      break;
    }
    if (isValidPitchPoint(point) && point.sampleIndex >= startSampleIndex &&
      point.sampleIndex <= endSampleIndex) {
      visible.push(point);
    }
  }
  return visible;
}

export function isValidWaveformBucket(bucket: TimelineWaveformBucket): boolean {
  return Number.isInteger(bucket.firstSampleIndex) && bucket.firstSampleIndex >= 0 &&
    Number.isInteger(bucket.sampleCount) && bucket.sampleCount > 0 &&
    Number.isInteger(bucket.minAmplitude) && bucket.minAmplitude >= -32768 && bucket.minAmplitude <= 32767 &&
    Number.isInteger(bucket.maxAmplitude) && bucket.maxAmplitude >= -32768 && bucket.maxAmplitude <= 32767 &&
    bucket.minAmplitude <= bucket.maxAmplitude;
}

export function clipWaveformBuckets(buckets: TimelineWaveformBucket[], startSampleIndex: number,
  endSampleIndex: number): TimelineWaveformBucket[] {
  const visible: TimelineWaveformBucket[] = [];
  if (!Number.isInteger(startSampleIndex) || !Number.isInteger(endSampleIndex) ||
    startSampleIndex < 0 || endSampleIndex < startSampleIndex) {
    return visible;
  }
  let low: number = 0;
  let high: number = buckets.length;
  while (low < high) {
    const middle: number = low + Math.floor((high - low) / 2);
    if (buckets[middle].firstSampleIndex < startSampleIndex) {
      low = middle + 1;
    } else {
      high = middle;
    }
  }
  const firstIndex: number = Math.max(0, low - 1);
  for (let index: number = firstIndex; index < buckets.length; index++) {
    const bucket: TimelineWaveformBucket = buckets[index];
    if (bucket.firstSampleIndex > endSampleIndex) {
      break;
    }
    if (!isValidWaveformBucket(bucket)) {
      continue;
    }
    const bucketEnd: number = bucket.firstSampleIndex + bucket.sampleCount;
    if (bucketEnd >= startSampleIndex && bucket.firstSampleIndex <= endSampleIndex) {
      visible.push(bucket);
    }
  }
  return visible;
}

export function isValidTargetSegment(segment: TimelineTargetSegment): boolean {
  return Number.isInteger(segment.startSampleIndex) && segment.startSampleIndex >= 0 &&
    Number.isInteger(segment.endSampleIndex) && segment.endSampleIndex > segment.startSampleIndex &&
    Number.isFinite(segment.pitchCoordinate);
}

export function clipTargetSegments(segments: TimelineTargetSegment[], startSampleIndex: number,
  endSampleIndex: number): TimelineTargetSegment[] {
  const visible: TimelineTargetSegment[] = [];
  if (!Number.isInteger(startSampleIndex) || !Number.isInteger(endSampleIndex) ||
    startSampleIndex < 0 || endSampleIndex < startSampleIndex) {
    return visible;
  }
  for (let index: number = 0; index < segments.length; index++) {
    const segment: TimelineTargetSegment = segments[index];
    if (isValidTargetSegment(segment) && segment.endSampleIndex >= startSampleIndex &&
      segment.startSampleIndex <= endSampleIndex) {
      visible.push(segment);
    }
  }
  return visible;
}

function niceStep(rawValue: number): number {
  const exponent: number = Math.floor(Math.log10(rawValue));
  const magnitude: number = Math.pow(10, exponent);
  const normalized: number = rawValue / magnitude;
  if (normalized <= 1) {
    return magnitude;
  }
  if (normalized <= 2) {
    return 2 * magnitude;
  }
  if (normalized <= 5) {
    return 5 * magnitude;
  }
  return 10 * magnitude;
}

export function chooseTimelineTickSamples(sampleRateHz: number, samplesPerPixel: number,
  minimumPixelSpacing: number = 72): number | undefined {
  if (!Number.isInteger(sampleRateHz) || sampleRateHz <= 0 ||
    !Number.isFinite(samplesPerPixel) || samplesPerPixel <= 0 ||
    !Number.isFinite(minimumPixelSpacing) || minimumPixelSpacing <= 0) {
    return undefined;
  }
  const rawSeconds: number = samplesPerPixel * minimumPixelSpacing / sampleRateHz;
  return Math.max(1, Math.round(niceStep(rawSeconds) * sampleRateHz));
}

export function formatTimelineTime(sampleIndex: number, sampleRateHz: number,
  includeTenths: boolean): string {
  if (!Number.isInteger(sampleIndex) || sampleIndex < 0 ||
    !Number.isInteger(sampleRateHz) || sampleRateHz <= 0) {
    return '--:--';
  }
  const totalTenths: number = Math.floor(sampleIndex * 10 / sampleRateHz);
  const minutes: number = Math.floor(totalTenths / 600);
  const seconds: number = Math.floor(totalTenths / 10) % 60;
  const tenths: number = totalTenths % 10;
  const secondsText: string = seconds < 10 ? '0' + seconds.toString() : seconds.toString();
  return includeTenths ? minutes.toString() + ':' + secondsText + '.' + tenths.toString() :
    minutes.toString() + ':' + secondsText;
}

export function buildTimelineTicks(viewport: TimelineViewport,
  minimumPixelSpacing: number = 72): TimelineTick[] {
  const ticks: TimelineTick[] = [];
  const endSampleIndex: number | undefined = visibleEndSample(viewport);
  const stepSamples: number | undefined = chooseTimelineTickSamples(
    viewport.sampleRateHz, viewport.samplesPerPixel, minimumPixelSpacing);
  if (endSampleIndex === undefined || stepSamples === undefined) {
    return ticks;
  }
  const firstSampleIndex: number = Math.ceil(viewport.startSampleIndex / stepSamples) * stepSamples;
  const includeTenths: boolean = stepSamples < viewport.sampleRateHz;
  for (let sampleIndex: number = firstSampleIndex; sampleIndex <= endSampleIndex;
    sampleIndex += stepSamples) {
    const x: number | undefined = sampleIndexToX(
      sampleIndex, viewport.startSampleIndex, viewport.samplesPerPixel);
    if (x !== undefined) {
      ticks.push({
        sampleIndex: sampleIndex,
        x: x,
        label: formatTimelineTime(sampleIndex, viewport.sampleRateHz, includeTenths)
      });
    }
  }
  return ticks;
}

export function resolveFollowStartSample(currentStartSample: number, cursorSampleIndex: number,
  visibleSampleCount: number, followCursor: boolean, anchorRatio: number = 0.8): number {
  if (!followCursor || !Number.isInteger(currentStartSample) || currentStartSample < 0 ||
    !Number.isInteger(cursorSampleIndex) || cursorSampleIndex < 0 ||
    !Number.isInteger(visibleSampleCount) || visibleSampleCount <= 0 ||
    !Number.isFinite(anchorRatio) || anchorRatio <= 0 || anchorRatio >= 1) {
    return Math.max(0, currentStartSample);
  }
  const anchorSamples: number = Math.floor(visibleSampleCount * anchorRatio);
  if (cursorSampleIndex > currentStartSample + anchorSamples) {
    return Math.max(0, cursorSampleIndex - anchorSamples);
  }
  if (cursorSampleIndex < currentStartSample) {
    return cursorSampleIndex;
  }
  return currentStartSample;
}

export function panViewportStartSample(currentStartSample: number, deltaPixels: number,
  samplesPerPixel: number): number {
  if (!Number.isInteger(currentStartSample) || currentStartSample < 0 ||
    !Number.isFinite(deltaPixels) || !Number.isFinite(samplesPerPixel) || samplesPerPixel <= 0) {
    return Math.max(0, currentStartSample);
  }
  return Math.max(0, currentStartSample + Math.round(deltaPixels * samplesPerPixel));
}

export function zoomSamplesPerPixel(currentSamplesPerPixel: number, factor: number,
  minimum: number, maximum: number): number {
  if (!Number.isFinite(currentSamplesPerPixel) || currentSamplesPerPixel <= 0 ||
    !Number.isFinite(factor) || factor <= 0 || !Number.isFinite(minimum) || minimum <= 0 ||
    !Number.isFinite(maximum) || maximum < minimum) {
    return currentSamplesPerPixel;
  }
  return Math.min(maximum, Math.max(minimum, currentSamplesPerPixel * factor));
}

export function resolvePitchRange(points: PitchPoint[], current: TimelinePitchRange,
  verticalLocked: boolean, minimumSpan: number = 24, padding: number = 4): TimelinePitchRange {
  if (verticalLocked || minimumSpan <= 0 || padding < 0) {
    return { minPitchCoordinate: current.minPitchCoordinate, maxPitchCoordinate: current.maxPitchCoordinate };
  }
  let minimum: number = Number.POSITIVE_INFINITY;
  let maximum: number = Number.NEGATIVE_INFINITY;
  for (let index: number = 0; index < points.length; index++) {
    const point: PitchPoint = points[index];
    if (!isValidPitchPoint(point)) {
      continue;
    }
    const coordinate: number | undefined = frequencyToPitchCoordinate(point.hz);
    if (coordinate !== undefined) {
      minimum = Math.min(minimum, coordinate);
      maximum = Math.max(maximum, coordinate);
    }
  }
  if (!Number.isFinite(minimum) || !Number.isFinite(maximum)) {
    return { minPitchCoordinate: current.minPitchCoordinate, maxPitchCoordinate: current.maxPitchCoordinate };
  }
  minimum -= padding;
  maximum += padding;
  if (maximum - minimum < minimumSpan) {
    const center: number = (minimum + maximum) / 2;
    minimum = center - minimumSpan / 2;
    maximum = center + minimumSpan / 2;
  }
  if (minimum < TIMELINE_MIN_PITCH_COORDINATE) {
    maximum += TIMELINE_MIN_PITCH_COORDINATE - minimum;
    minimum = TIMELINE_MIN_PITCH_COORDINATE;
  }
  if (maximum > TIMELINE_MAX_PITCH_COORDINATE) {
    minimum -= maximum - TIMELINE_MAX_PITCH_COORDINATE;
    maximum = TIMELINE_MAX_PITCH_COORDINATE;
  }
  return {
    minPitchCoordinate: Math.max(TIMELINE_MIN_PITCH_COORDINATE, minimum),
    maxPitchCoordinate: Math.min(TIMELINE_MAX_PITCH_COORDINATE, maximum)
  };
}

export function panPitchRange(current: TimelinePitchRange, deltaPitchCoordinate: number,
  verticalLocked: boolean): TimelinePitchRange {
  if (verticalLocked || !Number.isFinite(deltaPitchCoordinate) ||
    current.maxPitchCoordinate <= current.minPitchCoordinate) {
    return { minPitchCoordinate: current.minPitchCoordinate, maxPitchCoordinate: current.maxPitchCoordinate };
  }
  const span: number = current.maxPitchCoordinate - current.minPitchCoordinate;
  let minimum: number = current.minPitchCoordinate + deltaPitchCoordinate;
  minimum = Math.max(TIMELINE_MIN_PITCH_COORDINATE,
    Math.min(TIMELINE_MAX_PITCH_COORDINATE - span, minimum));
  return { minPitchCoordinate: minimum, maxPitchCoordinate: minimum + span };
}
