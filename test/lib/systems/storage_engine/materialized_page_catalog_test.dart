// Noetec.
// Copyright (c) 2026 The Noetec Authors.
// See the AUTHORS file for the full list of contributors.
// AGPLv3 License: https://www.gnu.org/licenses/agpl-3.0.html

import 'package:flutter_test/flutter_test.dart';
import 'package:noetec/entity/sync_tx/sync_identities.dart';
import 'package:noetec/systems/storage_engine/materialized_page_catalog.dart';
import 'package:noetec/systems/sync_v3_system/merge_engine.dart';
import 'package:noetec/systems/sync_v3_system/merge_state.dart';

import '../sync_v3_system/sync_v3_harness.dart';

void main() {
  final engine = MergeEngine();
  final catalog = MaterializedPageCatalog();

  ({MergeState state, TxFactory alice, ValueVersionId pageAPlacement, ValueVersionId blockPlacement, ValueVersionId pageBPlacement}) seedTree() {
    final state = MergeState();
    final alice = TxFactory('aaaaaaaa-0000-4000-8000-000000000001', '00000000-1111-4000-8000-000000000001');
    final create = alice.build((c) {
      c.create('page-a', 'page', order: 'a', props: {'title': 'A'});
      c.create('block-1', 'paragraph', parent: 'page-a', order: 'n');
      c.create('page-b', 'page', order: 'z', props: {'title': 'B'});
    });
    expect(engine.apply(state, create).status, ApplyStatus.applied);
    return (
      state: state,
      alice: alice,
      pageAPlacement: ValueVersionId(create.txId, 0),
      blockPlacement: ValueVersionId(create.txId, 1),
      pageBPlacement: ValueVersionId(create.txId, 2),
    );
  }

  test('local cross-page move captures the source page before merge and both pages after merge', () {
    final tree = seedTree();
    final move = tree.alice.build((c) {
      c.placement('block-1', parent: 'page-b', order: 'n', base: [tree.blockPlacement]);
    });
    final sourceBeforeMerge = catalog.preMergeOwningPages(tree.state, move);
    expect(sourceBeforeMerge, {'page-a'});
    expect(engine.apply(tree.state, move).status, ApplyStatus.applied);

    final affected = catalog.affectedPages(tree.state, move, sourceBeforeMerge);
    expect(affected, {'page-a', 'page-b'});
    expect(catalog.removedPages(tree.state, affected), isEmpty);
  });

  test('remote applied round includes superseded placement sources for moves and structural resolutions', () {
    final tree = seedTree();
    final bob = TxFactory('bbbbbbbb-0000-4000-8000-000000000002', '00000000-1111-4000-8000-000000000002');
    final moveToB = tree.alice.build((c) {
      c.placement('block-1', parent: 'page-b', order: 'n', base: [tree.blockPlacement]);
    });
    final moveToA = bob.build((c) {
      c.placement('block-1', parent: 'page-a', order: 'n', base: [tree.blockPlacement]);
    }, alsoParents: [moveToB.txId]);
    expect(engine.apply(tree.state, moveToB).status, ApplyStatus.applied);
    expect(engine.apply(tree.state, moveToA).status, ApplyStatus.applied);

    final resolution = tree.alice.build((c) {
      c.resolveStructure('block-1', parent: 'page-b', order: 'n', base: [ValueVersionId(moveToB.txId, 0), ValueVersionId(moveToA.txId, 0)]);
    }, alsoParents: [moveToA.txId]);
    expect(engine.apply(tree.state, resolution).status, ApplyStatus.applied);
    expect(catalog.affectedPagesForApplied(tree.state, [resolution]), {'page-a', 'page-b'});

    final edit = tree.alice.build((c) {
      c.field('block-1', 'props.note', base: const [], value: 'x');
    });
    expect(engine.apply(tree.state, edit).status, ApplyStatus.applied);
    expect(catalog.affectedPagesForApplied(tree.state, [edit]), {'page-b'});
  });

  test('deleted page roots are separated from live pages and retiredPageIds ignores non-page blocks', () {
    final tree = seedTree();
    final delete = tree.alice.build((c) {
      c.delete('page-a', base: [tree.pageAPlacement]);
      c.delete('block-1', base: [tree.blockPlacement]);
    });
    expect(engine.apply(tree.state, delete).status, ApplyStatus.applied);

    final affected = catalog.affectedPages(tree.state, delete, const {'page-a'});
    final removed = catalog.removedPages(tree.state, affected);
    expect(affected, {'page-a'});
    expect(removed, {'page-a'});
    expect(affected.difference(removed), isEmpty);
    expect(catalog.retiredPageIds(tree.state), {'page-a'});
    expect(catalog.listPages(tree.state).map((page) => page.pageId), ['page-b']);
    expect(catalog.readPage(tree.state, 'page-a'), isNull);
  });

  test('nextRootOrderKey appends after the current last page root', () {
    final tree = seedTree();
    expect(catalog.nextRootOrderKey(tree.state), 'zn');
  });
}
