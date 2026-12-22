// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/page/schema/materialized_page.dart';
import 'package:noetec/entity/sync_tx/transaction.dart';
import 'package:noetec/systems/storage_engine/page_materializer.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';

import '../../../helpers/journal_test_vault.dart';

void main() {
  test('materialized page contains root properties, preorder descendants, absent content, and unknown inline fields', () {
    final tx1 = SyncTransaction(
      streamId: streamA1,
      seq: 1,
      hlcKey: hlc(1700000001010).toKey(),
      parents: const [],
      changes: [
        CreateBlockChange(blockId: 'page-1', type: 'page', parentId: null, orderKey: 'n', props: const {'title': 'Ideas'}),
      ],
    );
    final tx2 = SyncTransaction(
      streamId: streamA1,
      seq: 2,
      hlcKey: hlc(1700000001020).toKey(),
      parents: [tx1.txId],
      changes: [
        CreateBlockChange(
          blockId: 'block-10',
          type: 'paragraph',
          parentId: 'page-1',
          orderKey: 'a',
          content: [
            {'type': 'text', 'text': 'hello', 'custom': 'kept'},
          ],
        ),
        CreateBlockChange(blockId: 'block-20', type: 'paragraph', parentId: 'page-1', orderKey: 'b'),
      ],
    );
    final state = MergeState();
    final engine = MergeEngine();
    expect(engine.apply(state, tx1).status, ApplyStatus.applied);
    expect(engine.apply(state, tx2).status, ApplyStatus.applied);

    final materializer = PageMaterializer();
    expect(materializer.pageRootIds(state), ['page-1']);
    final page = materializer.materializePage(state, 'page-1')!;

    expect(page, isA<MaterializedPage>());
    expect(page.pageId, 'page-1');
    expect(page.rootProps['title'], 'Ideas');
    expect(page.blocks.map((block) => block.id), ['block-10', 'block-20']);
    expect(page.blocks.first.parentId, isNull);
    expect(page.blocks.first.segments!.single.type, 'text');
    expect(page.blocks.first.segments!.single.fields['text'], 'hello');
    expect(page.blocks.first.segments!.single.fields['custom'], 'kept');
    expect(page.blocks.last.segments, isNull);
  });
}
