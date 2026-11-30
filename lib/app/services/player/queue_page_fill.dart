import 'package:flutter/foundation.dart';

import '../../state/song_state.dart';

/// Keeps the first position for each track ID, but retains the tapped entry.
(List<SongEntity>, int) prepareUniqueQueue(
  List<SongEntity> songs,
  int startIndex,
  bool Function(SongEntity) isPlayable,
) {
  final selected = songs[startIndex];
  final unique = <String, SongEntity>{};
  for (final song in songs) {
    if (isPlayable(song)) unique.putIfAbsent(song.id, () => song);
  }
  if (unique.containsKey(selected.id) && isPlayable(selected)) {
    unique[selected.id] = selected;
  }
  final queue = unique.values.toList();
  final remapped = queue.indexWhere((song) => song.id == selected.id);
  return (queue, remapped < 0 ? 0 : remapped);
}

Future<List<SongEntity>> collectQueuePages({
  required List<SongEntity> base,
  required Future<List<SongEntity>> Function(int page) fetchMore,
  required int capacity,
  required bool Function() isCurrent,
  int? maxPages,
  bool Function(SongEntity)? isPlayableUnique,
}) async {
  final seenIds = isPlayableUnique == null
      ? null
      : base.map((song) => song.id).toSet();
  final result = <SongEntity>[];
  for (
    var page = 1;
    base.length + result.length < capacity &&
        (maxPages == null || page <= maxPages) &&
        isCurrent();
    page++
  ) {
    final List<SongEntity> next;
    try {
      next = await fetchMore(page);
    } catch (error) {
      if (kDebugMode) {
        debugPrint(
          'PlayerService queue page $page failed: ${error.runtimeType}',
        );
      }
      break;
    }
    if (!isCurrent()) return [];
    if (next.isEmpty) break;
    if (isPlayableUnique == null) {
      result.addAll(next);
      continue;
    }

    final before = result.length;
    for (final song in next) {
      if (isPlayableUnique(song) && seenIds!.add(song.id)) {
        result.add(song);
        if (base.length + result.length >= capacity) break;
      }
    }
    if (before == result.length) break;
  }
  return isCurrent() ? result : [];
}
