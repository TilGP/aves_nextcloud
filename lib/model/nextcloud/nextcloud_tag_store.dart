import 'dart:convert';

import 'package:aves/model/entry/entry.dart';
import 'package:aves/services/common/services.dart';
import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

class NextcloudTagRow {
  final int entryId;

  // Nextcloud file ID, null until the local entry is matched with a remote file
  final int? fileId;

  // tags as seen in Aves
  final Set<String> tags;

  // tags as of the last successful sync with Nextcloud
  final Set<String> base;

  const new({
    required this.entryId,
    required this.fileId,
    required this.tags,
    required this.base,
  });

  NextcloudTagRow copyWith({int? fileId, Set<String>? tags, Set<String>? base}) {
    return NextcloudTagRow(
      entryId: entryId,
      fileId: fileId ?? this.fileId,
      tags: tags ?? this.tags,
      base: base ?? this.base,
    );
  }

  Map<String, Object?> toMap() => {
    'id': entryId,
    'fileId': fileId,
    'tags': jsonEncode(tags.toList()),
    'base': jsonEncode(base.toList()),
  };

  static Set<String> _decode(Object? v) => v is String ? (jsonDecode(v) as List).cast<String>().toSet() : {};

  static NextcloudTagRow fromMap(Map<String, Object?> map) {
    return NextcloudTagRow(
      entryId: map['id'] as int,
      fileId: map['fileId'] as int?,
      tags: _decode(map['tags']),
      base: _decode(map['base']),
    );
  }
}

// Tags of entries synced with Nextcloud are stored in their own database,
// instead of being written to the media files (which would make the Nextcloud app upload them again).
// When a row exists for an entry, it takes precedence over the tags embedded in the file.
class NextcloudTagStore {
  static const _table = 'nextcloudTags';

  Database? _db;
  final Map<int, NextcloudTagRow> _rows = {};

  Future<void> init() async {
    try {
      final path = pContext.join(await getDatabasesPath(), 'nextcloud.db');
      final db = _db = await openDatabase(
        path,
        version: 1,
        onCreate: (db, version) => db.execute(
          'CREATE TABLE $_table('
          'id INTEGER PRIMARY KEY'
          ', fileId INTEGER'
          ', tags TEXT'
          ', base TEXT'
          ')',
        ),
      );
      final rows = await db.query(_table);
      _rows
        ..clear()
        ..addEntries(rows.map(NextcloudTagRow.fromMap).map((row) => MapEntry(row.entryId, row)));
    } catch (error, stack) {
      // tags embedded in files remain available without this optional database
      debugPrint('failed to open Nextcloud tag database error=$error\n$stack');
    }
  }

  NextcloudTagRow? rowFor(int entryId) => _rows[entryId];

  Set<String>? tagsFor(int entryId) => _rows[entryId]?.tags;

  Iterable<NextcloudTagRow> get rows => _rows.values;

  Future<void> save(Iterable<NextcloudTagRow> rows) async {
    final db = _db;
    final list = rows.toList();
    for (final row in list) {
      _rows[row.entryId] = row;
    }
    if (db == null || list.isEmpty) return;
    final batch = db.batch();
    for (final row in list) {
      batch.insert(_table, row.toMap(), conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  // record the tags edited by the user in Aves, to be pushed on next sync
  Future<void> setLocalTags(AvesEntry entry, Set<String> tags) async {
    final existing = _rows[entry.id];
    await save([
      (existing ?? NextcloudTagRow(entryId: entry.id, fileId: null, tags: const {}, base: const {})).copyWith(tags: Set.of(tags)),
    ]);
    entry.invalidateTags();
  }

  Future<void> clear() async {
    _rows.clear();
    await _db?.delete(_table);
  }

  @visibleForTesting
  void putForTest(NextcloudTagRow row) => _rows[row.entryId] = row;
}

final NextcloudTagStore nextcloudTagStore = NextcloudTagStore();
