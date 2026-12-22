import { PitchPoint, isValidPitchPoint } from '../../domain/pitch/PitchPoint';

export const WAVEFORM_BIN_VERSION: number = 1;
export const WAVEFORM_BIN_HEADER_SIZE: number = 24;
export const WAVEFORM_BIN_BUCKET_SIZE: number = 4;

const MAX_UINT32: number = 0xFFFFFFFF;

export interface WaveformBinHeader {
  version: number;
  sampleRateHz: number;
  bucketSampleCount: number;
  bucketCount: number;
  totalSampleCount: number;
}

export interface WaveformBucket {
  minimum: number;
  maximum: number;
}

interface PitchJsonRecord {
  version: number;
  sessionId: string;
  sampleIndex: number;
  hz: number;
  confidence: number;
}

function isUint32(value: number): boolean {
  return Number.isSafeInteger(value) && value >= 0 && value <= MAX_UINT32;
}

function isInt16(value: number): boolean {
  return Number.isInteger(value) && value >= -32768 && value <= 32767;
}

function appendReplacementCharacter(target: number[]): void {
  target.push(0xEF);
  target.push(0xBF);
  target.push(0xBD);
}

/** Deterministic UTF-8 encoder usable by both device code and desktop ArkTS tests. */
export function encodeUtf8(value: string): Uint8Array {
  const bytes: number[] = [];
  for (let index: number = 0; index < value.length; index++) {
    const unit: number = value.charCodeAt(index);
    if (unit <= 0x7F) {
      bytes.push(unit);
    } else if (unit <= 0x7FF) {
      bytes.push(0xC0 | (unit >>> 6));
      bytes.push(0x80 | (unit & 0x3F));
    } else if (unit >= 0xD800 && unit <= 0xDBFF) {
      if (index + 1 >= value.length) {
        appendReplacementCharacter(bytes);
        continue;
      }
      const low: number = value.charCodeAt(index + 1);
      if (low < 0xDC00 || low > 0xDFFF) {
        appendReplacementCharacter(bytes);
        continue;
      }
      index += 1;
      const point: number = 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00);
      bytes.push(0xF0 | (point >>> 18));
      bytes.push(0x80 | ((point >>> 12) & 0x3F));
      bytes.push(0x80 | ((point >>> 6) & 0x3F));
      bytes.push(0x80 | (point & 0x3F));
    } else if (unit >= 0xDC00 && unit <= 0xDFFF) {
      appendReplacementCharacter(bytes);
    } else {
      bytes.push(0xE0 | (unit >>> 12));
      bytes.push(0x80 | ((unit >>> 6) & 0x3F));
      bytes.push(0x80 | (unit & 0x3F));
    }
  }
  return new Uint8Array(bytes);
}

/** Stable UTF-8 JSONL schema. Each returned byte array contains exactly one trailing newline. */
export function encodePitchJsonLine(point: PitchPoint): Uint8Array | undefined {
  if (!isValidPitchPoint(point)) {
    return undefined;
  }
  const record: PitchJsonRecord = {
    version: 1,
    sessionId: point.sessionId,
    sampleIndex: point.sampleIndex,
    hz: point.hz,
    confidence: point.confidence
  };
  const text: string = JSON.stringify(record) + '\n';
  return encodeUtf8(text);
}

/**
 * waveform.bin v1, little endian:
 * PWF1 | u16 version | u16 header size | u32 sample rate | u32 samples/bucket |
 * u32 bucket count | u32 total samples, followed by repeated i16 min/i16 max buckets.
 */
export function createWaveformBinHeader(sampleRateHz: number, bucketSampleCount: number,
  bucketCount: number, totalSampleCount: number): Uint8Array | undefined {
  if (!isUint32(sampleRateHz) || sampleRateHz === 0 || !isUint32(bucketSampleCount) ||
    bucketSampleCount === 0 || !isUint32(bucketCount) || !isUint32(totalSampleCount)) {
    return undefined;
  }
  const bytes: Uint8Array = new Uint8Array(WAVEFORM_BIN_HEADER_SIZE);
  bytes[0] = 0x50;
  bytes[1] = 0x57;
  bytes[2] = 0x46;
  bytes[3] = 0x31;
  const view: DataView = new DataView(bytes.buffer);
  view.setUint16(4, WAVEFORM_BIN_VERSION, true);
  view.setUint16(6, WAVEFORM_BIN_HEADER_SIZE, true);
  view.setUint32(8, sampleRateHz, true);
  view.setUint32(12, bucketSampleCount, true);
  view.setUint32(16, bucketCount, true);
  view.setUint32(20, totalSampleCount, true);
  return bytes;
}

export function readWaveformBinHeader(bytes: Uint8Array): WaveformBinHeader | undefined {
  if (bytes.byteLength < WAVEFORM_BIN_HEADER_SIZE || bytes[0] !== 0x50 || bytes[1] !== 0x57 ||
    bytes[2] !== 0x46 || bytes[3] !== 0x31) {
    return undefined;
  }
  const view: DataView = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const version: number = view.getUint16(4, true);
  const headerSize: number = view.getUint16(6, true);
  const sampleRateHz: number = view.getUint32(8, true);
  const bucketSampleCount: number = view.getUint32(12, true);
  if (version !== WAVEFORM_BIN_VERSION || headerSize !== WAVEFORM_BIN_HEADER_SIZE ||
    sampleRateHz === 0 || bucketSampleCount === 0) {
    return undefined;
  }
  const header: WaveformBinHeader = {
    version: version,
    sampleRateHz: sampleRateHz,
    bucketSampleCount: bucketSampleCount,
    bucketCount: view.getUint32(16, true),
    totalSampleCount: view.getUint32(20, true)
  };
  return header;
}

export function encodeWaveformBucket(minimum: number, maximum: number): Uint8Array | undefined {
  if (!isInt16(minimum) || !isInt16(maximum) || minimum > maximum) {
    return undefined;
  }
  const bytes: Uint8Array = new Uint8Array(WAVEFORM_BIN_BUCKET_SIZE);
  const view: DataView = new DataView(bytes.buffer);
  view.setInt16(0, minimum, true);
  view.setInt16(2, maximum, true);
  return bytes;
}

export function readWaveformBucket(bytes: Uint8Array, offset: number): WaveformBucket | undefined {
  if (!Number.isInteger(offset) || offset < 0 || offset + WAVEFORM_BIN_BUCKET_SIZE > bytes.byteLength) {
    return undefined;
  }
  const view: DataView = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const bucket: WaveformBucket = {
    minimum: view.getInt16(offset, true),
    maximum: view.getInt16(offset + 2, true)
  };
  return bucket;
}
