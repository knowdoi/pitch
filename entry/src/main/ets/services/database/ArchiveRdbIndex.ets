import { common } from '@kit.AbilityKit';
import { relationalStore, ValueType } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import {
  ArchiveIndexRecord,
  ArchiveSourceMode,
  ArchiveState
} from '../../domain/archive/ArchiveModel';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';
import { ArchiveIndexQuery, buildArchiveRdbQueryPlan } from './ArchiveRdbQueryPlan';

const DATABASE_NAME: string = 'archive-index.db';
const DATABASE_SCHEMA_VERSION: number = 2;
const TABLE_NAME: string = 'archive_index';
const CREATE_TABLE_SQL: string =
  'CREATE TABLE IF NOT EXISTS archive_index (' +
  'id TEXT PRIMARY KEY NOT NULL, ' +
  'title TEXT NOT NULL, ' +
  'created_at INTEGER NOT NULL, ' +
  'updated_at INTEGER NOT NULL, ' +
  'duration_ms INTEGER NOT NULL, ' +
  'sample_rate_hz INTEGER NOT NULL, ' +
  'channel_count INTEGER NOT NULL, ' +
  'bit_depth INTEGER NOT NULL, ' +
  'sample_count INTEGER NOT NULL, ' +
  'source_mode TEXT NOT NULL, ' +
  'score_id TEXT, ' +
  'relative_directory TEXT NOT NULL, ' +
  'audio_byte_length INTEGER NOT NULL, ' +
  'audio_sha256 TEXT, ' +
  'state TEXT NOT NULL)';
const UPSERT_SQL: string =
  'INSERT INTO archive_index (' +
  'id, title, created_at, updated_at, duration_ms, sample_rate_hz, channel_count, bit_depth, sample_count, ' +
  'source_mode, score_id, relative_directory, audio_byte_length, audio_sha256, state) ' +
  'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) ' +
  'ON CONFLICT(id) DO UPDATE SET ' +
  'title=excluded.title, created_at=excluded.created_at, updated_at=excluded.updated_at, ' +
  'duration_ms=excluded.duration_ms, sample_rate_hz=excluded.sample_rate_hz, ' +
  'channel_count=excluded.channel_count, bit_depth=excluded.bit_depth, sample_count=excluded.sample_count, ' +
  'source_mode=excluded.source_mode, score_id=excluded.score_id, ' +
  'relative_directory=excluded.relative_directory, audio_byte_length=excluded.audio_byte_length, ' +
  'audio_sha256=excluded.audio_sha256, state=excluded.state';

function databaseError(operation: string, message: string, causeCode?: number): AppError {
  const error: AppError = {
    code: causeCode === 14800029 ? AppErrorCode.STORAGE_FULL : AppErrorCode.DATABASE,
    message: message,
    operation: operation,
    recoverable: true
  };
  if (causeCode !== undefined) {
    error.causeCode = causeCode;
  }
  return error;
}

function optionalValue(value?: string): ValueType {
  return value === undefined ? '' : value;
}

function recordArgs(record: ArchiveIndexRecord): ValueType[] {
  return [
    record.id,
    record.title,
    record.createdAtEpochMs,
    record.updatedAtEpochMs,
    record.durationMs,
    record.sampleRateHz,
    record.channelCount,
    record.bitDepth,
    record.sampleCount,
    record.sourceMode,
    optionalValue(record.scoreId),
    record.relativeDirectory,
    record.audioByteLength,
    optionalValue(record.audioSha256),
    record.state
  ];
}

function sourceModeFromDatabase(value: string): ArchiveSourceMode {
  if (value === ArchiveSourceMode.TRAINING_RECORDING) {
    return ArchiveSourceMode.TRAINING_RECORDING;
  }
  if (value === ArchiveSourceMode.IMPORTED_BACKUP) {
    return ArchiveSourceMode.IMPORTED_BACKUP;
  }
  if (value === ArchiveSourceMode.FREE_RECORDING) {
    return ArchiveSourceMode.FREE_RECORDING;
  }
  throw new Error('Invalid archive source mode in index');
}

function stateFromDatabase(value: string): ArchiveState {
  if (value === ArchiveState.READY) {
    return ArchiveState.READY;
  }
  if (value === ArchiveState.WORKING) {
    return ArchiveState.WORKING;
  }
  if (value === ArchiveState.INCOMPLETE) {
    return ArchiveState.INCOMPLETE;
  }
  if (value === ArchiveState.DELETING) {
    return ArchiveState.DELETING;
  }
  throw new Error('Invalid archive state in index');
}

function recordFromResultSet(result: relationalStore.ResultSet): ArchiveIndexRecord {
  const scoreId: string = result.getString(result.getColumnIndex('score_id'));
  const audioSha256: string = result.getString(result.getColumnIndex('audio_sha256'));
  const record: ArchiveIndexRecord = {
    id: result.getString(result.getColumnIndex('id')),
    title: result.getString(result.getColumnIndex('title')),
    createdAtEpochMs: result.getLong(result.getColumnIndex('created_at')),
    updatedAtEpochMs: result.getLong(result.getColumnIndex('updated_at')),
    durationMs: result.getLong(result.getColumnIndex('duration_ms')),
    sampleRateHz: result.getLong(result.getColumnIndex('sample_rate_hz')),
    channelCount: result.getLong(result.getColumnIndex('channel_count')),
    bitDepth: result.getLong(result.getColumnIndex('bit_depth')),
    sampleCount: result.getLong(result.getColumnIndex('sample_count')),
    sourceMode: sourceModeFromDatabase(result.getString(result.getColumnIndex('source_mode'))),
    relativeDirectory: result.getString(result.getColumnIndex('relative_directory')),
    audioByteLength: result.getLong(result.getColumnIndex('audio_byte_length')),
    state: stateFromDatabase(result.getString(result.getColumnIndex('state')))
  };
  if (scoreId.length > 0) {
    record.scoreId = scoreId;
  }
  if (audioSha256.length > 0) {
    record.audioSha256 = audioSha256;
  }
  return record;
}

/** Rebuildable SQLite/RDB projection; archive files and manifests remain authoritative. */
export class ArchiveRdbIndex {
  private readonly context: common.Context;
  private store?: relationalStore.RdbStore;

  constructor(context: common.Context) {
    this.context = context;
  }

  async initialize(): Promise<OperationResult<void>> {
    try {
      await this.ensureStore();
      return success<void>(undefined);
    } catch (err) {
      return failure<void>(this.fromException('initialize', err, '无法初始化存档索引'));
    }
  }

  async upsert(record: ArchiveIndexRecord): Promise<OperationResult<void>> {
    try {
      const store: relationalStore.RdbStore = await this.ensureStore();
      await store.executeSql(UPSERT_SQL, recordArgs(record));
      return success<void>(undefined);
    } catch (err) {
      return failure<void>(this.fromException('upsert', err, '无法更新存档索引'));
    }
  }

  async getById(id: string): Promise<OperationResult<ArchiveIndexRecord | undefined>> {
    let resultSet: relationalStore.ResultSet | undefined;
    try {
      const store: relationalStore.RdbStore = await this.ensureStore();
      resultSet = await store.querySql(
        'SELECT id, title, created_at, updated_at, duration_ms, sample_rate_hz, channel_count, bit_depth, ' +
        'sample_count, source_mode, score_id, relative_directory, ' +
        'audio_byte_length, audio_sha256, state FROM archive_index WHERE id = ? LIMIT 1', [id]);
      if (!resultSet.goToNextRow()) {
        return success<ArchiveIndexRecord | undefined>(undefined);
      }
      return success<ArchiveIndexRecord | undefined>(recordFromResultSet(resultSet));
    } catch (err) {
      return failure<ArchiveIndexRecord | undefined>(this.fromException('getById', err, '无法读取存档索引'));
    } finally {
      this.closeResultSet(resultSet);
    }
  }

  async list(query: ArchiveIndexQuery): Promise<OperationResult<ArchiveIndexRecord[]>> {
    let resultSet: relationalStore.ResultSet | undefined;
    try {
      const store: relationalStore.RdbStore = await this.ensureStore();
      const plan = buildArchiveRdbQueryPlan(query);
      resultSet = await store.querySql(plan.sql, plan.args);
      const records: ArchiveIndexRecord[] = [];
      while (resultSet.goToNextRow()) {
        records.push(recordFromResultSet(resultSet));
      }
      return success<ArchiveIndexRecord[]>(records);
    } catch (err) {
      return failure<ArchiveIndexRecord[]>(this.fromException('list', err, '无法检索存档索引'));
    } finally {
      this.closeResultSet(resultSet);
    }
  }

  async updateTitle(id: string, title: string, updatedAtEpochMs: number): Promise<OperationResult<boolean>> {
    if (id.length === 0 || title.trim().length === 0 || !Number.isInteger(updatedAtEpochMs) ||
      updatedAtEpochMs < 0) {
      return failure<boolean>(this.invalidInput('updateTitle', '存档标题或更新时间无效'));
    }
    return this.executeChanged('updateTitle',
      'UPDATE archive_index SET title = ?, updated_at = ? WHERE id = ?', [title.trim(), updatedAtEpochMs, id]);
  }

  async updateState(id: string, state: ArchiveState, updatedAtEpochMs: number): Promise<OperationResult<boolean>> {
    if (id.length === 0 || !Number.isInteger(updatedAtEpochMs) || updatedAtEpochMs < 0) {
      return failure<boolean>(this.invalidInput('updateState', '存档状态更新时间无效'));
    }
    return this.executeChanged('updateState',
      'UPDATE archive_index SET state = ?, updated_at = ? WHERE id = ?', [state, updatedAtEpochMs, id]);
  }

  async deleteById(id: string): Promise<OperationResult<boolean>> {
    if (id.length === 0) {
      return failure<boolean>(this.invalidInput('deleteById', '存档 ID 不能为空'));
    }
    return this.executeChanged('deleteById', 'DELETE FROM archive_index WHERE id = ?', [id]);
  }

  async rebuild(records: ArchiveIndexRecord[]): Promise<OperationResult<void>> {
    let store: relationalStore.RdbStore | undefined;
    let transactionStarted: boolean = false;
    try {
      store = await this.ensureStore();
      store.beginTransaction();
      transactionStarted = true;
      await store.executeSql('DELETE FROM ' + TABLE_NAME);
      for (let index: number = 0; index < records.length; index++) {
        await store.executeSql(UPSERT_SQL, recordArgs(records[index]));
      }
      store.commit();
      transactionStarted = false;
      return success<void>(undefined);
    } catch (err) {
      if (store !== undefined && transactionStarted) {
        try {
          store.rollBack();
        } catch (_rollbackError) {
        }
      }
      return failure<void>(this.fromException('rebuild', err, '无法重建存档索引'));
    }
  }

  async close(): Promise<void> {
    if (this.store === undefined) {
      return;
    }
    const store: relationalStore.RdbStore = this.store;
    this.store = undefined;
    await store.close();
  }

  private async ensureStore(): Promise<relationalStore.RdbStore> {
    if (this.store !== undefined) {
      return this.store;
    }
    const config: relationalStore.StoreConfig = {
      name: DATABASE_NAME,
      securityLevel: relationalStore.SecurityLevel.S1,
      encrypt: false,
      allowRebuild: true
    };
    const store: relationalStore.RdbStore = await relationalStore.getRdbStore(this.context, config);
    await store.executeSql(CREATE_TABLE_SQL);
    const schemaVersion: number = await this.readSchemaVersion(store);
    if (schemaVersion > DATABASE_SCHEMA_VERSION) {
      await store.close();
      throw new Error('Archive index schema is newer than this application');
    }
    if (schemaVersion === 1) {
      let migrationStarted: boolean = false;
      try {
        store.beginTransaction();
        migrationStarted = true;
        await store.executeSql('ALTER TABLE archive_index ADD COLUMN sample_rate_hz INTEGER NOT NULL DEFAULT 0');
        await store.executeSql('ALTER TABLE archive_index ADD COLUMN channel_count INTEGER NOT NULL DEFAULT 0');
        await store.executeSql('ALTER TABLE archive_index ADD COLUMN bit_depth INTEGER NOT NULL DEFAULT 0');
        await store.executeSql('ALTER TABLE archive_index ADD COLUMN sample_count INTEGER NOT NULL DEFAULT 0');
        await store.executeSql('PRAGMA user_version = ' + DATABASE_SCHEMA_VERSION.toString());
        store.commit();
        migrationStarted = false;
      } catch (_migrationError) {
        if (migrationStarted) {
          try {
            store.rollBack();
          } catch (_rollbackError) {
          }
        }
        await store.close();
        throw new Error('Unable to migrate archive index schema');
      }
    }
    await store.executeSql('CREATE INDEX IF NOT EXISTS idx_archive_title ON archive_index(title COLLATE NOCASE)');
    await store.executeSql('CREATE INDEX IF NOT EXISTS idx_archive_created ON archive_index(created_at, id)');
    await store.executeSql('CREATE INDEX IF NOT EXISTS idx_archive_updated ON archive_index(updated_at, id)');
    await store.executeSql('CREATE INDEX IF NOT EXISTS idx_archive_duration ON archive_index(duration_ms, id)');
    await store.executeSql('CREATE INDEX IF NOT EXISTS idx_archive_source_state ON archive_index(source_mode, state)');
    await store.executeSql('CREATE INDEX IF NOT EXISTS idx_archive_score ON archive_index(score_id)');
    if (schemaVersion !== 1) {
      await store.executeSql('PRAGMA user_version = ' + DATABASE_SCHEMA_VERSION.toString());
    }
    this.store = store;
    return store;
  }

  private async readSchemaVersion(store: relationalStore.RdbStore): Promise<number> {
    let resultSet: relationalStore.ResultSet | undefined;
    try {
      resultSet = await store.querySql('PRAGMA user_version');
      if (!resultSet.goToNextRow()) {
        return 0;
      }
      return resultSet.getLong(0);
    } finally {
      this.closeResultSet(resultSet);
    }
  }

  private async executeChanged(operation: string, sql: string,
    args: ValueType[]): Promise<OperationResult<boolean>> {
    let resultSet: relationalStore.ResultSet | undefined;
    try {
      const store: relationalStore.RdbStore = await this.ensureStore();
      await store.executeSql(sql, args);
      resultSet = await store.querySql('SELECT changes() AS changed_count');
      const changed: boolean = resultSet.goToNextRow() &&
        resultSet.getLong(resultSet.getColumnIndex('changed_count')) > 0;
      return success<boolean>(changed);
    } catch (err) {
      return failure<boolean>(this.fromException(operation, err, '无法修改存档索引'));
    } finally {
      this.closeResultSet(resultSet);
    }
  }

  private closeResultSet(resultSet?: relationalStore.ResultSet): void {
    if (resultSet === undefined || resultSet.isClosed) {
      return;
    }
    try {
      resultSet.close();
    } catch (_error) {
    }
  }

  private fromException(operation: string, err: Object, fallback: string): AppError {
    const businessError: BusinessError = err as BusinessError;
    const message: string = businessError.message === undefined || businessError.message.length === 0 ?
      fallback : fallback + '：' + businessError.message;
    return databaseError(operation, message, businessError.code);
  }

  private invalidInput(operation: string, message: string): AppError {
    return {
      code: AppErrorCode.INVALID_INPUT,
      message: message,
      operation: operation,
      recoverable: true
    };
  }
}
