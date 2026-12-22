import { describe, expect, it } from '@ohos/hypium';
import { PitchPoint } from '../main/ets/domain/pitch/PitchPoint';
import {
  buildTimelineTicks,
  chooseTimelineTickSamples,
  clipPitchPoints,
  clipWaveformBuckets,
  frequencyToPitchCoordinate,
  panPitchRange,
  panViewportStartSample,
  pitchCoordinateToY,
  resolveFollowStartSample,
  resolvePitchRange,
  sampleIndexToX,
  TimelinePitchRange,
  TimelineViewport,
  TimelineWaveformBucket,
  xToSampleIndex,
  zoomSamplesPerPixel
} from '../main/ets/domain/timeline/TimelineModel';

export default function timelineModelTest() {
  describe('TimelineModel', () => {
    it('uses the confirmed pitch coordinate scale', 0, () => {
      expect(frequencyToPitchCoordinate(440)).assertEqual(49);
      expect(frequencyToPitchCoordinate(220)).assertEqual(37);
      expect(frequencyToPitchCoordinate(880)).assertEqual(61);
      expect(frequencyToPitchCoordinate(0) === undefined).assertTrue();
    });

    it('round trips integer sample positions at the viewport boundary', 0, () => {
      expect(sampleIndexToX(22050, 11025, 220.5)).assertEqual(50);
      expect(xToSampleIndex(50, 11025, 220.5)).assertEqual(22050);
      expect(pitchCoordinateToY(49, 13, 85, 360)).assertEqual(180);
    });

    it('builds stable time ticks and follows the cursor at the anchor', 0, () => {
      const viewport: TimelineViewport = {
        width: 300,
        height: 200,
        sampleRateHz: 22050,
        startSampleIndex: 0,
        samplesPerPixel: 735,
        minPitchCoordinate: 13,
        maxPitchCoordinate: 85
      };
      expect(chooseTimelineTickSamples(22050, 735, 72)).assertEqual(110250);
      expect(buildTimelineTicks(viewport, 72).length > 0).assertTrue();
      expect(resolveFollowStartSample(0, 9000, 10000, true)).assertEqual(1000);
      expect(resolveFollowStartSample(2000, 1000, 10000, true)).assertEqual(1000);
    });

    it('clamps pan and zoom without producing negative sample positions', 0, () => {
      expect(panViewportStartSample(100, -20, 10)).assertEqual(0);
      expect(zoomSamplesPerPixel(100, 0.1, 20, 500)).assertEqual(20);
      expect(zoomSamplesPerPixel(100, 10, 20, 500)).assertEqual(500);
    });

    it('auto fits and manually pans the vertical pitch viewport within A0-C8', 0, () => {
      const initial: TimelinePitchRange = { minPitchCoordinate: 13, maxPitchCoordinate: 85 };
      const fitted = resolvePitchRange([{
        sessionId: '11111111-1111-4111-8111-111111111111',
        sampleIndex: 0,
        hz: 440,
        confidence: 1
      }], initial, false);
      expect(fitted.maxPitchCoordinate - fitted.minPitchCoordinate).assertEqual(24);
      expect(fitted.minPitchCoordinate <= 49).assertTrue();
      expect(fitted.maxPitchCoordinate >= 49).assertTrue();
      const panned = panPitchRange({ minPitchCoordinate: 13, maxPitchCoordinate: 37 }, -100, false);
      expect(panned.minPitchCoordinate).assertEqual(1);
      expect(panned.maxPitchCoordinate).assertEqual(25);
      const locked = panPitchRange(initial, 12, true);
      expect(locked.minPitchCoordinate).assertEqual(13);
      expect(locked.maxPitchCoordinate).assertEqual(85);
    });

    it('clips sorted archive sidecars to the visible sample range', 0, () => {
      const points: PitchPoint[] = [];
      const sampleIndexes: number[] = [0, 100, 200, 300];
      for (let index: number = 0; index < sampleIndexes.length; index++) {
        const point: PitchPoint = {
          sessionId: '11111111-1111-4111-8111-111111111111',
          sampleIndex: sampleIndexes[index],
          hz: 440,
          confidence: 1
        };
        points.push(point);
      }
      const visiblePoints = clipPitchPoints(points, 100, 200);
      expect(visiblePoints.length).assertEqual(2);
      expect(visiblePoints[0].sampleIndex).assertEqual(100);
      expect(visiblePoints[1].sampleIndex).assertEqual(200);

      const buckets: TimelineWaveformBucket[] = [];
      for (let index: number = 0; index < sampleIndexes.length; index++) {
        const bucket: TimelineWaveformBucket = {
          firstSampleIndex: sampleIndexes[index],
          sampleCount: 100,
          minAmplitude: -100,
          maxAmplitude: 100
        };
        buckets.push(bucket);
      }
      const visibleBuckets = clipWaveformBuckets(buckets, 150, 250);
      expect(visibleBuckets.length).assertEqual(2);
      expect(visibleBuckets[0].firstSampleIndex).assertEqual(100);
      expect(visibleBuckets[1].firstSampleIndex).assertEqual(200);
    });
  });
}
