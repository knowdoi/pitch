import { ArchiveIndexRecord, ArchiveManifest, ArchiveQuery, ArchiveSortField } from '../../domain/archive/ArchiveModel';

export const DEFAULT_ARCHIVE_QUERY_LIMIT: number = 100;
export const MAX_ARCHIVE_QUERY_LIMIT: number = 500;

export function projectArchiveIndexRecord(manifest: ArchiveManifest,
  relativeDirectory: string): ArchiveIndexRecord {
  const record: ArchiveIndexRecord = {
    id: manifest.id,
    title: manifest.title,
    createdAtEpochMs: manifest.createdAtEpochMs,
    updatedAtEpochMs: manifest.updatedAtEpochMs,
    durationMs: manifest.durationMs,
    sampleRateHz: manifest.sampleRateHz,
    channelCount: manifest.channelCount,
    bitDepth: manifest.bitDepth,
    sampleCount: manifest.sampleCount,
    sourceMode: manifest.sourceMode,
    relativeDirectory: relativeDirectory,
    audioByteLength: manifest.audioByteLength,
    state: manifest.state
  };
  if (manifest.scoreId !== undefined) {
    record.scoreId = manifest.scoreId;
  }
  if (manifest.audioSha256 !== undefined) {
    record.audioSha256 = manifest.audioSha256;
  }
  return record;
}

export function normalizeArchiveQuery(query: ArchiveQuery): ArchiveQuery {
  const text: string = query.text === undefined ? '' : query.text.trim();
  const scoreId: string = query.scoreId === undefined ? '' : query.scoreId.trim();
  let limit: number = query.limit;
  if (!Number.isInteger(limit) || limit <= 0) {
    limit = DEFAULT_ARCHIVE_QUERY_LIMIT;
  }
  if (limit > MAX_ARCHIVE_QUERY_LIMIT) {
    limit = MAX_ARCHIVE_QUERY_LIMIT;
  }
  let offset: number = query.offset;
  if (!Number.isInteger(offset) || offset < 0) {
    offset = 0;
  }
  let sortBy: ArchiveSortField = ArchiveSortField.CREATED_AT;
  if (query.sortBy === ArchiveSortField.CREATED_AT || query.sortBy === ArchiveSortField.UPDATED_AT ||
    query.sortBy === ArchiveSortField.TITLE || query.sortBy === ArchiveSortField.DURATION) {
    sortBy = query.sortBy;
  }
  const normalized: ArchiveQuery = {
    text: text,
    scoreId: scoreId,
    sourceMode: query.sourceMode,
    sortBy: sortBy,
    descending: query.descending,
    limit: limit,
    offset: offset
  };
  return normalized;
}

function compareNumber(left: number, right: number): number {
  if (left < right) {
    return -1;
  }
  if (left > right) {
    return 1;
  }
  return 0;
}

function compareText(left: string, right: string): number {
  if (left < right) {
    return -1;
  }
  if (left > right) {
    return 1;
  }
  return 0;
}

export function compareArchiveIndexRecords(left: ArchiveIndexRecord, right: ArchiveIndexRecord,
  sortBy: ArchiveSortField, descending: boolean): number {
  let comparison: number = 0;
  switch (sortBy) {
    case ArchiveSortField.UPDATED_AT:
      comparison = compareNumber(left.updatedAtEpochMs, right.updatedAtEpochMs);
      break;
    case ArchiveSortField.TITLE:
      comparison = compareText(left.title.toLowerCase(), right.title.toLowerCase());
      break;
    case ArchiveSortField.DURATION:
      comparison = compareNumber(left.durationMs, right.durationMs);
      break;
    case ArchiveSortField.CREATED_AT:
    default:
      comparison = compareNumber(left.createdAtEpochMs, right.createdAtEpochMs);
      break;
  }
  if (comparison === 0) {
    comparison = compareText(left.id, right.id);
  }
  return descending ? -comparison : comparison;
}
