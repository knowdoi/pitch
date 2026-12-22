import { fileIo } from '@kit.CoreFileKit';

export function isDirectory(path: string): boolean {
  if (path.length === 0) {
    return false;
  }
  try {
    return fileIo.accessSync(path) && fileIo.statSync(path).isDirectory();
  } catch (_error) {
    return false;
  }
}

/** mkdirSync throws EEXIST on some HarmonyOS devices even with recursion enabled. */
export function ensureDirectory(path: string): void {
  if (isDirectory(path)) {
    return;
  }
  try {
    fileIo.mkdirSync(path, true);
  } catch (error) {
    if (!isDirectory(path)) {
      const reason: Error = error as Error;
      throw new Error('Unable to create directory: ' + reason.message);
    }
  }
  if (!isDirectory(path)) {
    throw new Error('Directory was not created: ' + path);
  }
}
