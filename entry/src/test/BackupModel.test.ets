import { describe, expect, it } from '@ohos/hypium';
import {
  BACKUP_FORMAT_NAME,
  BACKUP_SCHEMA_VERSION,
  BackupPayloadEntry,
  BackupPayloadKind,
  buildBackupImportPlan,
  defaultBackupImportOptions,
  FullBackupManifest,
  isDatabaseBackupPath,
  isSafeBackupRelativePath,
  sourceArchiveIds,
  validateFullBackupManifest
} from '../main/ets/domain/backup/BackupModel';
import {
  inspectZipCentralDirectory,
  locateZipCentralDirectory,
  ZipDirectoryLocation
} from '../main/ets/services/backup/ZipSafetyInspector';

const SOURCE_ID: string = '11111111-1111-4111-8111-111111111111';
const TARGET_ID: string = '22222222-2222-4222-8222-222222222222';
const DIGEST: string = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

function entry(path: string, kind: BackupPayloadKind): BackupPayloadEntry {
  return { path: path, kind: kind, byteLength: 12, sha256: DIGEST };
}

function validManifest(includeSettings: boolean): FullBackupManifest {
  const entries: BackupPayloadEntry[] = [
    entry('sessions/' + SOURCE_ID + '/manifest.json', BackupPayloadKind.ARCHIVE_MANIFEST),
    entry('sessions/' + SOURCE_ID + '/audio.wav', BackupPayloadKind.ARCHIVE_AUDIO),
    entry('sessions/' + SOURCE_ID + '/pitch.jsonl', BackupPayloadKind.ARCHIVE_PITCH),
    entry('sessions/' + SOURCE_ID + '/waveform.bin', BackupPayloadKind.ARCHIVE_WAVEFORM)
  ];
  if (includeSettings) {
    entries.push(entry('settings/settings.json', BackupPayloadKind.SETTINGS));
  }
  return {
    format: BACKUP_FORMAT_NAME,
    schemaVersion: BACKUP_SCHEMA_VERSION,
    createdAtEpochMs: 1,
    entries: entries
  };
}

function writeU16(bytes: Uint8Array, offset: number, value: number): void {
  bytes[offset] = value & 0xFF;
  bytes[offset + 1] = (value >>> 8) & 0xFF;
}

function writeU32(bytes: Uint8Array, offset: number, value: number): void {
  bytes[offset] = value & 0xFF;
  bytes[offset + 1] = (value >>> 8) & 0xFF;
  bytes[offset + 2] = (value >>> 16) & 0xFF;
  bytes[offset + 3] = (value >>> 24) & 0xFF;
}

function asciiBytes(value: string): Uint8Array {
  const bytes: Uint8Array = new Uint8Array(value.length);
  for (let index: number = 0; index < value.length; index++) {
    bytes[index] = value.charCodeAt(index);
  }
  return bytes;
}

function centralEntry(path: string, flags: number = 0, method: number = 0,
  madeByVersion: number = 20, externalAttributes: number = 0): Uint8Array {
  const name: Uint8Array = asciiBytes(path);
  const bytes: Uint8Array = new Uint8Array(46 + name.length);
  writeU32(bytes, 0, 0x02014B50);
  writeU16(bytes, 4, madeByVersion);
  writeU16(bytes, 6, 20);
  writeU16(bytes, 8, flags);
  writeU16(bytes, 10, method);
  writeU32(bytes, 16, 1);
  writeU32(bytes, 20, 12);
  writeU32(bytes, 24, 12);
  writeU16(bytes, 28, name.length);
  writeU32(bytes, 38, externalAttributes);
  writeU32(bytes, 42, 0);
  bytes.set(name, 46);
  return bytes;
}

export default function backupModelTest() {
  describe('BackupModel', () => {
    it('accepts one complete archive and excludes database payloads', 0, () => {
      const validation = validateFullBackupManifest(validManifest(true));
      expect(validation.valid).assertTrue();
      expect(isDatabaseBackupPath('databases/archive.db')).assertTrue();
      expect(isDatabaseBackupPath('sessions/' + SOURCE_ID + '/audio.wav')).assertFalse();
      expect(sourceArchiveIds(validManifest(false))[0]).assertEqual(SOURCE_ID);
    });

    it('rejects traversal, duplicate and incomplete archive members', 0, () => {
      expect(isSafeBackupRelativePath('../audio.wav')).assertFalse();
      expect(isSafeBackupRelativePath('sessions\\audio.wav')).assertFalse();
      const manifest: FullBackupManifest = validManifest(false);
      manifest.entries.splice(3, 1);
      expect(validateFullBackupManifest(manifest).valid).assertFalse();
      const duplicate: FullBackupManifest = validManifest(false);
      duplicate.entries.push(entry('sessions/' + SOURCE_ID + '/AUDIO.WAV',
        BackupPayloadKind.ARCHIVE_AUDIO));
      expect(validateFullBackupManifest(duplicate).valid).assertFalse();
    });

    it('creates new archive ids and restores settings only by explicit opt in', 0, () => {
      expect(defaultBackupImportOptions().restoreSettings).assertFalse();
      const defaultPlan = buildBackupImportPlan(validManifest(true), [TARGET_ID]);
      expect(defaultPlan === undefined).assertFalse();
      if (defaultPlan !== undefined) {
        expect(defaultPlan.restoreSettings).assertFalse();
        expect(defaultPlan.settingsEntryPath === undefined).assertTrue();
      }
      const settingsPlan = buildBackupImportPlan(validManifest(true), [TARGET_ID],
        { restoreSettings: true });
      expect(settingsPlan === undefined).assertFalse();
      if (settingsPlan !== undefined) {
        expect(settingsPlan.restoreSettings).assertTrue();
        expect(settingsPlan.settingsEntryPath).assertEqual('settings/settings.json');
        expect(settingsPlan.archiveMappings[0].sourceArchiveId).assertEqual(SOURCE_ID);
        expect(settingsPlan.archiveMappings[0].targetArchiveId).assertEqual(TARGET_ID);
      }
      expect(buildBackupImportPlan(validManifest(false), [SOURCE_ID]) === undefined).assertTrue();
    });

    it('preflights classic ZIP metadata before extraction', 0, () => {
      const directory: Uint8Array = centralEntry('backup-manifest.json');
      const location: ZipDirectoryLocation = {
        entryCount: 1,
        directoryOffset: 100,
        directorySize: directory.length
      };
      const safe = inspectZipCentralDirectory(directory, location);
      expect(safe.safe).assertTrue();
      expect(safe.entries[0].path).assertEqual('backup-manifest.json');

      const traversal: Uint8Array = centralEntry('../audio.wav');
      expect(inspectZipCentralDirectory(traversal, {
        entryCount: 1,
        directoryOffset: 100,
        directorySize: traversal.length
      }).safe).assertFalse();
      const encrypted: Uint8Array = centralEntry('audio.wav', 1);
      expect(inspectZipCentralDirectory(encrypted, {
        entryCount: 1,
        directoryOffset: 100,
        directorySize: encrypted.length
      }).safe).assertFalse();
      const symlink: Uint8Array = centralEntry('audio.wav', 0, 0, 0x0314, 0xA0000000);
      expect(inspectZipCentralDirectory(symlink, {
        entryCount: 1,
        directoryOffset: 100,
        directorySize: symlink.length
      }).safe).assertFalse();
    });

    it('locates a single-disk classic ZIP central directory', 0, () => {
      const tail: Uint8Array = new Uint8Array(22);
      writeU32(tail, 0, 0x06054B50);
      writeU16(tail, 8, 1);
      writeU16(tail, 10, 1);
      writeU32(tail, 12, 64);
      writeU32(tail, 16, 100);
      const location = locateZipCentralDirectory(tail, 186, 164);
      expect(location === undefined).assertFalse();
      if (location !== undefined) {
        expect(location.entryCount).assertEqual(1);
        expect(location.directoryOffset).assertEqual(100);
        expect(location.directorySize).assertEqual(64);
      }
    });
  });
}
