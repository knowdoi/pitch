import { describe, expect, it } from '@ohos/hypium';
import { ArchiveManifest, ArchiveSourceMode, ArchiveState, ArchiveSortField } from '../main/ets/domain/archive/ArchiveModel';
import { createPcm16WavHeader, readPcm16WavInfo, recoverablePcm16SampleCount } from '../main/ets/domain/archive/Pcm16Wav';
import { validateArchiveManifest } from '../main/ets/domain/archive/ArchiveValidation';
import { createArchiveCommitPlan, ArchiveCommitStage, ArchiveRecoveryAction,
  recoveryActionForArchiveStage } from '../main/ets/services/archive/ArchiveCommitPlan';
import { compareArchiveIndexRecords, normalizeArchiveQuery,
  projectArchiveIndexRecord } from '../main/ets/services/database/ArchiveIndexProjection';

function validManifest(): ArchiveManifest {
  const manifest: ArchiveManifest = {
    schemaVersion: 1,
    id: '123e4567-e89b-42d3-a456-426614174000',
    title: '练习录音',
    createdAtEpochMs: 1000,
    updatedAtEpochMs: 2000,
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
  return manifest;
}

export default function archiveUnitTest() {
  describe('PCM16 WAV', () => {
    it('writes and reads exact PCM16 sizes and duration', 0, () => {
      const header: Uint8Array | undefined = createPcm16WavHeader(22050, 1, 22050);
      expect(header !== undefined).assertTrue();
      if (header === undefined) {
        return;
      }
      const info = readPcm16WavInfo(header, 44144);
      expect(info !== undefined).assertTrue();
      expect(info?.dataByteLength).assertEqual(44100);
      expect(info?.totalByteLength).assertEqual(44144);
      expect(info?.durationMs).assertEqual(1000);
    });

    it('rejects damaged sizes and partial sample blocks during recovery', 0, () => {
      const header: Uint8Array | undefined = createPcm16WavHeader(22050, 1, 22050);
      expect(header !== undefined).assertTrue();
      if (header === undefined) {
        return;
      }
      header[40] = 0;
      expect(readPcm16WavInfo(header, 44144) === undefined).assertTrue();
      expect(recoverablePcm16SampleCount(45, 1)).assertEqual(-1);
      expect(recoverablePcm16SampleCount(46, 1)).assertEqual(1);
    });
  });

  describe('Archive manifest and index', () => {
    it('accepts valid manifest and projects searchable metadata', 0, () => {
      const manifest: ArchiveManifest = validManifest();
      expect(validateArchiveManifest(manifest).valid).assertTrue();
      const record = projectArchiveIndexRecord(manifest, 'sessions/123e4567-e89b-42d3-a456-426614174000');
      expect(record.id).assertEqual(manifest.id);
      expect(record.relativeDirectory).assertEqual('sessions/123e4567-e89b-42d3-a456-426614174000');
      expect(record.audioByteLength).assertEqual(44144);
      expect(record.sampleRateHz).assertEqual(22050);
      expect(record.channelCount).assertEqual(1);
      expect(record.bitDepth).assertEqual(16);
      expect(record.sampleCount).assertEqual(22050);
    });

    it('rejects unsafe paths, inconsistent lengths, duration and schema', 0, () => {
      const manifest: ArchiveManifest = validManifest();
      manifest.audioRelativePath = '../audio.wav';
      expect(validateArchiveManifest(manifest).valid).assertFalse();
      manifest.audioRelativePath = 'audio.wav';
      manifest.waveformRelativePath = 'C:/audio.wav';
      expect(validateArchiveManifest(manifest).valid).assertFalse();
      manifest.waveformRelativePath = 'waveform.bin';
      manifest.audioByteLength = 44142;
      expect(validateArchiveManifest(manifest).valid).assertFalse();
      manifest.audioByteLength = 44144;
      manifest.durationMs = 999;
      expect(validateArchiveManifest(manifest).valid).assertFalse();
      manifest.durationMs = 1000;
      manifest.schemaVersion = 2;
      expect(validateArchiveManifest(manifest).valid).assertFalse();
      manifest.schemaVersion = 1;
      manifest.id = '..';
      expect(validateArchiveManifest(manifest).valid).assertFalse();
    });

    it('normalizes query bounds and sorts ties by stable ID', 0, () => {
      const query = normalizeArchiveQuery({ text: '  piano  ', scoreId: '  s1 ',
        sourceMode: ArchiveSourceMode.FREE_RECORDING, sortBy: ArchiveSortField.TITLE,
        descending: false, limit: 10000, offset: -2 });
      expect(query.text).assertEqual('piano');
      expect(query.scoreId).assertEqual('s1');
      expect(query.limit).assertEqual(500);
      expect(query.offset).assertEqual(0);
      const manifestA: ArchiveManifest = validManifest();
      const manifestB: ArchiveManifest = validManifest();
      manifestA.id = '123e4567-e89b-42d3-a456-426614174001';
      manifestB.id = '123e4567-e89b-42d3-a456-426614174002';
      expect(compareArchiveIndexRecords(projectArchiveIndexRecord(manifestA, 'sessions/a'),
        projectArchiveIndexRecord(manifestB, 'sessions/b'), ArchiveSortField.TITLE, false) < 0).assertTrue();
    });
  });

  describe('Archive commit intent', () => {
    it('keeps file commit ahead of rebuildable index commit', 0, () => {
      const plan = createArchiveCommitPlan();
      expect(plan.fileCommitMustPrecedeIndexCommit).assertTrue();
      expect(plan.retainWorkingSource).assertTrue();
      expect(recoveryActionForArchiveStage(ArchiveCommitStage.FILE_DIRECTORY_COMMITTED, true))
        .assertEqual(ArchiveRecoveryAction.REBUILD_INDEX_FROM_MANIFEST);
      expect(recoveryActionForArchiveStage(ArchiveCommitStage.FILE_DIRECTORY_COMMITTED, false))
        .assertEqual(ArchiveRecoveryAction.RETAIN_FILES_FOR_MANUAL_REVIEW);
    });
  });
}
