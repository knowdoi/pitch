import { describe, expect, it } from '@ohos/hypium';
import { PitchPoint } from '../main/ets/domain/pitch/PitchPoint';
import {
  createWaveformBinHeader,
  encodePitchJsonLine,
  encodeWaveformBucket,
  readWaveformBinHeader,
  readWaveformBucket,
  WAVEFORM_BIN_HEADER_SIZE
} from '../main/ets/services/archive/RecordingSidecarFormat';

export default function recordingSidecarFormatTest() {
  describe('Recording sidecar formats', () => {
    it('encodes stable newline-delimited pitch JSON', 0, () => {
      const point: PitchPoint = {
        sessionId: '123e4567-e89b-42d3-a456-426614174000',
        sampleIndex: 1024,
        hz: 440,
        confidence: 0.98
      };
      const bytes: Uint8Array | undefined = encodePitchJsonLine(point);
      expect(bytes !== undefined).assertTrue();
      if (bytes === undefined) {
        return;
      }
      expect(bytes[bytes.length - 1]).assertEqual(10);
      expect(bytes.length > 40).assertTrue();
    });

    it('round trips waveform header and signed min/max bucket', 0, () => {
      const header: Uint8Array | undefined = createWaveformBinHeader(22050, 441, 3, 1000);
      expect(header !== undefined).assertTrue();
      if (header === undefined) {
        return;
      }
      expect(header.byteLength).assertEqual(WAVEFORM_BIN_HEADER_SIZE);
      const decoded = readWaveformBinHeader(header);
      expect(decoded?.sampleRateHz).assertEqual(22050);
      expect(decoded?.bucketSampleCount).assertEqual(441);
      expect(decoded?.bucketCount).assertEqual(3);
      expect(decoded?.totalSampleCount).assertEqual(1000);

      const bucket: Uint8Array | undefined = encodeWaveformBucket(-32768, 32767);
      expect(bucket !== undefined).assertTrue();
      if (bucket === undefined) {
        return;
      }
      const decodedBucket = readWaveformBucket(bucket, 0);
      expect(decodedBucket?.minimum).assertEqual(-32768);
      expect(decodedBucket?.maximum).assertEqual(32767);
    });

    it('rejects invalid format inputs', 0, () => {
      expect(createWaveformBinHeader(0, 441, 0, 0) === undefined).assertTrue();
      expect(encodeWaveformBucket(10, -10) === undefined).assertTrue();
      expect(readWaveformBinHeader(new Uint8Array(8)) === undefined).assertTrue();
    });
  });
}
