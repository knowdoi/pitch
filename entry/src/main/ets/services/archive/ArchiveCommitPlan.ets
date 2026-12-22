export enum ArchiveCommitStage {
  TEMP_DIRECTORY_CREATED = 'TEMP_DIRECTORY_CREATED',
  CONTENT_WRITTEN = 'CONTENT_WRITTEN',
  CONTENT_VALIDATED = 'CONTENT_VALIDATED',
  FILE_DIRECTORY_COMMITTED = 'FILE_DIRECTORY_COMMITTED',
  INDEX_COMMITTED = 'INDEX_COMMITTED'
}

export enum ArchiveRecoveryAction {
  KEEP_WORKING_FILES = 'KEEP_WORKING_FILES',
  DISCARD_UNCOMMITTED_TEMP = 'DISCARD_UNCOMMITTED_TEMP',
  VALIDATE_COMMITTED_MANIFEST = 'VALIDATE_COMMITTED_MANIFEST',
  REBUILD_INDEX_FROM_MANIFEST = 'REBUILD_INDEX_FROM_MANIFEST',
  RETAIN_FILES_FOR_MANUAL_REVIEW = 'RETAIN_FILES_FOR_MANUAL_REVIEW'
}

/** Pure transaction intent. File and relationalStore effects belong to platform adapters. */
export interface ArchiveCommitPlan {
  stage: ArchiveCommitStage;
  fileCommitMustPrecedeIndexCommit: boolean;
  retainWorkingSource: boolean;
}

export function createArchiveCommitPlan(): ArchiveCommitPlan {
  const plan: ArchiveCommitPlan = {
    stage: ArchiveCommitStage.TEMP_DIRECTORY_CREATED,
    fileCommitMustPrecedeIndexCommit: true,
    retainWorkingSource: true
  };
  return plan;
}

export function recoveryActionForArchiveStage(stage: ArchiveCommitStage,
  manifestIsValid: boolean): ArchiveRecoveryAction {
  if (stage === ArchiveCommitStage.TEMP_DIRECTORY_CREATED || stage === ArchiveCommitStage.CONTENT_WRITTEN) {
    return ArchiveRecoveryAction.DISCARD_UNCOMMITTED_TEMP;
  }
  if (!manifestIsValid) {
    return ArchiveRecoveryAction.RETAIN_FILES_FOR_MANUAL_REVIEW;
  }
  if (stage === ArchiveCommitStage.CONTENT_VALIDATED) {
    return ArchiveRecoveryAction.VALIDATE_COMMITTED_MANIFEST;
  }
  if (stage === ArchiveCommitStage.FILE_DIRECTORY_COMMITTED) {
    return ArchiveRecoveryAction.REBUILD_INDEX_FROM_MANIFEST;
  }
  return ArchiveRecoveryAction.KEEP_WORKING_FILES;
}
