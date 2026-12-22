export const PCM16_WAV_HEADER_SIZE: number = 44;
const PCM_FORMAT: number = 1;
const PCM16_BITS_PER_SAMPLE: number = 16;
const MAX_UINT32: number = 4294967295;

export interface Pcm16WavInfo {
  sampleRateHz: number;
  channelCount: number;
  sampleCount: number;
  dataByteLength: number;
  totalByteLength: number;
  durationMs: number;
}

function writeAscii(target: Uint8Array, offset: number, value: string): void {
  for (let index: number = 0; index < value.length; index++) {
    target[offset + index] = value.charCodeAt(index);
  }
}

function writeUint16Le(target: Uint8Array, offset: number, value: number): void {
  target[offset] = value & 255;
  target[offset + 1] = (value >>> 8) & 255;
}

function writeUint32Le(target: Uint8Array, offset: number, value: number): void {
  target[offset] = value & 255;
  target[offset + 1] = (value >>> 8) & 255;
  target[offset + 2] = (value >>> 16) & 255;
  target[offset + 3] = (value >>> 24) & 255;
}

function readUint16Le(source: Uint8Array, offset: number): number {
  return source[offset] + source[offset + 1] * 256;
}

function readUint32Le(source: Uint8Array, offset: number): number {
  return source[offset] + source[offset + 1] * 256 + source[offset + 2] * 65536 +
    source[offset + 3] * 16777216;
}

function matchesAscii(source: Uint8Array, offset: number, value: string): boolean {
  for (let index: number = 0; index < value.length; index++) {
    if (source[offset + index] !== value.charCodeAt(index)) {
      return false;
    }
  }
  return true;
}

export function pcm16DataByteLength(sampleCount: number, channelCount: number): number {
  if (!Number.isInteger(sampleCount) || sampleCount < 0 ||
    !Number.isInteger(channelCount) || channelCount <= 0) {
    return -1;
  }
  const byteLength: number = sampleCount * channelCount * 2;
  if (!Number.isSafeInteger(byteLength) || byteLength > MAX_UINT32 - 36) {
    return -1;
  }
  return byteLength;
}

export function pcm16DurationMs(sampleCount: number, sampleRateHz: number): number {
  if (!Number.isInteger(sampleCount) || sampleCount < 0 ||
    !Number.isInteger(sampleRateHz) || sampleRateHz <= 0) {
    return -1;
  }
  return Math.floor(sampleCount * 1000 / sampleRateHz);
}

export function createPcm16WavHeader(sampleRateHz: number, channelCount: number,
  sampleCount: number): Uint8Array | undefined {
  const dataByteLength: number = pcm16DataByteLength(sampleCount, channelCount);
  if (!Number.isInteger(sampleRateHz) || sampleRateHz <= 0 || sampleRateHz > MAX_UINT32 ||
    channelCount > 65535 || dataByteLength < 0) {
    return undefined;
  }
  const blockAlign: number = channelCount * 2;
  const byteRate: number = sampleRateHz * blockAlign;
  if (!Number.isSafeInteger(byteRate) || byteRate > MAX_UINT32) {
    return undefined;
  }

  const header: Uint8Array = new Uint8Array(PCM16_WAV_HEADER_SIZE);
  writeAscii(header, 0, 'RIFF');
  writeUint32Le(header, 4, dataByteLength + 36);
  writeAscii(header, 8, 'WAVE');
  writeAscii(header, 12, 'fmt ');
  writeUint32Le(header, 16, 16);
  writeUint16Le(header, 20, PCM_FORMAT);
  writeUint16Le(header, 22, channelCount);
  writeUint32Le(header, 24, sampleRateHz);
  writeUint32Le(header, 28, byteRate);
  writeUint16Le(header, 32, blockAlign);
  writeUint16Le(header, 34, PCM16_BITS_PER_SAMPLE);
  writeAscii(header, 36, 'data');
  writeUint32Le(header, 40, dataByteLength);
  return header;
}

export function readPcm16WavInfo(header: Uint8Array, totalByteLength: number): Pcm16WavInfo | undefined {
  if (header.length < PCM16_WAV_HEADER_SIZE || !Number.isInteger(totalByteLength) ||
    totalByteLength < PCM16_WAV_HEADER_SIZE ||
    !matchesAscii(header, 0, 'RIFF') || !matchesAscii(header, 8, 'WAVE') ||
    !matchesAscii(header, 12, 'fmt ') || !matchesAscii(header, 36, 'data')) {
    return undefined;
  }

  const riffSize: number = readUint32Le(header, 4);
  const formatChunkSize: number = readUint32Le(header, 16);
  const audioFormat: number = readUint16Le(header, 20);
  const channelCount: number = readUint16Le(header, 22);
  const sampleRateHz: number = readUint32Le(header, 24);
  const byteRate: number = readUint32Le(header, 28);
  const blockAlign: number = readUint16Le(header, 32);
  const bitsPerSample: number = readUint16Le(header, 34);
  const dataByteLength: number = readUint32Le(header, 40);

  if (formatChunkSize !== 16 || audioFormat !== PCM_FORMAT || channelCount <= 0 ||
    sampleRateHz <= 0 || bitsPerSample !== PCM16_BITS_PER_SAMPLE ||
    blockAlign !== channelCount * 2 || byteRate !== sampleRateHz * blockAlign ||
    dataByteLength % blockAlign !== 0 || riffSize !== dataByteLength + 36 ||
    totalByteLength !== dataByteLength + PCM16_WAV_HEADER_SIZE) {
    return undefined;
  }

  const sampleCount: number = dataByteLength / blockAlign;
  const info: Pcm16WavInfo = {
    sampleRateHz: sampleRateHz,
    channelCount: channelCount,
    sampleCount: sampleCount,
    dataByteLength: dataByteLength,
    totalByteLength: totalByteLength,
    durationMs: pcm16DurationMs(sampleCount, sampleRateHz)
  };
  return info;
}

export function recoverablePcm16SampleCount(totalByteLength: number, channelCount: number): number {
  if (!Number.isInteger(totalByteLength) || totalByteLength < PCM16_WAV_HEADER_SIZE ||
    !Number.isInteger(channelCount) || channelCount <= 0) {
    return -1;
  }
  const dataByteLength: number = totalByteLength - PCM16_WAV_HEADER_SIZE;
  const blockAlign: number = channelCount * 2;
  if (dataByteLength % blockAlign !== 0) {
    return -1;
  }
  return dataByteLength / blockAlign;
}
