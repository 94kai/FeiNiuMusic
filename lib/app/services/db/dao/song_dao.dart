import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import '../db_constants.dart';
import '../db_helper.dart';
import '../../../state/song_state.dart';
import '../../../utils/cache_version_store.dart';

class SongDao {
  static final SongDao instance = SongDao._();
  SongDao._();

  static const String cacheVersionScope = 'song_library';

  /// API 缓存的永久 TTL 哨兵值：ttl_ms 存 -1 表示永久（不清空、不按时间淘汰），
  /// 语义对齐「数据永久缓存，除非清空缓存或下次刷新」。
  static const int kCacheTtlPermanent = -1;
  static const int _maxIdsPerQuery = 500;

  final _changes = ValueNotifier<int>(0);

  /// Signals after a song metadata write has committed.
  Listenable get changes => _changes;

  void _publishChange() {
    CacheVersionStore.instance.bump(cacheVersionScope);
    _changes.value++;
  }

  Future<int> upsertSongs(List<SongEntity> songs) async {
    if (songs.isEmpty) return 0;
    final db = await DbHelper.instance.database;
    final uniqueIds = songs.map((song) => song.id).toSet().toList();
    final added = await db.transaction<int>((txn) async {
      final existingIds = <String>{};
      for (
        var offset = 0;
        offset < uniqueIds.length;
        offset += _maxIdsPerQuery
      ) {
        final end = (offset + _maxIdsPerQuery).clamp(0, uniqueIds.length);
        final ids = uniqueIds.sublist(offset, end);
        final placeholders = List.filled(ids.length, '?').join(',');
        final rows = await txn.query(
          DbConstants.tableSongs,
          columns: ['id'],
          where: 'id IN ($placeholders)',
          whereArgs: ids,
        );
        existingIds.addAll(rows.map((row) => row['id']).whereType<String>());
      }

      final batch = txn.batch();
      for (final song in songs) {
        batch.insert(
          DbConstants.tableSongs,
          song.toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await batch.commit(noResult: true);
      return uniqueIds.length - existingIds.length;
    });
    _publishChange();
    return added;
  }

  /// Fills a missing record without overwriting edits or other library data.
  Future<bool> insertIfMissing(SongEntity song) async {
    final db = await DbHelper.instance.database;
    final inserted = await db.transaction((txn) async {
      await txn.insert(
        DbConstants.tableSongs,
        song.toMap(),
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      return (Sqflite.firstIntValue(await txn.rawQuery('SELECT changes()')) ??
              0) >
          0;
    });
    if (inserted) _publishChange();
    return inserted;
  }

  Future<int> countAll() async {
    final db = await DbHelper.instance.database;
    final result = await db.rawQuery(
      'SELECT COUNT(*) as total FROM ${DbConstants.tableSongs}',
    );
    if (result.isEmpty) return 0;
    final value = result.first['total'];
    if (value is int) return value;
    return int.tryParse(value?.toString() ?? '') ?? 0;
  }

  Future<List<SongEntity>> fetchAll() async {
    final db = await DbHelper.instance.database;
    final rows = await db.query(
      DbConstants.tableSongs,
      orderBy: 'title COLLATE NOCASE',
    );
    return rows.map(SongEntity.fromMap).toList();
  }

  /// Reads current metadata for these IDs, retaining the caller's order.
  Future<List<SongEntity>> fetchByIds(List<String> ids) async {
    if (ids.isEmpty) return const [];
    final db = await DbHelper.instance.database;
    final uniqueIds = ids.toSet().toList();
    final songs = <String, SongEntity>{};
    for (var offset = 0; offset < uniqueIds.length; offset += _maxIdsPerQuery) {
      final end = (offset + _maxIdsPerQuery).clamp(0, uniqueIds.length);
      final batch = uniqueIds.sublist(offset, end);
      final placeholders = List.filled(batch.length, '?').join(',');
      final rows = await db.query(
        DbConstants.tableSongs,
        where: 'id IN ($placeholders)',
        whereArgs: batch,
      );
      for (final row in rows) {
        final song = SongEntity.fromMap(row);
        songs[song.id] = song;
      }
    }
    return ids.map((id) => songs[id]).whereType<SongEntity>().toList();
  }

  /// 本机累计播放次数；未记录播放的歌曲不在结果中。
  Future<Map<String, int>> fetchPlayCountsByIds(List<String> songIds) async {
    if (songIds.isEmpty) return const {};
    final db = await DbHelper.instance.database;
    final ids = songIds.toSet().toList();
    final counts = <String, int>{};
    for (var offset = 0; offset < ids.length; offset += _maxIdsPerQuery) {
      final end = (offset + _maxIdsPerQuery).clamp(0, ids.length);
      final batch = ids.sublist(offset, end);
      final placeholders = List.filled(batch.length, '?').join(',');
      final rows = await db.query(
        DbConstants.tableSongStats,
        columns: ['songId', 'playCount'],
        where: 'songId IN ($placeholders)',
        whereArgs: batch,
      );
      for (final row in rows) {
        counts[row['songId'] as String] = row['playCount'] as int;
      }
    }
    return counts;
  }

  Future<int> deleteByIds(List<String> ids) async {
    if (ids.isEmpty) return 0;
    final db = await DbHelper.instance.database;
    final placeholders = List.filled(ids.length, '?').join(',');
    final result = await db.delete(
      DbConstants.tableSongs,
      where: 'id IN ($placeholders)',
      whereArgs: ids,
    );
    _publishChange();
    return result;
  }

  // region API 缓存

  Future<void> cacheApiResponse(String key, String json, {int? ttlMs}) async {
    final db = await DbHelper.instance.database;
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.insert(DbConstants.tableApiCache, {
      'cache_key': key,
      'json_data': json,
      'cached_at_ms': now,
      // null → 永久（ttl_ms 存 -1）；显式传值则存实际 TTL
      'ttl_ms': ttlMs ?? kCacheTtlPermanent,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<String?> getCachedApiResponse(
    String key, {
    bool ignoreTtl = false,
  }) async {
    final db = await DbHelper.instance.database;
    if (ignoreTtl) {
      final rows = await db.query(
        DbConstants.tableApiCache,
        where: 'cache_key = ?',
        whereArgs: [key],
        limit: 1,
      );
      if (rows.isEmpty) return null;
      return rows.first['json_data'] as String?;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final rows = await db.query(
      DbConstants.tableApiCache,
      // 永久项（ttl_ms = -1）不按时间过期
      where: 'cache_key = ? AND (ttl_ms < 0 OR (cached_at_ms + ttl_ms) > ?)',
      whereArgs: [key, now],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.first['json_data'] as String?;
  }

  Future<void> clearExpiredCache() async {
    final db = await DbHelper.instance.database;
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.delete(
      DbConstants.tableApiCache,
      // 永久项（ttl_ms = -1）保留，只清有 TTL 且已过期的
      where: 'ttl_ms >= 0 AND (cached_at_ms + ttl_ms) < ?',
      whereArgs: [now],
    );
  }

  /// 清空全部 API 响应缓存（设置页「清理缓存」入口）
  Future<void> clearApiCache() async {
    final db = await DbHelper.instance.database;
    await db.delete(DbConstants.tableApiCache);
  }

  /// API 缓存条目数（设置页展示占用）
  Future<int> apiCacheCount() async {
    final db = await DbHelper.instance.database;
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS c FROM ${DbConstants.tableApiCache}',
    );
    return rows.isEmpty ? 0 : (rows.first['c'] as int?) ?? 0;
  }

  // endregion
}
