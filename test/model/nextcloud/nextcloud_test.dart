import 'package:aves/model/nextcloud/nextcloud_sync.dart';
import 'package:aves/model/nextcloud/tag_merge.dart';
import 'package:test/test.dart';

void main() {
  group('mergeTags', () {
    test('imports cloud tags on first sync', () {
      final r = mergeTags(local: {}, cloud: {'cat', 'sky'}, base: {});
      expect(r.merged, {'cat', 'sky'});
      expect(r.toAdd, isEmpty);
      expect(r.toRemove, isEmpty);
    });

    test('pushes local additions and removals', () {
      final r = mergeTags(local: {'cat', 'dog'}, cloud: {'cat', 'sky'}, base: {'cat', 'sky'});
      expect(r.toAdd, {'dog'});
      expect(r.toRemove, {'sky'});
      expect(r.merged, {'cat', 'dog'});
    });

    test('cloud wins when both sides changed the same tag', () {
      // removed locally, but cloud re-added/kept changes since base: cloud change (added) wins
      final added = mergeTags(local: {}, cloud: {'cat'}, base: {});
      expect(added.merged, {'cat'});
      // added locally, removed in cloud: cloud change wins, local tag dropped
      final removed = mergeTags(local: {'cat'}, cloud: {}, base: {'cat'});
      expect(removed.merged, isEmpty);
      expect(removed.toAdd, isEmpty);
      // a cloud addition and a local removal of different tags are both applied
      final mixed = mergeTags(local: {'a'}, cloud: {'a', 'b', 'c'}, base: {'a', 'c'});
      expect(mixed.merged, {'a', 'b'});
      expect(mixed.toRemove, {'c'});
      // removed locally while the cloud kept it unchanged: removal is pushed
      // removed in cloud and re-added locally since: cloud wins
      final reAdded = mergeTags(local: {'cat'}, cloud: {}, base: {'cat'});
      expect(reAdded.merged, isEmpty);
    });

    test('does not push non-assignable tags', () {
      final r = mergeTags(local: {'auto'}, cloud: {}, base: {}, canPush: (t) => t != 'auto');
      expect(r.toAdd, isEmpty);
      expect(r.merged, isEmpty);
    });
  });

  group('NextcloudMatcher', () {
    int? mtime((String, int?) v) => v.$2;
    String parent((String, int?) v) => v.$1;

    test('unique candidate', () {
      expect(NextcloudMatcher.pickUnique([('Camera', 1)], parentName: 'x', modifiedMillis: null, parentOf: parent, modifiedOf: mtime), ('Camera', 1));
    });

    test('disambiguates by parent folder then by date', () {
      final candidates = [('Camera', 1000), ('Screenshots', 1000), ('Camera', 9000)];
      expect(NextcloudMatcher.pickUnique(candidates, parentName: 'Screenshots', modifiedMillis: 1000, parentOf: parent, modifiedOf: mtime), ('Screenshots', 1000));
      expect(NextcloudMatcher.pickUnique(candidates, parentName: 'Camera', modifiedMillis: 5000, parentOf: parent, modifiedOf: mtime), isNull);
      expect(NextcloudMatcher.pickUnique(candidates, parentName: 'Camera', modifiedMillis: 9001, parentOf: parent, modifiedOf: mtime), ('Camera', 9000));
    });
  });
}
