export const PIANO_LOWEST_MIDI: number = 21;
export const PIANO_HIGHEST_MIDI: number = 108;
export const PIANO_KEY_COUNT: number = 88;

const NOTE_NAMES: string[] = [
  'C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'
];

export interface PianoKey {
  index: number;
  midi: number;
  noteName: string;
  resourcePath: string;
  black: boolean;
}

export function isPianoMidi(midi: number): boolean {
  return Number.isInteger(midi) && midi >= PIANO_LOWEST_MIDI && midi <= PIANO_HIGHEST_MIDI;
}

export function midiToPianoIndex(midi: number): number | undefined {
  return isPianoMidi(midi) ? midi - PIANO_LOWEST_MIDI + 1 : undefined;
}

export function pianoIndexToMidi(index: number): number | undefined {
  if (!Number.isInteger(index) || index < 1 || index > PIANO_KEY_COUNT) {
    return undefined;
  }
  return PIANO_LOWEST_MIDI + index - 1;
}

export function midiToScientificNoteName(midi: number): string | undefined {
  if (!Number.isInteger(midi) || midi < 0 || midi > 127) {
    return undefined;
  }
  const noteIndex: number = midi % 12;
  const octave: number = Math.floor(midi / 12) - 1;
  return NOTE_NAMES[noteIndex] + octave.toString();
}

export function pianoResourcePathForMidi(midi: number): string | undefined {
  const index: number | undefined = midiToPianoIndex(midi);
  if (index === undefined) {
    return undefined;
  }
  const fileNumber: string = index < 10 ? '0' + index.toString() : index.toString();
  return 'piano/p' + fileNumber + '.ogg';
}

export function resolveTransposedPianoMidi(midi: number, transposeSemitones: number): number | undefined {
  if (!isPianoMidi(midi) || !Number.isInteger(transposeSemitones)) {
    return undefined;
  }
  const soundingMidi: number = midi + transposeSemitones;
  return isPianoMidi(soundingMidi) ? soundingMidi : undefined;
}

export function createPianoKey(midi: number): PianoKey | undefined {
  const index: number | undefined = midiToPianoIndex(midi);
  const noteName: string | undefined = midiToScientificNoteName(midi);
  const resourcePath: string | undefined = pianoResourcePathForMidi(midi);
  if (index === undefined || noteName === undefined || resourcePath === undefined) {
    return undefined;
  }
  const pitchClass: number = midi % 12;
  return {
    index: index,
    midi: midi,
    noteName: noteName,
    resourcePath: resourcePath,
    black: pitchClass === 1 || pitchClass === 3 || pitchClass === 6 ||
      pitchClass === 8 || pitchClass === 10
  };
}

export function buildPianoKeys(): PianoKey[] {
  const keys: PianoKey[] = [];
  for (let midi: number = PIANO_LOWEST_MIDI; midi <= PIANO_HIGHEST_MIDI; midi++) {
    const key: PianoKey | undefined = createPianoKey(midi);
    if (key !== undefined) {
      keys.push(key);
    }
  }
  return keys;
}
