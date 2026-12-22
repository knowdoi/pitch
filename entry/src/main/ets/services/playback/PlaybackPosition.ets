export const RESTART_NEAR_END_THRESHOLD_MS: number = 500;

/**
 * Resolves the actual start position. A cursor with 500 ms or less remaining
 * restarts from the beginning; 501 ms or more preserves the cursor.
 */
export function resolvePlaybackStartSample(requestedSample: number, totalSampleCount: number,
  sampleRateHz: number): number | undefined {
  if (!Number.isSafeInteger(requestedSample) || !Number.isSafeInteger(totalSampleCount) ||
    !Number.isInteger(sampleRateHz) || requestedSample < 0 || totalSampleCount < 0 ||
    requestedSample > totalSampleCount || sampleRateHz <= 0) {
    return undefined;
  }
  const remainingSamples: number = totalSampleCount - requestedSample;
  return remainingSamples * 1000 > sampleRateHz * RESTART_NEAR_END_THRESHOLD_MS ? requestedSample : 0;
}

export function playbackPositionMs(sampleIndex: number, sampleRateHz: number): number {
  if (!Number.isSafeInteger(sampleIndex) || sampleIndex < 0 ||
    !Number.isInteger(sampleRateHz) || sampleRateHz <= 0) {
    return 0;
  }
  return Math.floor(sampleIndex * 1000 / sampleRateHz);
}
