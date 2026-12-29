import 'package:aves/model/entry/entry.dart';
import 'package:aves/model/nextcloud/nextcloud_config.dart';
import 'package:aves/model/nextcloud/nextcloud_tag_store.dart';
import 'package:aves/model/nextcloud/tag_merge.dart';
import 'package:aves/model/source/collection_source.dart';
import 'package:aves/services/common/services.dart';
import 'package:aves/services/nextcloud/nextcloud_client.dart';
import 'package:collection/collection.dart';

class NextcloudSyncReport {
  int linked = 0;
  int updatedEntries = 0;
  int tagsPushed = 0;
  int unmatched = 0;
  final List<String> errors = [];

  @override
  String toString() {
    final parts = [
      '$updatedEntries photo(s) updated from Nextcloud',
      '$tagsPushed tag change(s) sent to Nextcloud',
      if (unmatched > 0) '$unmatched edited photo(s) not found on Nextcloud',
      if (errors.isNotEmpty) '${errors.length} error(s): ${errors.first}',
    ];
    return parts.join('\n');
  }
}

// minimal description of a local file, used to find the matching Nextcloud file
class LocalFileInfo {
  final String name;
  final String parentName;
  final int? size;
  final int? modifiedMillis;

  const new({
    required this.name,
    required this.parentName,
    required this.size,
    required this.modifiedMillis,
  });
}

class NextcloudMatcher {
  static const _mtimeToleranceMillis = 2000;

  static String key(String name, int? size) => '$name|$size';

  // Among candidates already sharing the same file name and size, find a unique best match,
  // first by parent folder name, then by modification date.
  // The Nextcloud app uploads files by name (optionally within year/month subfolders),
  // preserving the modification date.
  static T? pickUnique<T>(
    List<T> candidates, {
    required String parentName,
    required int? modifiedMillis,
    required String Function(T) parentOf,
    required int? Function(T) modifiedOf,
  }) {
    if (candidates.isEmpty) return null;
    if (candidates.length == 1) return candidates.first;

    var remaining = candidates.where((c) => parentOf(c) == parentName).toList();
    if (remaining.length == 1) return remaining.first;
    if (remaining.isEmpty) remaining = candidates;

    if (modifiedMillis != null) {
      remaining = remaining.where((c) {
        final m = modifiedOf(c);
        return m != null && (m - modifiedMillis).abs() <= _mtimeToleranceMillis;
      }).toList();
      if (remaining.length == 1) return remaining.first;
    }
    return null;
  }
}

class NextcloudSync {
  static const _tagRequestParallelism = 6;

  // tags derived from Recognize face clusters, which are read-only
  static const personTagPrefix = 'person:';

  static bool _running = false;

  static bool get isRunning => _running;

  static LocalFileInfo? _infoOf(AvesEntry entry) {
    final path = entry.path;
    if (path == null) return null;
    return LocalFileInfo(
      name: pContext.basename(path),
      parentName: pContext.basename(pContext.dirname(path)),
      size: entry.sizeBytes,
      modifiedMillis: entry.dateModifiedMillis,
    );
  }

  static Future<NextcloudSyncReport> run(CollectionSource source, {void Function(String message)? onProgress}) async {
    final credentials = nextcloudConfig.credentials;
    if (credentials == null) throw const NextcloudException('Not connected to Nextcloud');
    if (_running) throw const NextcloudException('A sync is already running');
    _running = true;

    final client = NextcloudClient(credentials);
    final report = NextcloudSyncReport();
    try {
      final root = nextcloudConfig.remoteRoot;
      final includeHidden = nextcloudConfig.includeHiddenTags;

      // cloud state

      onProgress?.call('Reading tags');
      final allTags = await client.listTags();
      final tagByName = <String, NextcloudTag>{};
      for (final tag in allTags) {
        tagByName.putIfAbsent(tag.name, () => tag);
      }
      final importedTags = allTags.where((t) => includeHidden || t.userVisible).toList();

      final cloudTagsByFile = <int, Set<String>>{};
      final remoteById = <int, NextcloudRemoteFile>{};
      var tagsDone = 0;
      for (final chunk in importedTags.slices(_tagRequestParallelism)) {
        onProgress?.call('Reading tagged files ($tagsDone/${importedTags.length})');
        final results = await Future.wait(chunk.map((tag) async => MapEntry(tag, await client.filesWithTag(tag.id, root: root))));
        for (final result in results) {
          for (final file in result.value) {
            cloudTagsByFile.putIfAbsent(file.fileId, () => {}).add(result.key.name);
            remoteById[file.fileId] = file;
          }
        }
        tagsDone += chunk.length;
      }

      // people (face clusters)

      if (nextcloudConfig.includePeople) {
        try {
          onProgress?.call('Reading people');
          final people = await client.listPeople();
          final shown = people.where((p) => p.name != null || nextcloudConfig.includeUnnamedPeople).toList();
          var peopleDone = 0;
          for (final chunk in shown.slices(_tagRequestParallelism)) {
            onProgress?.call('Reading people ($peopleDone/${shown.length})');
            final results = await Future.wait(chunk.map((person) async => MapEntry(person, await client.filesOfPerson(person, root: root))));
            for (final result in results) {
              final person = result.key;
              final label = '$personTagPrefix${person.name ?? '#${person.clusterId}'}';
              for (final file in result.value) {
                cloudTagsByFile.putIfAbsent(file.fileId, () => {}).add(label);
                remoteById.putIfAbsent(file.fileId, () => file);
              }
            }
            peopleDone += chunk.length;
          }
        } on NextcloudException catch (e) {
          if (e.statusCode == 401) rethrow;
          // people are optional, tags can still be synced
          report.errors.add('People: ${e.message}');
        }
      }

      // local state

      final entries = source.allEntries.where((e) => !e.trashed && e.path != null).toList();
      final entryById = {for (final e in entries) e.id: e};
      final localInfo = {for (final e in entries) e.id: _infoOf(e)!};
      final entriesByKey = <String, List<AvesEntry>>{};
      for (final e in entries) {
        final info = localInfo[e.id]!;
        entriesByKey.putIfAbsent(NextcloudMatcher.key(info.name, info.size), () => []).add(e);
      }

      final rows = <int, NextcloudTagRow>{for (final r in nextcloudTagStore.rows.where((r) => entryById.containsKey(r.entryId))) r.entryId: r};
      final changedRows = <int, NextcloudTagRow>{};
      void put(NextcloudTagRow row) {
        rows[row.entryId] = row;
        changedRows[row.entryId] = row;
      }

      // link edited entries that are not matched with a remote file yet

      final unlinked = rows.values.where((r) => r.fileId == null).toList();
      if (unlinked.isNotEmpty) {
        onProgress?.call('Looking for photos on Nextcloud');
        final remoteFiles = await client.crawl(root);
        final remoteByKey = <String, List<NextcloudRemoteFile>>{};
        for (final f in remoteFiles) {
          remoteByKey.putIfAbsent(NextcloudMatcher.key(f.name, f.size), () => []).add(f);
        }
        final usedFileIds = rows.values.map((r) => r.fileId).nonNulls.toSet();
        for (final row in unlinked) {
          final info = localInfo[row.entryId]!;
          final candidates = (remoteByKey[NextcloudMatcher.key(info.name, info.size)] ?? []).where((f) => !usedFileIds.contains(f.fileId)).toList();
          final match = NextcloudMatcher.pickUnique(
            candidates,
            parentName: info.parentName,
            modifiedMillis: info.modifiedMillis,
            parentOf: (f) => f.parentName,
            modifiedOf: (f) => f.modifiedMillis,
          );
          if (match != null) {
            usedFileIds.add(match.fileId);
            put(row.copyWith(fileId: match.fileId));
            report.linked++;
          } else {
            report.unmatched++;
          }
        }
      }

      // link entries matching remote files that have tags

      onProgress?.call('Matching photos');
      final linkedFileIds = rows.values.map((r) => r.fileId).nonNulls.toSet();
      for (final remote in remoteById.values) {
        if (linkedFileIds.contains(remote.fileId)) continue;
        final candidates = (entriesByKey[NextcloudMatcher.key(remote.name, remote.size)] ?? []).where((e) => rows[e.id]?.fileId == null && !changedRows.containsKey(e.id)).toList();
        final match = NextcloudMatcher.pickUnique(
          candidates,
          parentName: remote.parentName,
          modifiedMillis: remote.modifiedMillis,
          parentOf: (e) => localInfo[e.id]!.parentName,
          modifiedOf: (e) => localInfo[e.id]!.modifiedMillis,
        );
        if (match != null) {
          linkedFileIds.add(remote.fileId);
          final existing = rows[match.id];
          put(
            (existing ?? NextcloudTagRow(entryId: match.id, fileId: null, tags: match.xmpTags, base: const {})).copyWith(fileId: remote.fileId),
          );
          report.linked++;
        }
      }

      // merge and push

      Future<int?> ensureTagId(String name) async {
        final known = tagByName[name];
        if (known != null) return known.id;
        var id = await client.createTag(name);
        if (id == null) {
          // created concurrently, or hidden from our previous listing
          final refreshed = (await client.listTags()).firstWhereOrNull((t) => t.name == name);
          id = refreshed?.id;
          if (refreshed != null) tagByName[name] = refreshed;
        } else {
          tagByName[name] = NextcloudTag(id: id, name: name, userVisible: true, userAssignable: true);
        }
        return id;
      }

      final syncable = rows.values.where((r) => r.fileId != null).toList();
      var done = 0;
      for (final row in syncable) {
        onProgress?.call('Syncing tags (${done++}/${syncable.length})');
        final fileId = row.fileId!;
        final cloud = cloudTagsByFile[fileId] ?? <String>{};
        final merge = mergeTags(
          local: row.tags,
          cloud: cloud,
          base: row.base,
          canPush: (tag) => !tag.startsWith(personTagPrefix) && (tagByName[tag]?.userAssignable ?? true),
        );

        final failedAdds = <String>{};
        final failedRemoves = <String>{};
        for (final tag in merge.toAdd) {
          try {
            final id = await ensureTagId(tag);
            if (id == null) throw NextcloudException('Could not create tag "$tag"');
            await client.assignTag(fileId, id);
            report.tagsPushed++;
          } on NextcloudException catch (e) {
            if (e.statusCode == 401) rethrow;
            failedAdds.add(tag);
            report.errors.add(e.message);
          }
        }
        for (final tag in merge.toRemove) {
          try {
            final id = tagByName[tag]?.id;
            if (id != null) {
              await client.unassignTag(fileId, id);
              report.tagsPushed++;
            }
          } on NextcloudException catch (e) {
            if (e.statusCode == 401) rethrow;
            failedRemoves.add(tag);
            report.errors.add(e.message);
          }
        }

        final newTags = {...merge.merged, ...failedAdds}.difference(failedRemoves);
        final newBase = {...merge.merged.difference(failedAdds), ...failedRemoves};
        if (!const SetEquality<String>().equals(newTags, row.tags) || !const SetEquality<String>().equals(newBase, row.base)) {
          put(row.copyWith(tags: newTags, base: newBase));
        }
      }

      // persist and refresh the UI

      final previousTags = {for (final id in changedRows.keys) id: entryById[id]!.tags};
      await nextcloudTagStore.save(changedRows.values);
      final updated = <AvesEntry>{};
      for (final id in changedRows.keys) {
        final entry = entryById[id]!;
        entry.invalidateTags();
        if (!const SetEquality<String>().equals(previousTags[id]!, entry.tags)) updated.add(entry);
      }
      report.updatedEntries = updated.length;
      if (updated.isNotEmpty) {
        source.invalidateTagFilterSummary(entries: updated);
        source.onCatalogMetadataChanged();
      }

      await nextcloudConfig.markSynced();
      return report;
    } finally {
      client.close();
      _running = false;
    }
  }
}
