import { ValueType } from '@kit.ArkData';
import {
  ArchiveQuery,
  ArchiveSortField,
  ArchiveSourceMode,
  ArchiveState
} from '../../domain/archive/ArchiveModel';
import { normalizeArchiveQuery } from './ArchiveIndexProjection';

export interface ArchiveIndexQuery extends ArchiveQuery {
  state?: ArchiveState;
}

export interface ArchiveRdbQueryPlan {
  sql: string;
  args: ValueType[];
}

const SELECT_COLUMNS: string =
  'id, title, created_at, updated_at, duration_ms, sample_rate_hz, channel_count, bit_depth, sample_count, ' +
  'source_mode, score_id, relative_directory, ' +
  'audio_byte_length, audio_sha256, state';

function escapeLike(value: string): string {
  return value.replaceAll('\\', '\\\\').replaceAll('%', '\\%').replaceAll('_', '\\_');
}

function sortColumn(sortBy: ArchiveSortField): string {
  switch (sortBy) {
    case ArchiveSortField.UPDATED_AT:
      return 'updated_at';
    case ArchiveSortField.TITLE:
      return 'title COLLATE NOCASE';
    case ArchiveSortField.DURATION:
      return 'duration_ms';
    case ArchiveSortField.CREATED_AT:
    default:
      return 'created_at';
  }
}

/** Produces parameterized SQL only; user input is never interpolated into SQL text. */
export function buildArchiveRdbQueryPlan(query: ArchiveIndexQuery): ArchiveRdbQueryPlan {
  const normalized: ArchiveQuery = normalizeArchiveQuery(query);
  const clauses: string[] = [];
  const args: ValueType[] = [];
  if (normalized.text !== undefined && normalized.text.length > 0) {
    const pattern: string = '%' + escapeLike(normalized.text) + '%';
    clauses.push("(title LIKE ? ESCAPE '\\' COLLATE NOCASE OR id LIKE ? ESCAPE '\\' COLLATE NOCASE)");
    args.push(pattern);
    args.push(pattern);
  }
  if (normalized.sourceMode !== undefined) {
    clauses.push('source_mode = ?');
    args.push(normalized.sourceMode);
  }
  if (normalized.scoreId !== undefined && normalized.scoreId.length > 0) {
    clauses.push('score_id = ?');
    args.push(normalized.scoreId);
  }
  if (query.state !== undefined) {
    clauses.push('state = ?');
    args.push(query.state);
  }

  let sql: string = 'SELECT ' + SELECT_COLUMNS + ' FROM archive_index';
  if (clauses.length > 0) {
    sql += ' WHERE ' + clauses.join(' AND ');
  }
  const direction: string = normalized.descending ? 'DESC' : 'ASC';
  sql += ' ORDER BY ' + sortColumn(normalized.sortBy) + ' ' + direction + ', id ' + direction;
  sql += ' LIMIT ? OFFSET ?';
  args.push(normalized.limit);
  args.push(normalized.offset);
  return { sql: sql, args: args };
}
