import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { abilityDelegatorRegistry } from '@kit.TestKit';
import { afterEach, beforeEach, describe, expect, it } from '@ohos/hypium';
import {
  ArchiveIndexRecord,
  ArchiveManifest,
  ARCHIVE_SCHEMA_VERSION,
  ArchiveSourceMode,
  ArchiveState
} from '../../../main/ets/domain/archive/ArchiveModel';
import { createPcm16WavHeader, pcm16DurationMs } from '../../../main/ets/domain/archive/Pcm16Wav';
import { OperationResult, success } from '../../../main/ets/domain/common/OperationResult';
import {
  ArchiveManagementService,
  trashDirectoryName
} from '../../../main/ets/services/archive/ArchiveManagementService';
import { encodeUtf8 } from '../../../main/ets/services/archive/RecordingSidecarFormat';
import {
  ArchiveIndexRebuildPort,
  ArchiveRecoveryIssue,
  ArchiveRecoveryIssueCode,
  ArchiveRecoveryService
} from '../../../main/ets/services/archive/recovery/ArchiveRecoveryService';
import { ensureDirectory } from '../../../main/ets/services/files/FileSystemSupport';

const SAMPLE_RATE_HZ: number = 8000;
const SAMPLE_COUNT: number = 8;
const AUDIO_BYTE_LENGTH: number = 44 + SAMPLE_COUNT * 2;

class CapturingRebuildPort implements ArchiveIndexRebuildPort {
  records: ArchiveIndexRecord[] = [];

  rebuild(records: ArchiveIndexRecord[]): Promise<OperationResult<void>> {
    this.records = records.slice();
    return Promise.resolve(success<void>(undefined));
  }
}

function pathExists(path: string): boolean {
  try {
    return fileIo.accessSync(path);
  } catch (_error) {
    return false;
  }
}

function removePath(path: string): void {
  if (!pathExists(path)) {
    return;
  }
  const stat = fileIo.lstatSync(path);
  if (!stat.isDirectory()) {
    fileIo.unlinkSync(path);
    return;
  }
  const names: string[] = fileIo.listFileSync(path);
  for (let index: number = 0; index < names.length; index++) {
    removePath(path + '/' + names[index]);
  }
  fileIo.rmdirSync(path);
}

function writeBytes(path: string, bytes: Uint8Array): void {
  let file: fileIo.File | undefined;
  try {
    file = fileIo.openSync(path,
      fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    let written: number = 0;
    while (written < bytes.byteLength) {
      const remaining: ArrayBuffer = bytes.buffer.slice(
        bytes.byteOffset + written, bytes.byteOffset + bytes.byteLength);
      const count: number = fileIo.writeSync(file.fd, remaining, { length: remaining.byteLength });
      if (count <= 0 || count > remaining.byteLength) {
        throw new Error('Unable to write test fixture');
      }
      written += count;
    }
    fileIo.fsyncSync(file.fd);
  } finally {
    if (file !== undefined) {
      fileIo.closeSync(file);
    }
  }
}

function writeText(path: string, text: string): void {
  writeBytes(path, encodeUtf8(text));
}

function createManifest(id: string, state: ArchiveState = ArchiveState.READY,
  updatedAtEpochMs: number = 1000): ArchiveManifest {
  return {
    schemaVersion: ARCHIVE_SCHEMA_VERSION,
    id: id,
    title: 'ohosTest archive',
    createdAtEpochMs: 1000,
    updatedAtEpochMs: updatedAtEpochMs,
    state: state,
    sourceMode: ArchiveSourceMode.FREE_RECORDING,
    sampleRateHz: SAMPLE_RATE_HZ,
    channelCount: 1,
    bitDepth: 16,
    sampleCount: SAMPLE_COUNT,
    durationMs: pcm16DurationMs(SAMPLE_COUNT, SAMPLE_RATE_HZ),
    audioRelativePath: 'audio.wav',
    pitchRelativePath: 'pitch.jsonl',
    waveformRelativePath: 'waveform.bin',
    audioByteLength: AUDIO_BYTE_LENGTH,
    pitchComplete: true
  };
}

function createArchive(root: string, manifest: ArchiveManifest): string {
  const directory: string = root + '/sessions/' + manifest.id.toLowerCase();
  ensureDirectory(directory);
  writeText(directory + '/manifest.json', JSON.stringify(manifest) + '\n');
  const header: Uint8Array | undefined = createPcm16WavHeader(
    manifest.sampleRateHz, manifest.channelCount, manifest.sampleCount);
  if (header === undefined) {
    throw new Error('Unable to create WAV fixture header');
  }
  const wav: Uint8Array = new Uint8Array(manifest.audioByteLength);
  wav.set(header, 0);
  writeBytes(directory + '/audio.wav', wav);
  writeText(directory + '/pitch.jsonl', '{"sampleIndex":0}\n');
  writeBytes(directory + '/waveform.bin', new Uint8Array([1, 2, 3, 4]));
  return directory;
}

function hasIssue(issues: ArchiveRecoveryIssue[], directoryName: string,
  code: ArchiveRecoveryIssueCode): boolean {
  for (let index: number = 0; index < issues.length; index++) {
    if (issues[index].directoryName === directoryName && issues[index].code === code) {
      return true;
    }
  }
  return false;
}

export default function archiveDeletionRecoveryTest() {
  describe('Archive deletion and recovery device integration', () => {
    let testRoot: string = '';

    beforeEach(() => {
      const context: common.Context = abilityDelegatorRegistry.getAbilityDelegator().getAppContext();
      testRoot = context.filesDir + '/ohos-test/archive-deletion-recovery-v1';
      removePath(testRoot);
      ensureDirectory(testRoot);
    });

    afterEach(() => {
      removePath(testRoot);
    });

    it('resumes a DELETING archive without overwriting a colliding trash directory', 0, () => {
      const id: string = '123e4567-e89b-42d3-a456-426614174101';
      const movedAtEpochMs: number = 2000;
      const archiveDirectory: string = createArchive(
        testRoot, createManifest(id, ArchiveState.DELETING, 1000));
      const baseName: string | undefined = trashDirectoryName(id, movedAtEpochMs);
      expect(baseName !== undefined).assertTrue();
      if (baseName === undefined) {
        return;
      }
      const collidingDirectory: string = testRoot + '/recordings/trash/' + baseName;
      ensureDirectory(collidingDirectory);
      writeText(collidingDirectory + '/sentinel.txt', 'preserve');

      const result = new ArchiveManagementService(testRoot).moveToTrash(id, movedAtEpochMs);

      expect(result.ok).assertTrue();
      expect(result.value !== undefined).assertTrue();
      if (result.value === undefined) {
        return;
      }
      expect(pathExists(archiveDirectory)).assertFalse();
      expect(pathExists(collidingDirectory + '/sentinel.txt')).assertTrue();
      expect(result.value.trashDirectory === collidingDirectory).assertFalse();
      expect(pathExists(result.value.trashDirectory + '/manifest.json')).assertTrue();
      expect(fileIo.readTextSync(result.value.trashDirectory + '/manifest.json'))
        .assertContain('"state":"DELETING"');
    });

    it('rebuilds an empty index when an archive is already in trash', 0, async () => {
      const id: string = '123e4567-e89b-42d3-a456-426614174102';
      const trashRoot: string = testRoot + '/recordings/trash/already-moved';
      ensureDirectory(trashRoot);
      writeText(trashRoot + '/manifest.json', JSON.stringify(
        createManifest(id, ArchiveState.DELETING, 2000)) + '\n');
      const index: CapturingRebuildPort = new CapturingRebuildPort();
      index.records = [{
        id: id,
        title: 'stale row',
        createdAtEpochMs: 1000,
        updatedAtEpochMs: 2000,
        durationMs: 1,
        sampleRateHz: SAMPLE_RATE_HZ,
        channelCount: 1,
        bitDepth: 16,
        sampleCount: SAMPLE_COUNT,
        sourceMode: ArchiveSourceMode.FREE_RECORDING,
        relativeDirectory: 'sessions/' + id,
        audioByteLength: AUDIO_BYTE_LENGTH,
        state: ArchiveState.DELETING
      }];

      const rebuilt = await new ArchiveRecoveryService(testRoot).rebuildIndex(index);

      expect(rebuilt.ok).assertTrue();
      expect(index.records.length).assertEqual(0);
      expect(pathExists(trashRoot + '/manifest.json')).assertTrue();
    });

    it('excludes corrupt archives while preserving every source directory', 0, () => {
      const validId: string = '123e4567-e89b-42d3-a456-426614174110';
      const missingManifestId: string = '123e4567-e89b-42d3-a456-426614174111';
      const invalidManifestId: string = '123e4567-e89b-42d3-a456-426614174112';
      const missingSidecarId: string = '123e4567-e89b-42d3-a456-426614174113';
      const invalidAudioId: string = '123e4567-e89b-42d3-a456-426614174114';
      const missingAudioId: string = '123e4567-e89b-42d3-a456-426614174115';
      createArchive(testRoot, createManifest(validId));

      const missingManifestDirectory: string = testRoot + '/sessions/' + missingManifestId;
      ensureDirectory(missingManifestDirectory);
      writeText(missingManifestDirectory + '/sentinel.txt', 'preserve');

      const invalidManifestDirectory: string = testRoot + '/sessions/' + invalidManifestId;
      ensureDirectory(invalidManifestDirectory);
      writeText(invalidManifestDirectory + '/manifest.json', '{invalid json');

      const missingSidecarDirectory: string = createArchive(testRoot, createManifest(missingSidecarId));
      fileIo.unlinkSync(missingSidecarDirectory + '/waveform.bin');

      const invalidAudioDirectory: string = createArchive(testRoot, createManifest(invalidAudioId));
      writeBytes(invalidAudioDirectory + '/audio.wav', new Uint8Array(44));

      const missingAudioDirectory: string = createArchive(testRoot, createManifest(missingAudioId));
      fileIo.unlinkSync(missingAudioDirectory + '/audio.wav');

      const result = new ArchiveRecoveryService(testRoot).scan();

      expect(result.ok).assertTrue();
      expect(result.value !== undefined).assertTrue();
      if (result.value === undefined) {
        return;
      }
      expect(result.value.records.length).assertEqual(1);
      expect(result.value.records[0].id).assertEqual(validId);
      const issues: ArchiveRecoveryIssue[] = result.value.issues;
      expect(hasIssue(issues, missingManifestId, ArchiveRecoveryIssueCode.MISSING_MANIFEST)).assertTrue();
      expect(hasIssue(issues, invalidManifestId, ArchiveRecoveryIssueCode.INVALID_MANIFEST)).assertTrue();
      expect(hasIssue(issues, missingSidecarId, ArchiveRecoveryIssueCode.MISSING_SIDECAR)).assertTrue();
      expect(hasIssue(issues, invalidAudioId, ArchiveRecoveryIssueCode.INVALID_AUDIO)).assertTrue();
      expect(hasIssue(issues, missingAudioId, ArchiveRecoveryIssueCode.INVALID_AUDIO)).assertTrue();
      expect(pathExists(missingManifestDirectory + '/sentinel.txt')).assertTrue();
      expect(pathExists(invalidManifestDirectory + '/manifest.json')).assertTrue();
      expect(pathExists(missingSidecarDirectory + '/manifest.json')).assertTrue();
      expect(pathExists(invalidAudioDirectory + '/audio.wav')).assertTrue();
      expect(pathExists(missingAudioDirectory + '/manifest.json')).assertTrue();
    });
  });
}
