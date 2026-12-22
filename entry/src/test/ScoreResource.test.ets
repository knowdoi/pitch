import { describe, expect, it } from '@ohos/hypium';
import { parseBuiltInScoreResource } from '../main/ets/services/score/BuiltInScoreResourceLoader';

interface FixtureNode {
  notes: string[];
  pai: number;
  isStart: boolean;
  isRest: boolean;
  isKeep: boolean;
}

interface FixtureSong {
  title: string;
  position: number;
  groupMs: number;
  musicScore: FixtureMusicScore;
}

interface FixtureMusicScore {
  speed: number;
  paiType: number;
  songData: FixtureNode[];
}

interface FixtureCatalog {
  keys: string[];
  songs: FixtureSong[];
}

function fixtureCatalog(): FixtureCatalog {
  const keys: string[] = [];
  const pitchNames: string[] = ['C', '#C', 'D', '#D', 'E', 'F', '#F', 'G', '#G', 'A', '#A', 'B'];
  for (let noteIndex: number = 0; noteIndex < 88; noteIndex++) {
    const midi: number = 21 + noteIndex;
    const octave: number = Math.floor(midi / 12) - 1;
    const pitchClass: number = midi % 12;
    keys.push(pitchNames[pitchClass] + octave.toString());
  }
  const songs: FixtureSong[] = [];
  for (let position: number = 1; position <= 34; position++) {
    const node: FixtureNode = { notes: ['A0'], pai: 0.25, isStart: false, isRest: false, isKeep: false };
    const musicScore: FixtureMusicScore = { speed: 120, paiType: 0.25, songData: [node] };
    songs.push({
      title: 'fixture-' + position.toString(),
      position: position,
      groupMs: 500,
      musicScore: musicScore
    });
  }
  return { keys: keys, songs: songs };
}

function serializeFixture(catalog: FixtureCatalog): string {
  return JSON.stringify(catalog);
}

export default function scoreResourceTest() {
  describe('BuiltInScoreResourceLoader', () => {
    it('parses all 34 ordered score identities and preserves built-in positions', 0, () => {
      const result = parseBuiltInScoreResource(serializeFixture(fixtureCatalog()));
      expect(result.ok).assertTrue();
      if (result.value === undefined) {
        return;
      }
      expect(result.value.length).assertEqual(34);
      expect(result.value[0].id).assertEqual('builtin-1');
      expect(result.value[18].id).assertEqual('builtin-19');
      expect(result.value[33].sourcePosition).assertEqual(34);
    });

    it('rejects malformed JSON, incomplete catalogues, and invalid timings', 0, () => {
      expect(parseBuiltInScoreResource('{').ok).assertFalse();
      const catalog: FixtureCatalog = fixtureCatalog();
      catalog.songs.pop();
      expect(parseBuiltInScoreResource(serializeFixture(catalog)).ok).assertFalse();
      const mismatch: FixtureCatalog = fixtureCatalog();
      mismatch.songs[0].groupMs = 501;
      expect(parseBuiltInScoreResource(serializeFixture(mismatch)).ok).assertFalse();
    });

    it('rejects reordered identities and notes outside A0-C8', 0, () => {
      const reordered: FixtureCatalog = fixtureCatalog();
      reordered.songs[0].position = 2;
      expect(parseBuiltInScoreResource(serializeFixture(reordered)).ok).assertFalse();
      const outOfRange: FixtureCatalog = fixtureCatalog();
      outOfRange.songs[0].musicScore.songData[0].notes[0] = 'D8';
      expect(parseBuiltInScoreResource(serializeFixture(outOfRange)).ok).assertFalse();
    });
  });
}
