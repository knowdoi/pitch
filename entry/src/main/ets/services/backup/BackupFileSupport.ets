import { fileIo } from '@kit.CoreFileKit';
import { encodeUtf8 } from '../archive/RecordingSidecarFormat';
import { ensureDirectory } from '../files/FileSystemSupport';

const COPY_BUFFER_BYTES: number = 256 * 1024;

export function backupPathExists(path: string): boolean {
  try {
    return fileIo.accessSync(path);
  } catch (_error) {
    return false;
  }
}

export function ensureBackupDirectory(path: string): void {
  ensureDirectory(path);
}

export function removeBackupPathQuietly(path: string): void {
  if (!backupPathExists(path)) {
    return;
  }
  try {
    const stat = fileIo.lstatSync(path);
    if (stat.isDirectory()) {
      fileIo.rmdirSync(path);
    } else {
      fileIo.unlinkSync(path);
    }
  } catch (_error) {
  }
}

export function copyBackupFile(sourcePathOrUri: string, destinationPathOrUri: string,
  maxByteLength?: number): number {
  let source: fileIo.File | undefined;
  let destination: fileIo.File | undefined;
  let total: number = 0;
  try {
    source = fileIo.openSync(sourcePathOrUri, fileIo.OpenMode.READ_ONLY);
    destination = fileIo.openSync(destinationPathOrUri,
      fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    const buffer: ArrayBuffer = new ArrayBuffer(COPY_BUFFER_BYTES);
    while (true) {
      const readLength: number = fileIo.readSync(source.fd, buffer, { length: COPY_BUFFER_BYTES });
      if (readLength === 0) {
        break;
      }
      if (readLength < 0 || readLength > COPY_BUFFER_BYTES) {
        throw new Error('Invalid backup copy read length');
      }
      let written: number = 0;
      while (written < readLength) {
        const remaining: ArrayBuffer = buffer.slice(written, readLength);
        const count: number = fileIo.writeSync(destination.fd, remaining, { length: remaining.byteLength });
        if (count <= 0 || count > remaining.byteLength) {
          throw new Error('Invalid backup copy write length');
        }
        written += count;
      }
      total += readLength;
      if (maxByteLength !== undefined && total > maxByteLength) {
        throw new Error('Backup copy exceeds the configured limit');
      }
    }
    fileIo.fsyncSync(destination.fd);
    return total;
  } finally {
    if (destination !== undefined) {
      try {
        fileIo.closeSync(destination);
      } catch (_error) {
      }
    }
    if (source !== undefined) {
      try {
        fileIo.closeSync(source);
      } catch (_error) {
      }
    }
  }
}

export function writeBackupTextFile(path: string, text: string): void {
  const bytes: Uint8Array = encodeUtf8(text);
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
        throw new Error('Invalid backup text write length');
      }
      written += count;
    }
    fileIo.fsyncSync(file.fd);
  } finally {
    if (file !== undefined) {
      try {
        fileIo.closeSync(file);
      } catch (_error) {
      }
    }
  }
}

export function readBackupFileRange(path: string, offset: number, length: number): Uint8Array {
  if (!Number.isSafeInteger(offset) || offset < 0 || !Number.isSafeInteger(length) || length < 0) {
    throw new Error('Invalid backup file range');
  }
  let file: fileIo.File | undefined;
  try {
    file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
    fileIo.lseek(file.fd, offset, fileIo.WhenceType.SEEK_SET);
    const buffer: ArrayBuffer = new ArrayBuffer(length);
    let total: number = 0;
    while (total < length) {
      const remaining: number = length - total;
      const target: ArrayBuffer = new ArrayBuffer(remaining);
      const readLength: number = fileIo.readSync(file.fd, target, { length: remaining });
      if (readLength <= 0 || readLength > remaining) {
        throw new Error('Backup file range is truncated');
      }
      new Uint8Array(buffer).set(new Uint8Array(target, 0, readLength), total);
      total += readLength;
    }
    return new Uint8Array(buffer);
  } finally {
    if (file !== undefined) {
      try {
        fileIo.closeSync(file);
      } catch (_error) {
      }
    }
  }
}

export function joinBackupPath(root: string, relativePath: string): string {
  return root.endsWith('/') ? root + relativePath : root + '/' + relativePath;
}
