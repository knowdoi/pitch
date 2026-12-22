export interface PracticeScoreNode {
  id: string;
  pitches: number[];
  pai: number;
  isStart: boolean;
  isRest: boolean;
  isKeep: boolean;
}

export interface PracticeScore {
  id: string;
  title: string;
  sourcePosition: number;
  defaultBpm: number;
  paiType: number;
  nodes: PracticeScoreNode[];
}

export interface BuiltInScoreNode {
  notes: string[];
  pai: number;
  isStart: boolean;
  isRest: boolean;
  isKeep: boolean;
}

export interface BuiltInMusicScore {
  speed: number;
  paiType: number;
  songData: BuiltInScoreNode[];
}

export interface BuiltInScoreRecord {
  title: string;
  position: number;
  groupMs: number;
  musicScore: BuiltInMusicScore;
}
