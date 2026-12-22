import { BusinessError } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import { Environment, fileIo, fileUri, picker } from '@kit.CoreFileKit';
import { AppError, AppErrorCode, failure, OperationResult, success } from '../../domain/common/OperationResult';
import { PCM16_WAV_HEADER_SIZE, readPcm16WavInfo } from '../../domain/archive/Pcm16Wav';
import { sanitizeWavFileStem, wavFileNameForCollision } from './WavExportNaming';

const COPY_BUFFER_BYTES: number = 256 * 1024;
const MAX_COLLISION_ATTEMPTS: number = 10000;

export interface WavExportRequest {
  sourcePath: string;
  title: string;
}

export interface WavExportReceipt {
  sourcePath: string;
  exportedPath: string;
  fileName: string;
  byteLength: number;
}

class ExportOperationError extends Error {
  code: number;

  constructor(code: number, message: string) {
    super(message);
    this.code = code;
  }
}

/** Copies a validated PCM16 WAV into the system Download directory without altering the application copy. */
export class WavDownloadExporter {
  private readonly context: common.UIAbilityContext;
  private exporting: boolean = false;

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  async exportWav(request: WavExportRequest): Promise<OperationResult<WavExportReceipt>> {
    if (request.sourcePath.trim().length === 0) {
      return failure<WavExportReceipt>(this.error(AppErrorCode.INVALID_INPUT, 'exportWav',
        '录音源文件路径为空'));
    }
    if (this.exporting) {
      return failure<WavExportReceipt>(this.error(AppErrorCode.DEVICE_BUSY, 'exportWav',
        '已有 WAV 正在导出，请稍候'));
    }

    this.exporting = true;
    let sourceFile: fileIo.File | undefined;
    let destinationFile: fileIo.File | undefined;
    let temporaryPath: string = '';
    let committed: boolean = false;
    try {
      const sourceStat = fileIo.statSync(request.sourcePath);
      if (!sourceStat.isFile() || sourceStat.size < PCM16_WAV_HEADER_SIZE) {
        return failure<WavExportReceipt>(this.error(AppErrorCode.FILE_CORRUPT, 'exportWav',
          '录音 WAV 文件不完整'));
      }

      sourceFile = await fileIo.open(request.sourcePath, fileIo.OpenMode.READ_ONLY);
      const headerBuffer: ArrayBuffer = new ArrayBuffer(PCM16_WAV_HEADER_SIZE);
      const headerLength: number = await fileIo.read(sourceFile.fd, headerBuffer,
        { length: PCM16_WAV_HEADER_SIZE });
      if (headerLength !== PCM16_WAV_HEADER_SIZE ||
        readPcm16WavInfo(new Uint8Array(headerBuffer), sourceStat.size) === undefined) {
        return failure<WavExportReceipt>(this.error(AppErrorCode.FILE_CORRUPT, 'exportWav',
          '录音 WAV 文件头或长度校验失败'));
      }
      fileIo.lseek(sourceFile.fd, 0, fileIo.WhenceType.SEEK_SET);

      const downloadDirectory: string = await this.resolveDownloadDirectory();
      const stem: string = sanitizeWavFileStem(request.title);
      temporaryPath = this.availableTemporaryPath(downloadDirectory, stem);
      destinationFile = await fileIo.open(temporaryPath,
        fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);

      const copiedBytes: number = await this.copyAll(sourceFile.fd, destinationFile.fd);
      if (copiedBytes !== sourceStat.size) {
        return failure<WavExportReceipt>(this.error(AppErrorCode.FILE_IO, 'exportWav',
          '导出副本的文件长度与原文件不一致'));
      }
      await fileIo.fsync(destinationFile.fd);

      await this.closeQuietly(destinationFile);
      destinationFile = undefined;
      await this.closeQuietly(sourceFile);
      sourceFile = undefined;

      const temporaryStat = fileIo.statSync(temporaryPath);
      if (!temporaryStat.isFile() || temporaryStat.size !== sourceStat.size) {
        return failure<WavExportReceipt>(this.error(AppErrorCode.FILE_IO, 'exportWav',
          '导出副本落盘校验失败'));
      }

      const exportedPath: string = await this.commitWithCollisionName(downloadDirectory, stem, temporaryPath);
      committed = true;
      const receipt: WavExportReceipt = {
        sourcePath: request.sourcePath,
        exportedPath: exportedPath,
        fileName: this.fileNameFromPath(exportedPath),
        byteLength: sourceStat.size
      };
      return success<WavExportReceipt>(receipt);
    } catch (err) {
      return failure<WavExportReceipt>(this.fromException('exportWav', err));
    } finally {
      await this.closeQuietly(destinationFile);
      await this.closeQuietly(sourceFile);
      if (!committed && temporaryPath.length > 0) {
        await this.removeTemporaryQuietly(temporaryPath);
      }
      this.exporting = false;
    }
  }

  private async copyAll(sourceFd: number, destinationFd: number): Promise<number> {
    const buffer: ArrayBuffer = new ArrayBuffer(COPY_BUFFER_BYTES);
    let copiedBytes: number = 0;
    while (true) {
      const readLength: number = await fileIo.read(sourceFd, buffer, { length: COPY_BUFFER_BYTES });
      if (readLength === 0) {
        return copiedBytes;
      }
      if (readLength < 0 || readLength > COPY_BUFFER_BYTES) {
        throw new Error('Invalid file read length');
      }

      let writtenForChunk: number = 0;
      while (writtenForChunk < readLength) {
        const remaining: ArrayBuffer = writtenForChunk === 0 && readLength === buffer.byteLength ?
          buffer : buffer.slice(writtenForChunk, readLength);
        const written: number = await fileIo.write(destinationFd, remaining, { length: remaining.byteLength });
        if (written <= 0 || written > remaining.byteLength) {
          throw new Error('Invalid file write length');
        }
        writtenForChunk += written;
      }
      copiedBytes += readLength;
    }
  }

  private availableTemporaryPath(directory: string, stem: string): string {
    const timestamp: string = Date.now().toString();
    for (let attempt: number = 0; attempt < MAX_COLLISION_ATTEMPTS; attempt++) {
      const name: string = '.' + stem + '.export-' + timestamp + '-' + attempt.toString() + '.part';
      const candidate: string = this.joinPath(directory, name);
      if (!fileIo.accessSync(candidate)) {
        return candidate;
      }
    }
    throw new Error('Unable to allocate export temporary file');
  }

  private async resolveDownloadDirectory(): Promise<string> {
    try {
      const options = new picker.DocumentSaveOptions();
      options.pickerMode = picker.DocumentPickerMode.DOWNLOAD;
      const directoryUris: string[] = await new picker.DocumentViewPicker(this.context).save(options);
      if (directoryUris.length === 0 || directoryUris[0].length === 0) {
        throw new Error('Download directory URI was not returned');
      }
      return new fileUri.FileUri(directoryUris[0]).path;
    } catch (err) {
      const businessError: BusinessError = err as BusinessError;
      if (businessError.code !== 801) {
        throw new ExportOperationError(businessError.code, businessError.message);
      }
      return Environment.getUserDownloadDir();
    }
  }

  private async commitWithCollisionName(directory: string, stem: string, temporaryPath: string): Promise<string> {
    for (let collisionIndex: number = 0; collisionIndex < MAX_COLLISION_ATTEMPTS; collisionIndex++) {
      const fileName: string = wavFileNameForCollision(stem, collisionIndex);
      const candidate: string = this.joinPath(directory, fileName);
      if (fileIo.accessSync(candidate)) {
        continue;
      }
      try {
        await fileIo.rename(temporaryPath, candidate);
        return candidate;
      } catch (err) {
        const businessError: BusinessError = err as BusinessError;
        if (businessError.code === 13900015) {
          continue;
        }
        throw new ExportOperationError(businessError.code, businessError.message);
      }
    }
    throw new Error('Unable to allocate export file name');
  }

  private joinPath(directory: string, fileName: string): string {
    return directory.endsWith('/') ? directory + fileName : directory + '/' + fileName;
  }

  private fileNameFromPath(path: string): string {
    const separator: number = path.lastIndexOf('/');
    return separator < 0 ? path : path.substring(separator + 1);
  }

  private async closeQuietly(file?: fileIo.File): Promise<void> {
    if (file === undefined) {
      return;
    }
    try {
      await fileIo.close(file);
    } catch (_error) {
    }
  }

  private async removeTemporaryQuietly(path: string): Promise<void> {
    try {
      if (fileIo.accessSync(path)) {
        await fileIo.unlink(path);
      }
    } catch (_error) {
    }
  }

  private fromException(operation: string, err: Object): AppError {
    const businessError: BusinessError = err as BusinessError;
    if (businessError.code === 13900002) {
      return this.error(AppErrorCode.FILE_CORRUPT, operation,
        '录音源文件不存在或已被移动', businessError.code);
    }
    if (businessError.code === 201 || businessError.code === 13900012) {
      return this.error(AppErrorCode.PERMISSION_DENIED, operation,
        '无法写入系统 Download 目录', businessError.code);
    }
    if (businessError.code === 13900024 || businessError.code === 13900025 ||
      businessError.code === 13900041) {
      return this.error(AppErrorCode.STORAGE_FULL, operation,
        '存储空间不足，无法导出 WAV', businessError.code);
    }
    const detail: string = businessError.message === undefined || businessError.message.length === 0 ?
      '' : '：' + businessError.message;
    return this.error(AppErrorCode.FILE_IO, operation, '导出 WAV 到 Download 失败' + detail,
      businessError.code);
  }

  private error(code: AppErrorCode, operation: string, message: string, causeCode?: number): AppError {
    const error: AppError = {
      code: code,
      operation: operation,
      message: message,
      recoverable: true
    };
    if (causeCode !== undefined) {
      error.causeCode = causeCode;
    }
    return error;
  }
}
