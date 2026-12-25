import { describe, expect, it } from '@ohos/hypium';
import { ArchiveSourceMode } from '../main/ets/domain/archive/ArchiveModel';
import { ArchiveCommitRequest, buildArchiveManifest } from '../main/ets/services/archive/ArchiveCommitService';
import { recordingFiles, WorkingRecording } from '../main/ets/services/archive/RecordingSource';
import { projectArchiveIndexRecord } from '../main/ets/services/database/ArchiveIndexProjection';

function validRequest(): ArchiveCommitRequest {
  return {
    workingWav: {
      sessionId: 'capture-1',
      filePath: '/data/storage/el2/base/files/recordings/working/capture-1.wav',
      sampleRateHz: 22050,
      sampleCount: 22050,
      durationMs: 1000,
      totalByteLength: 44144
    },
    workingSidecars: {
      sessionId: 'capture-1',
      pitchFilePath: '/data/storage/el2/base/files/recordings/working/capture-1.pitch.jsonl',
      waveformFilePath: '/data/storage/el2/base/files/recordings/working/capture-1.waveform.bin',
      pitchPointCount: 20,
      waveformBucketCount: 50,
      bucketSampleCount: 441,
      totalSampleCount: 22050
    },
    title: '  自由录音  ',
    sourceMode: ArchiveSourceMode.FREE_RECORDING,
    pitchComplete: true
  };
}

export default function archiveCommitServiceTest() {
  describe('ArchiveCommitService manifest', () => {
    it('uses the working files for preview and export until the archive is saved', 0, () => {
      const request = validRequest();
      const working = new WorkingRecording({
        wav: request.workingWav, sidecars: request.workingSidecars, pitchComplete: true
      }, request.title);
      const files = recordingFiles('/files', working);
      expect(files.audio).assertEqual(request.workingWav.filePath);
      expect(files.pitch).assertEqual(request.workingSidecars.pitchFilePath);
      expect(files.waveform).assertEqual(request.workingSidecars.waveformFilePath);
      const result = buildArchiveManifest(request, '123e4567-e89b-42d3-a456-426614174000', 1000);
      expect(result.value !== undefined).assertTrue();
      if (result.value !== undefined) {
        const archive = projectArchiveIndexRecord(result.value, 'archives/saved');
        const saved = recordingFiles('/files', archive);
        expect(saved.audio).assertEqual('/files/archives/saved/audio.wav');
        expect(saved.pitch).assertEqual('/files/archives/saved/pitch.jsonl');
        expect(saved.waveform).assertEqual('/files/archives/saved/waveform.bin');
        expect(archive.sampleCount).assertEqual(working.sampleCount);
      }
    });

    it('builds a ready manifest with normalized metadata and fixed relative files', 0, () => {
      const result = buildArchiveManifest(validRequest(), '123e4567-e89b-42d3-a456-426614174000', 1000);
      expect(result.ok).assertTrue();
      expect(result.value?.title).assertEqual('自由录音');
      expect(result.value?.audioRelativePath).assertEqual('audio.wav');
      expect(result.value?.pitchRelativePath).assertEqual('pitch.jsonl');
      expect(result.value?.waveformRelativePath).assertEqual('waveform.bin');
      expect(result.value?.audioByteLength).assertEqual(44144);
    });

    it('rejects non-UUID IDs and inconsistent finalized WAV metadata', 0, () => {
      const invalidId = buildArchiveManifest(validRequest(), 'capture-1', 1000);
      expect(invalidId.ok).assertFalse();
      const request: ArchiveCommitRequest = validRequest();
      request.workingWav.totalByteLength = 44142;
      const invalidLength = buildArchiveManifest(request, '123e4567-e89b-42d3-a456-426614174000', 1000);
      expect(invalidLength.ok).assertFalse();
    });
  });
}
