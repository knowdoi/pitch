import { fileIo } from '@kit.CoreFileKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';

const DIGEST_BUFFER_BYTES: number = 256 * 1024;

export interface FileSha256Result {
  byteLength: number;
  sha256: string;
}

function bytesToLowerHex(bytes: Uint8Array): string {
  let value: string = '';
  for (let index: number = 0; index < bytes.length; index++) {
    const text: string = bytes[index].toString(16);
    value += text.length === 1 ? '0' + text : text;
  }
  return value;
}

/** Computes SHA-256 incrementally so large WAV files are never loaded as one buffer. */
export async function sha256File(path: string): Promise<FileSha256Result> {
  const stat = fileIo.statSync(path);
  if (!stat.isFile() || stat.size < 0) {
    throw new Error('SHA-256 source is not a regular file');
  }
  const md: cryptoFramework.Md = cryptoFramework.createMd('SHA256');
  let file: fileIo.File | undefined;
  let total: number = 0;
  try {
    file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
    const buffer: ArrayBuffer = new ArrayBuffer(DIGEST_BUFFER_BYTES);
    while (true) {
      const readLength: number = fileIo.readSync(file.fd, buffer, { length: DIGEST_BUFFER_BYTES });
      if (readLength === 0) {
        break;
      }
      if (readLength < 0 || readLength > DIGEST_BUFFER_BYTES) {
        throw new Error('Invalid SHA-256 read length');
      }
      const data: Uint8Array = readLength === DIGEST_BUFFER_BYTES ?
        new Uint8Array(buffer) : new Uint8Array(buffer.slice(0, readLength));
      await md.update({ data: data });
      total += readLength;
    }
    if (total !== stat.size) {
      throw new Error('SHA-256 source length changed while reading');
    }
    const digest: cryptoFramework.DataBlob = await md.digest();
    return { byteLength: total, sha256: bytesToLowerHex(digest.data) };
  } finally {
    if (file !== undefined) {
      try {
        fileIo.closeSync(file);
      } catch (_error) {
      }
    }
  }
}
