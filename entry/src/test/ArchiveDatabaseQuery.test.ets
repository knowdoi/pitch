import { describe, expect, it } from '@ohos/hypium';
import { ArchiveSortField, ArchiveSourceMode, ArchiveState } from '../main/ets/domain/archive/ArchiveModel';
import { ArchiveIndexQuery, buildArchiveRdbQueryPlan } from '../main/ets/services/database/ArchiveRdbQueryPlan';

export default function archiveDatabaseQueryTest() {
  describe('ArchiveRdbQueryPlan', () => {
    it('parameterizes filters and escapes LIKE wildcard characters', 0, () => {
      const query: ArchiveIndexQuery = {
        text: '  50%_voice  ',
        sourceMode: ArchiveSourceMode.FREE_RECORDING,
        scoreId: 'score-1',
        state: ArchiveState.READY,
        sortBy: ArchiveSortField.TITLE,
        descending: false,
        limit: 50,
        offset: 10
      };
      const plan = buildArchiveRdbQueryPlan(query);
      expect(plan.sql.includes('title LIKE ?')).assertTrue();
      expect(plan.sql.includes('source_mode = ?')).assertTrue();
      expect(plan.sql.includes('state = ?')).assertTrue();
      expect(plan.sql.includes('ORDER BY title COLLATE NOCASE ASC, id ASC')).assertTrue();
      expect(plan.args[0]).assertEqual('%50\\%\\_voice%');
      expect(plan.args[plan.args.length - 2]).assertEqual(50);
      expect(plan.args[plan.args.length - 1]).assertEqual(10);
    });

    it('normalizes unsafe pagination and uses stable descending ID tie-breaks', 0, () => {
      const query: ArchiveIndexQuery = {
        sortBy: ArchiveSortField.UPDATED_AT,
        descending: true,
        limit: 10000,
        offset: -5
      };
      const plan = buildArchiveRdbQueryPlan(query);
      expect(plan.sql.includes('ORDER BY updated_at DESC, id DESC')).assertTrue();
      expect(plan.args[plan.args.length - 2]).assertEqual(500);
      expect(plan.args[plan.args.length - 1]).assertEqual(0);
    });
  });
}
