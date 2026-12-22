const DEFAULT_WAV_STEM: string = '知唱录音';
const MAX_WAV_STEM_LENGTH: number = 80;

function isForbiddenFileNameCode(code: number): boolean {
  return code < 32 || code === 34 || code === 42 || code === 47 || code === 58 || code === 60 ||
    code === 62 || code === 63 || code === 92 || code === 124;
}

function trimUnsafeEdges(value: string): string {
  let start: number = 0;
  let end: number = value.length;
  while (start < end) {
    const first: string = value.charAt(start);
    if (first !== ' ' && first !== '.') {
      break;
    }
    start += 1;
  }
  while (end > start) {
    const last: string = value.charAt(end - 1);
    if (last !== ' ' && last !== '.') {
      break;
    }
    end -= 1;
  }
  return value.substring(start, end);
}

/** Produces a display-title-derived file stem that cannot introduce path segments. */
export function sanitizeWavFileStem(title: string): string {
  let source: string = title.trim();
  if (source.toLowerCase().endsWith('.wav')) {
    source = source.substring(0, source.length - 4);
  }

  let sanitized: string = '';
  let previousWasReplacement: boolean = false;
  for (let index: number = 0; index < source.length; index++) {
    const code: number = source.charCodeAt(index);
    const replace: boolean = isForbiddenFileNameCode(code);
    if (replace) {
      if (!previousWasReplacement) {
        sanitized += '_';
      }
      previousWasReplacement = true;
      continue;
    }
    sanitized += source.charAt(index);
    previousWasReplacement = false;
  }

  sanitized = trimUnsafeEdges(sanitized);
  if (sanitized.length > MAX_WAV_STEM_LENGTH) {
    sanitized = trimUnsafeEdges(sanitized.substring(0, MAX_WAV_STEM_LENGTH));
  }
  return sanitized.length === 0 ? DEFAULT_WAV_STEM : sanitized;
}

/** collisionIndex 0 is the preferred name; later values preserve every existing export. */
export function wavFileNameForCollision(stem: string, collisionIndex: number): string {
  if (!Number.isInteger(collisionIndex) || collisionIndex < 0) {
    return stem + '.wav';
  }
  if (collisionIndex === 0) {
    return stem + '.wav';
  }
  return stem + ' (' + collisionIndex.toString() + ').wav';
}
