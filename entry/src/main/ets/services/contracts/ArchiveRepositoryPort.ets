import { ArchiveIndexRecord, ArchiveManifest, ArchiveQuery } from '../../domain/archive/ArchiveModel';
import { OperationResult } from '../../domain/common/OperationResult';
import { SessionId } from '../../domain/audio/AudioFrame';

export interface ArchiveRepositoryPort {
  saveWorkingArchive(manifest: ArchiveManifest): Promise<OperationResult<ArchiveIndexRecord>>;
  getArchive(id: SessionId): Promise<OperationResult<ArchiveManifest>>;
  listArchives(query: ArchiveQuery): Promise<OperationResult<ArchiveIndexRecord[]>>;
  renameArchive(id: SessionId, title: string): Promise<OperationResult<void>>;
  moveToTrash(id: SessionId): Promise<OperationResult<void>>;
  restoreFromTrash(id: SessionId): Promise<OperationResult<void>>;
  exportWavToDownload(id: SessionId): Promise<OperationResult<string>>;
}
