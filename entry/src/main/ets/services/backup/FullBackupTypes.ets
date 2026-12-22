export interface FullBackupProgressListener {
  onProgress(message: string): void;
}

export interface FullBackupExportReceipt {
  fileName: string;
  archiveCount: number;
  scoreCount: number;
  payloadByteLength: number;
  zipByteLength: number;
}

export interface FullBackupImportReceipt {
  archiveCount: number;
  scoreCount: number;
  settingsRestored: boolean;
}
