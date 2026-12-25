import { ArchiveIndexRecord } from '../../domain/archive/ArchiveModel';
import { FinalizedRecordingSidecars } from './RecordingSidecarWriter';
import { FinalizedWorkingWav } from './WorkingWavWriter';

export interface FinalizedCaptureSession {
  wav: FinalizedWorkingWav;
  sidecars: FinalizedRecordingSidecars;
  pitchComplete: boolean;
}

/** A stopped capture has session-specific files until the archive commit succeeds. */
export class WorkingRecording {
  readonly id: string;
  readonly title: string;
  readonly sampleCount: number;
  readonly sampleRateHz: number;
  readonly durationMs: number;
  readonly capture: FinalizedCaptureSession;

  constructor(capture: FinalizedCaptureSession, title: string) {
    this.id = 'working:' + capture.wav.sessionId;
    this.title = title;
    this.sampleCount = capture.wav.sampleCount;
    this.sampleRateHz = capture.wav.sampleRateHz;
    this.durationMs = capture.wav.durationMs;
    this.capture = capture;
  }
}

export type RecordingSource = ArchiveIndexRecord | WorkingRecording;

export interface RecordingFiles {
  audio: string;
  waveform: string;
  pitch: string;
}

export function recordingFiles(filesDirectory: string, source: RecordingSource): RecordingFiles {
  if (source instanceof WorkingRecording) {
    return {
      audio: source.capture.wav.filePath,
      waveform: source.capture.sidecars.waveformFilePath,
      pitch: source.capture.sidecars.pitchFilePath
    };
  }
  const directory: string = filesDirectory + '/' + source.relativeDirectory;
  return {
    audio: directory + '/audio.wav',
    waveform: directory + '/waveform.bin',
    pitch: directory + '/pitch.jsonl'
  };
}
