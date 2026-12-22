import { describe, expect, it } from '@ohos/hypium';
import {
  ArchiveManifest,
  ARCHIVE_SCHEMA_VERSION,
  ArchiveSourceMode,
  ArchiveState
} from '../main/ets/domain/archive/ArchiveModel';
import {
  buildDeletingManifest,
  buildRenamedManifest,
  isArchiveUuid,
  trashDirectoryName
} from '../main/ets/services/archive/ArchiveManagementService';

function validManifest(): ArchiveManifest {
  return {
    schemaVersion: ARCHIVE_SCHEMA_VERSION,
    id: '123e4567-e89b-42d3-a456-426614174000',
    title: '原始标题',
    createdAtEpochMs: 1000,
    updatedAtEpochMs: 1000,
    state: ArchiveState.READY,
    sourceMode: ArchiveSourceMode.FREE_RECORDING,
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
  };
}

export default function archiveManagementServiceTest() {
  describe('ArchiveManagementService domain rules', () => {
    it('renames while preserving archive identity and audio metadata', 0, () => {
      const result = buildRenamedManifest(validManifest(), '  新标题  ', 2000);
      expect(result.ok).assertTrue();
      expect(result.value?.title).assertEqual('新标题');
      expect(result.value?.id).assertEqual('123e4567-e89b-42d3-a456-426614174000');
      expect(result.value?.sampleCount).assertEqual(22050);
      expect(result.value?.state).assertEqual(ArchiveState.READY);
    });

    it('marks a valid archive deleting without changing its content paths', 0, () => {
      const result = buildDeletingManifest(validManifest(), 3000);
      expect(result.ok).assertTrue();
      expect(result.value?.state).assertEqual(ArchiveState.DELETING);
      expect(result.value?.audioRelativePath).assertEqual('audio.wav');
      expect(result.value?.updatedAtEpochMs).assertEqual(3000);
    });

    it('rejects stale times, invalid titles, and unsafe archive identifiers', 0, () => {
      expect(buildRenamedManifest(validManifest(), '   ', 2000).ok).assertFalse();
      const incomplete: ArchiveManifest = validManifest();
      incomplete.state = ArchiveState.INCOMPLETE;
      expect(buildRenamedManifest(incomplete, '新标题', 2000).ok).assertFalse();
      expect(buildDeletingManifest(incomplete, 2000).ok).assertFalse();
      expect(buildDeletingManifest(validManifest(), 999).ok).assertFalse();
      expect(isArchiveUuid('../session')).assertFalse();
      expect(trashDirectoryName('../session', 3000) === undefined).assertTrue();
      expect(trashDirectoryName('123e4567-e89b-42d3-a456-426614174000', 3000))
        .assertEqual('123e4567-e89b-42d3-a456-426614174000-3000');
    });
  });
}
