const NOTE_NAMES: string[] = ['C', 'C♯', 'D', 'D♯', 'E', 'F', 'F♯', 'G', 'G♯', 'A', 'A♯', 'B'];

export function frequencyToScientificNoteName(frequencyHz: number): string {
  if (!Number.isFinite(frequencyHz) || frequencyHz <= 0) {
    return '--';
  }
  const midi: number = Math.round(69 + 12 * Math.log2(frequencyHz / 440));
  if (midi < 21 || midi > 108) {
    return '--';
  }
  const noteIndex: number = midi % 12;
  const octave: number = Math.floor(midi / 12) - 1;
  return NOTE_NAMES[noteIndex] + octave.toString();
}
