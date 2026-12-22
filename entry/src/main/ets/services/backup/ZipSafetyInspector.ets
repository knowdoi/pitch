import {
  BackupSecurityLimits,
  defaultBackupSecurityLimits,
  isSafeBackupRelativePath
} from '../../domain/backup/BackupModel';

const EOCD_SIGNATURE: number = 0x06054B50;
const CENTRAL_FILE_SIGNATURE: number = 0x02014B50;
const EOCD_MIN_SIZE: number = 22;
const MAX_EOCD_SEARCH_SIZE: number = 65557;

export interface ZipDirectoryLocation {
  entryCount: number;
  directoryOffset: number;
  directorySize: number;
}

export interface SafeZipEntry {
  path: string;
  directory: boolean;
  compressedSize: number;
  uncompressedSize: number;
  crc32: number;
  compressionMethod: number;
}

export interface ZipSafetyInspection {
  safe: boolean;
  reason: string;
  expandedBytes: number;
  entries: SafeZipEntry[];
}

function readU16(bytes: Uint8Array, offset: number): number {
  return bytes[offset] | (bytes[offset + 1] << 8);
}

function readU32(bytes: Uint8Array, offset: number): number {
  return (bytes[offset] | (bytes[offset + 1] << 8) | (bytes[offset + 2] << 16) |
    (bytes[offset + 3] << 24)) >>> 0;
}

function decodeUtf8(bytes: Uint8Array): string | undefined {
  let result: string = '';
  let offset: number = 0;
  while (offset < bytes.length) {
    const first: number = bytes[offset];
    if (first <= 0x7F) {
      if (first === 0) {
        return undefined;
      }
      result += String.fromCharCode(first);
      offset += 1;
      continue;
    }
    let count: number = 0;
    let value: number = 0;
    let minimum: number = 0;
    if ((first & 0xE0) === 0xC0) {
      count = 2;
      value = first & 0x1F;
      minimum = 0x80;
    } else if ((first & 0xF0) === 0xE0) {
      count = 3;
      value = first & 0x0F;
      minimum = 0x800;
    } else if ((first & 0xF8) === 0xF0) {
      count = 4;
      value = first & 0x07;
      minimum = 0x10000;
    } else {
      return undefined;
    }
    if (offset + count > bytes.length) {
      return undefined;
    }
    for (let index: number = 1; index < count; index++) {
      const next: number = bytes[offset + index];
      if ((next & 0xC0) !== 0x80) {
        return undefined;
      }
      value = (value << 6) | (next & 0x3F);
    }
    if (value < minimum || value > 0x10FFFF || (value >= 0xD800 && value <= 0xDFFF)) {
      return undefined;
    }
    if (value <= 0xFFFF) {
      result += String.fromCharCode(value);
    } else {
      const adjusted: number = value - 0x10000;
      result += String.fromCharCode(0xD800 + (adjusted >> 10));
      result += String.fromCharCode(0xDC00 + (adjusted & 0x3FF));
    }
    offset += count;
  }
  return result;
}

export function zipTailReadLength(archiveByteLength: number): number {
  if (!Number.isSafeInteger(archiveByteLength) || archiveByteLength < EOCD_MIN_SIZE) {
    return 0;
  }
  return Math.min(archiveByteLength, MAX_EOCD_SEARCH_SIZE);
}

/** Parses a classic, single-disk ZIP EOCD. ZIP64 is intentionally rejected. */
export function locateZipCentralDirectory(tail: Uint8Array, archiveByteLength: number,
  tailArchiveOffset: number, limits: BackupSecurityLimits = defaultBackupSecurityLimits()):
  ZipDirectoryLocation | undefined {
  if (archiveByteLength < EOCD_MIN_SIZE || archiveByteLength > limits.maxCompressedBytes ||
    tailArchiveOffset < 0 || tailArchiveOffset + tail.length !== archiveByteLength) {
    return undefined;
  }
  for (let offset: number = tail.length - EOCD_MIN_SIZE; offset >= 0; offset--) {
    if (readU32(tail, offset) !== EOCD_SIGNATURE) {
      continue;
    }
    const commentLength: number = readU16(tail, offset + 20);
    if (offset + EOCD_MIN_SIZE + commentLength !== tail.length) {
      continue;
    }
    const diskNumber: number = readU16(tail, offset + 4);
    const directoryDisk: number = readU16(tail, offset + 6);
    const diskEntries: number = readU16(tail, offset + 8);
    const totalEntries: number = readU16(tail, offset + 10);
    const directorySize: number = readU32(tail, offset + 12);
    const directoryOffset: number = readU32(tail, offset + 16);
    if (diskNumber !== 0 || directoryDisk !== 0 || diskEntries !== totalEntries ||
      totalEntries === 0xFFFF || directorySize === 0xFFFFFFFF || directoryOffset === 0xFFFFFFFF ||
      totalEntries > limits.maxEntryCount || directoryOffset + directorySize > tailArchiveOffset + offset) {
      return undefined;
    }
    return {
      entryCount: totalEntries,
      directoryOffset: directoryOffset,
      directorySize: directorySize
    };
  }
  return undefined;
}

function unsafe(reason: string): ZipSafetyInspection {
  return { safe: false, reason: reason, expandedBytes: 0, entries: [] };
}

/** Validates names and metadata before any member is extracted. */
export function inspectZipCentralDirectory(directory: Uint8Array, location: ZipDirectoryLocation,
  limits: BackupSecurityLimits = defaultBackupSecurityLimits()): ZipSafetyInspection {
  if (directory.length !== location.directorySize || location.entryCount > limits.maxEntryCount) {
    return unsafe('ZIP 中央目录大小或成员数量无效');
  }
  const entries: SafeZipEntry[] = [];
  const paths: Set<string> = new Set<string>();
  let expandedBytes: number = 0;
  let offset: number = 0;
  for (let entryIndex: number = 0; entryIndex < location.entryCount; entryIndex++) {
    if (offset + 46 > directory.length || readU32(directory, offset) !== CENTRAL_FILE_SIGNATURE) {
      return unsafe('ZIP 中央目录成员损坏');
    }
    const madeByVersion: number = readU16(directory, offset + 4);
    const flags: number = readU16(directory, offset + 8);
    const method: number = readU16(directory, offset + 10);
    const crc32: number = readU32(directory, offset + 16);
    const compressedSize: number = readU32(directory, offset + 20);
    const uncompressedSize: number = readU32(directory, offset + 24);
    const nameLength: number = readU16(directory, offset + 28);
    const extraLength: number = readU16(directory, offset + 30);
    const commentLength: number = readU16(directory, offset + 32);
    const diskStart: number = readU16(directory, offset + 34);
    const externalAttributes: number = readU32(directory, offset + 38);
    const localHeaderOffset: number = readU32(directory, offset + 42);
    const nextOffset: number = offset + 46 + nameLength + extraLength + commentLength;
    if (nextOffset > directory.length || nameLength === 0 || diskStart !== 0 ||
      compressedSize === 0xFFFFFFFF || uncompressedSize === 0xFFFFFFFF ||
      localHeaderOffset === 0xFFFFFFFF || localHeaderOffset >= location.directoryOffset) {
      return unsafe('ZIP64、多磁盘或损坏成员不受支持');
    }
    if ((flags & 1) !== 0 || (method !== 0 && method !== 8)) {
      return unsafe('加密或不支持压缩算法的 ZIP 成员');
    }
    const nameBytes: Uint8Array = directory.slice(offset + 46, offset + 46 + nameLength);
    const path: string | undefined = decodeUtf8(nameBytes);
    if (path === undefined) {
      return unsafe('ZIP 成员名不是有效 UTF-8');
    }
    const directoryEntry: boolean = path.endsWith('/');
    const normalizedPath: string = directoryEntry ? path.substring(0, path.length - 1) : path;
    const foldedPath: string = normalizedPath.toLowerCase();
    if (!isSafeBackupRelativePath(normalizedPath, limits.maxPathLength) || paths.has(foldedPath)) {
      return unsafe('ZIP 包含危险路径或重复成员');
    }
    paths.add(foldedPath);

    const madeByPlatform: number = (madeByVersion >> 8) & 0xFF;
    const unixMode: number = (externalAttributes >>> 16) & 0xFFFF;
    if (madeByPlatform === 3 && (unixMode & 0xF000) === 0xA000) {
      return unsafe('ZIP 包含符号链接');
    }
    if (uncompressedSize > limits.maxEntryBytes) {
      return unsafe('ZIP 单个成员超过安全上限');
    }
    expandedBytes += uncompressedSize;
    if (!Number.isSafeInteger(expandedBytes) || expandedBytes > limits.maxExpandedBytes) {
      return unsafe('ZIP 展开大小超过安全上限');
    }
    entries.push({
      path: normalizedPath,
      directory: directoryEntry,
      compressedSize: compressedSize,
      uncompressedSize: uncompressedSize,
      crc32: crc32,
      compressionMethod: method
    });
    offset = nextOffset;
  }
  if (offset !== directory.length) {
    return unsafe('ZIP 中央目录包含未识别尾部数据');
  }
  return { safe: true, reason: '', expandedBytes: expandedBytes, entries: entries };
}
