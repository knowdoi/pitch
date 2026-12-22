import { describe, expect, it } from '@ohos/hypium';
import { ArchiveDirectoryKind, classifyArchiveDirectoryName, parseArchiveManifestJson,
  validateRecoveredArchiveAudio } from '../main/ets/services/archive/recovery/ArchiveRecoveryModel';
import { createPcm16WavHeader } from '../main/ets/domain/archive/Pcm16Wav';

function validManifestJson(): string {
  return JSON.stringify({
    schemaVersion: 1,
    id: '123e4567-e89b-42d3-a456-426614174000',
    title: '自由录音',
    createdAtEpochMs: 1000,
    updatedAtEpochMs: 1000,
    state: 'READY',
    sourceMode: 'FREE_RECORDING',
    sampleRateHz: 22050,
    channelCount: 1,
    bitDepth: 16,
    sampleCount: 22050,
    durationMs: 1000,
    audioRelativePath: 'audio.wav',
    pitchRelativePath: 'pitch.jsonl',
    waveformRelativePath: 'waveform.bin',
    audioByteLength: 44144,
    pitchComplete: true
  });
}

export default function archiveRecoveryTest() {
  describe('Archive recovery model', () => {
    it('classifies committed, pending, reserved and invalid directory names', 0, () => {
      expect(classifyArchiveDirectoryName('123e4567-e89b-42d3-a456-426614174000'))
        .assertEqual(ArchiveDirectoryKind.ARCHIVE);
      expect(classifyArchiveDirectoryName('.pending-123')).assertEqual(ArchiveDirectoryKind.PENDING);
      expect(classifyArchiveDirectoryName('trash')).assertEqual(ArchiveDirectoryKind.RESERVED);
      expect(classifyArchiveDirectoryName('not-an-id')).assertEqual(ArchiveDirectoryKind.INVALID);
    });

    it('parses a complete canonical manifest and rejects unsafe or mistyped input', 0, () => {
      const parsed = parseArchiveManifestJson(validManifestJson());
      expect(parsed.ok).assertTrue();
      expect(parsed.value?.title).assertEqual('自由录音');

      const unsafe: Record<string, Object> = JSON.parse(validManifestJson()) as Record<string, Object>;
      unsafe['audioRelativePath'] = '../audio.wav';
      expect(parseArchiveManifestJson(JSON.stringify(unsafe)).ok).assertFalse();
      const missing: Record<string, Object> = JSON.parse(validManifestJson()) as Record<string, Object>;
      missing['sampleCount'] = '22050';
      expect(parseArchiveManifestJson(JSON.stringify(missing)).ok).assertFalse();
    });

    it('matches recovered WAV headers against authoritative manifest metadata', 0, () => {
      const parsed = parseArchiveManifestJson(validManifestJson());
      expect(parsed.ok).assertTrue();
      if (parsed.value === undefined) {
        return;
      }
      const header = createPcm16WavHeader(22050, 1, 22050);
      expect(header !== undefined).assertTrue();
      if (header === undefined) {
        return;
      }
      expect(validateRecoveredArchiveAudio(parsed.value, header, 44144).ok).assertTrue();
      expect(validateRecoveredArchiveAudio(parsed.value, header, 44142).ok).assertFalse();
    });
  });
}
