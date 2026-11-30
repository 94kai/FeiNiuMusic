import 'dart:async';

import 'package:feiniu_music/app/services/player/queue_page_fill.dart';
import 'package:feiniu_music/app/state/song_state.dart';
import 'package:flutter_test/flutter_test.dart';

SongEntity _song(String id, {String? title, bool playable = true}) =>
    SongEntity(
      id: id,
      title: title ?? id,
      artist: '[]',
      uri: playable ? 'https://music.example/$id.mp3' : '',
    );

bool _isPlayable(SongEntity song) => song.uri!.isNotEmpty;

List<String> _ids(List<SongEntity> songs) =>
    songs.map((song) => song.id).toList();

void main() {
  test('seed deduplication preserves order and the selected duplicate', () {
    final selected = _song('b', title: 'Tapped result');
    final initial = [
      _song('a', playable: false),
      _song('a', title: 'Same title'),
      _song('b'),
      _song('c', title: 'Same title'),
      selected,
    ];

    final (songs, index) = prepareUniqueQueue(initial, 4, _isPlayable);

    expect(_ids(songs), ['a', 'b', 'c']);
    expect(index, 1);
    expect(songs[index], same(selected));
  });

  test(
    'overlapping pages count only new playable IDs up to capacity',
    () async {
      final requests = <int>[];
      final result = await collectQueuePages(
        base: [_song('a'), _song('b')],
        capacity: 5,
        isCurrent: () => true,
        isPlayableUnique: _isPlayable,
        fetchMore: (page) async {
          requests.add(page);
          return page == 1
              ? [
                  _song('b'),
                  _song('c', playable: false),
                  _song('d'),
                  _song('d'),
                ]
              : [_song('d'), _song('e'), _song('c'), _song('f')];
        },
      );

      expect(requests, [1, 2]);
      expect(_ids(result), ['d', 'e', 'c']);
    },
  );

  test(
    'a duplicate-only page terminates without discarding new songs',
    () async {
      final requests = <int>[];
      final result = await collectQueuePages(
        base: [_song('a')],
        capacity: 10,
        isCurrent: () => true,
        isPlayableUnique: _isPlayable,
        fetchMore: (page) async {
          requests.add(page);
          return [_song('a'), _song('b')];
        },
      );

      expect(requests, [1, 2]);
      expect(_ids(result), ['b']);
    },
  );

  test('a known page bound is honored even below queue capacity', () async {
    final requests = <int>[];
    Future<List<SongEntity>> collect(int maxPages) => collectQueuePages(
      base: [_song('a')],
      capacity: 10,
      isCurrent: () => true,
      isPlayableUnique: _isPlayable,
      maxPages: maxPages,
      fetchMore: (page) async {
        requests.add(page);
        return [_song('page-$page')];
      },
    );

    expect(await collect(0), isEmpty);
    expect(requests, isEmpty);
    expect(_ids(await collect(2)), ['page-1', 'page-2']);
    expect(requests, [1, 2]);
  });

  test('an empty page or fetch error preserves progress and stops', () async {
    for (final throwsError in [false, true]) {
      final requests = <int>[];
      final result = await collectQueuePages(
        base: [_song('a')],
        capacity: 10,
        isCurrent: () => true,
        isPlayableUnique: _isPlayable,
        fetchMore: (page) async {
          requests.add(page);
          if (page == 1) return [_song('b')];
          if (throwsError) throw StateError('failed request');
          return [];
        },
      );

      expect(requests, [1, 2]);
      expect(_ids(result), ['b']);
    }
  });

  test(
    'a changed queue discards progress and stops requesting pages',
    () async {
      final inFlight = Completer<List<SongEntity>>();
      final requestedSecondPage = Completer<void>();
      final requests = <int>[];
      var isCurrent = true;
      final result = collectQueuePages(
        base: [_song('a')],
        capacity: 10,
        isCurrent: () => isCurrent,
        isPlayableUnique: _isPlayable,
        fetchMore: (page) async {
          requests.add(page);
          if (page == 1) return [_song('b')];
          requestedSecondPage.complete();
          return inFlight.future;
        },
      );

      await requestedSecondPage.future;
      isCurrent = false;
      inFlight.complete([_song('c')]);

      expect(await result, isEmpty);
      expect(requests, [1, 2]);
    },
  );
}
