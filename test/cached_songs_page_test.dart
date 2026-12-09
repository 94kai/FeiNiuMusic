import 'dart:io';

import 'package:feiniu_music/app/services/audio/stream_cache_service.dart';
import 'package:feiniu_music/app/services/db/dao/song_dao.dart';
import 'package:feiniu_music/app/services/db/db_constants.dart';
import 'package:feiniu_music/app/services/db/db_helper.dart';
import 'package:feiniu_music/app/services/feiniu/api_client.dart';
import 'package:feiniu_music/app/services/player_service.dart';
import 'package:feiniu_music/app/state/settings_cache_state.dart';
import 'package:feiniu_music/app/state/song_state.dart';
import 'package:feiniu_music/pages/settings/cached_songs_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

SongEntity _song(String id, String title) =>
    SongEntity(id: id, title: title, artist: '[]', format: 'mp3');

Future<void> _expectEventually(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 100 && finder.evaluate().isEmpty; i++) {
    // Directory scanning and sqflite run outside Flutter's fake clock.
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(finder, findsOneWidget);
}

Future<void> _pumpDialogTransition(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  final httpOverrides = HttpOverrides.current;
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = httpOverrides;

  final dao = SongDao.instance;
  final cache = StreamCacheService.instance;
  late Directory cacheDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    DbHelper.instance.resetForTest(overridePath: inMemoryDatabasePath);
    await DbHelper.instance.database;
    cache.resetForTest();
    cacheDir = await Directory.systemTemp.createTemp('cached_songs_test_');
    await cache.setDirectoryForTest(cacheDir);
    // The shared player owns timers beyond the widget's lifetime.
    final _ = PlayerService.instance;
  });

  tearDown(() async {
    DbHelper.instance.resetForTest();
    cache.resetForTest();
    await cacheDir.delete(recursive: true);
  });

  testWidgets('joins complete files with metadata hydrated while open', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await File(p.join(cacheDir.path, 'regular-guid.flac')).writeAsBytes([1]);
      await File(p.join(cacheDir.path, 'legacy_id.mp3')).writeAsBytes([2]);
      await File(
        p.join(cacheDir.path, 'still-downloading.mp3.part'),
      ).writeAsBytes([3]);
    });

    await tester.pumpWidget(const MaterialApp(home: CachedSongsPage()));
    await _expectEventually(tester, find.text('还没有缓存的歌曲'));

    await tester.runAsync(
      () => dao.upsertSongs([
        _song('regular-guid', 'Regular track'),
        _song('legacy/id', 'Legacy track'),
        _song('still-downloading', 'Incomplete track'),
      ]),
    );

    await _expectEventually(tester, find.text('Regular track'));
    expect(find.text('Legacy track'), findsOneWidget);
    expect(find.textContaining('FLAC ·'), findsOneWidget);
    expect(find.text('Incomplete track'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'a complete download saves missing metadata and refreshes the page',
    (tester) async {
      final api = FeiNiuApiClient.instance;
      final previousBaseUrl = api.baseUrl;
      final song = _song('download-guid', 'Newly downloaded track');
      final server = (await tester.runAsync(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((request) async {
          final response = request.response;
          if (request.headers.value(HttpHeaders.rangeHeader) == 'bytes=0-0') {
            response.statusCode = HttpStatus.partialContent;
            response.contentLength = 0;
          } else {
            response.headers.contentType = ContentType('audio', 'mpeg');
            response.contentLength = 3;
            response.add([1, 2, 3]);
          }
          await response.close();
        });
        await api.setBaseUrl('http://${server.address.address}:${server.port}');
        return server;
      }))!;
      addTearDown(() async {
        await server.close(force: true);
        await api.setBaseUrl(previousBaseUrl);
      });

      await tester.pumpWidget(const MaterialApp(home: CachedSongsPage()));
      await _expectEventually(tester, find.text('还没有缓存的歌曲'));

      await tester.runAsync(() async {
        final source = await cache.sourceForSong(song);
        await source.precache().timeout(const Duration(seconds: 5));
        expect(await source.cacheFile.exists(), isTrue);
      });
      await _expectEventually(tester, find.text('Newly downloaded track'));
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('a playback cache hit restores metadata without downloading', (
    tester,
  ) async {
    final song = _song('old-cache', 'Recovered track');
    final file = File(p.join(cacheDir.path, 'old-cache.mp3'));
    await tester.runAsync(() => file.writeAsBytes([1, 2, 3]));
    await tester.pumpWidget(const MaterialApp(home: CachedSongsPage()));
    await _expectEventually(tester, find.text('还没有缓存的歌曲'));

    await tester.runAsync(() async {
      final hit = await cache.completeFileFor(
        song.id,
        song: song,
        forPlayback: true,
      );
      expect(hit?.path, file.path);
    });
    await _expectEventually(tester, find.text('Recovered track'));
    await tester.pumpWidget(const SizedBox());
  });

  test(
    'retention caches the selected direct song, not prepared neighbors',
    () async {
      final api = FeiNiuApiClient.instance;
      final previousBaseUrl = api.baseUrl;
      final retained = Directory(p.join(cacheDir.path, 'retained'));
      await cache.setDirectoryForTest(cacheDir, retained: retained);
      await AppCacheSettings.setRetainCachedSongs(true);
      addTearDown(() => AppCacheSettings.setRetainCachedSongs(false));
      final downloads = <String?>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await server.close(force: true);
        await api.setBaseUrl(previousBaseUrl);
      });
      server.listen((request) async {
        final response = request.response;
        if (request.headers.value(HttpHeaders.rangeHeader) == 'bytes=0-0') {
          response.statusCode = HttpStatus.partialContent;
          response.contentLength = 0;
        } else if (request.uri.path.endsWith('/stream')) {
          downloads.add(request.uri.queryParameters['guid']);
          response.contentLength = 3;
          response.add([1, 2, 3]);
        } else {
          response.statusCode = HttpStatus.notFound;
        }
        await response.close();
      });
      await api.setBaseUrl('http://${server.address.address}:${server.port}');
      final player = PlayerService.instance;
      final selected = _song('selected', 'Selected track');
      await player.prepareJustAudioSongForTest(
        _song('neighbor', 'Neighbor track'),
        isCurrent: false,
      );
      await player.prepareJustAudioSongForTest(selected, isCurrent: true);
      for (var i = 0; i < 100; i++) {
        if ((await dao.fetchByIds([selected.id])).isNotEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(downloads, [selected.id]);
      expect(
        (await cache.cachedFiles()).single.file.parent.path,
        retained.path,
      );
      expect(
        (await dao.fetchByIds([selected.id])).single.title,
        selected.title,
      );
    },
  );

  test(
    'filling cached metadata does not overwrite existing song edits',
    () async {
      final edited = _song('already-known', 'Edited title');
      await dao.upsertSongs([edited]);
      var changes = 0;
      void onChange() => changes++;
      dao.changes.addListener(onChange);
      addTearDown(() => dao.changes.removeListener(onChange));

      await dao.insertIfMissing(_song(edited.id, 'Old title from search'));

      expect((await dao.fetchByIds([edited.id])).single.title, edited.title);
      expect(changes, 0);
    },
  );

  testWidgets('shows cache timestamps and play counts on a narrow layout', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.runAsync(() async {
      await dao.upsertSongs([
        _song('alpha/id', 'Alpha'),
        _song('beta', 'Beta'),
      ]);
      final db = await DbHelper.instance.database;
      for (final (id, count) in [('alpha/id', 7), ('beta', 0)]) {
        await db.insert(DbConstants.tableSongStats, {
          'songId': id,
          'listenMs': 0,
          'playCount': count,
          'lastPlayedMs': 0,
        });
      }
      final alpha = await File(
        p.join(cacheDir.path, 'alpha_id.flac'),
      ).writeAsBytes([1]);
      final beta = await File(
        p.join(cacheDir.path, 'beta.mp3'),
      ).writeAsBytes([2]);
      await alpha.setLastModified(DateTime(2025, 4, 8, 9, 6));
      await beta.setLastModified(DateTime(2025, 1, 2, 3, 4));
    });

    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: const TextScaler.linear(1.8)),
          child: child!,
        ),
        home: const CachedSongsPage(),
      ),
    );
    await _expectEventually(tester, find.text('7 次'));
    final alphaRow = find
        .ancestor(of: find.text('Alpha'), matching: find.byType(InkWell))
        .first;
    expect(
      find.descendant(of: alphaRow, matching: find.text('2025-04-08 09:06')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: alphaRow, matching: find.text('7 次')),
      findsOneWidget,
    );
    expect(find.text('2025-01-02 03:04'), findsOneWidget);
    expect(find.text('0 次'), findsOneWidget);
    expect(
      tester.getCenter(find.text('2025-04-08 09:06')).dy,
      closeTo(tester.getCenter(find.text('7 次')).dy, 0.5),
    );
    expect(
      tester.getTopLeft(find.text('Alpha')).dy,
      lessThan(tester.getTopLeft(find.text('Beta')).dy),
    );
    expect(tester.takeException(), isNull);
    await tester.tap(find.byTooltip('批量删除'));
    await tester.pump();
    expect(find.byType(Checkbox), findsNWidgets(2));
    expect(find.text('0 次'), findsOneWidget);
    expect(
      tester.getCenter(find.text('2025-01-02 03:04')).dy,
      closeTo(tester.getCenter(find.text('0 次')).dy, 0.5),
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('count query failure leaves the cached song usable', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await dao.upsertSongs([_song('test', 'Available track')]);
      await File(p.join(cacheDir.path, 'test.mp3')).writeAsBytes([1]);
      final db = await DbHelper.instance.database;
      await db.execute('DROP TABLE ${DbConstants.tableSongStats}');
    });

    await tester.pumpWidget(const MaterialApp(home: CachedSongsPage()));
    await _expectEventually(tester, find.text('Available track'));
    expect(find.text('次数未知'), findsOneWidget);
    expect(find.text('播放全部'), findsOneWidget);
    expect(find.byTooltip('删除缓存'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('selects files separately, cancels, and confirms cache removal', (
    tester,
  ) async {
    final mp3 = File(p.join(cacheDir.path, 'alpha.mp3'));
    final flac = File(p.join(cacheDir.path, 'alpha.flac'));
    final other = File(p.join(cacheDir.path, 'beta.mp3'));
    await tester.runAsync(() async {
      await dao.upsertSongs([_song('alpha', 'Alpha'), _song('beta', 'Beta')]);
      await mp3.writeAsBytes([1]);
      await flac.writeAsBytes([2, 3]);
      await other.writeAsBytes([4]);
    });

    await tester.pumpWidget(const MaterialApp(home: CachedSongsPage()));
    await _expectEventually(tester, find.text('Beta'));
    await tester.tap(find.byTooltip('批量删除'));
    await tester.pump();
    expect(find.text('已选 0 项'), findsOneWidget);
    expect(find.text('播放全部'), findsNothing);
    final deleteSelectedButton = find.ancestor(
      of: find.text('删除所选'),
      matching: find.byWidgetPredicate((widget) => widget is TextButton),
    );
    expect(tester.widget<TextButton>(deleteSelectedButton).onPressed, isNull);

    await tester.tap(find.text('全选'));
    await tester.pump();
    expect(find.text('已选 3 项'), findsOneWidget);
    expect(
      tester
          .widgetList<Checkbox>(find.byType(Checkbox))
          .every((box) => box.value!),
      isTrue,
    );
    await tester.tap(find.text('取消全选'));
    await tester.pump();
    expect(find.text('已选 0 项'), findsOneWidget);

    await tester.tap(find.textContaining('FLAC ·'));
    await tester.tap(find.text('Beta'));
    await tester.pump();
    expect(find.text('已选 2 项'), findsOneWidget);
    await tester.tap(find.text('删除所选'));
    await _pumpDialogTransition(tester);
    expect(find.textContaining('删除选中的 2 项缓存文件'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await _pumpDialogTransition(tester);
    expect(find.text('已选 2 项'), findsOneWidget);
    expect(flac.existsSync(), isTrue);
    expect(other.existsSync(), isTrue);

    await tester.tap(find.text('删除所选'));
    await _pumpDialogTransition(tester);
    await tester.tap(find.text('确定'));
    await _pumpDialogTransition(tester);
    await _expectEventually(tester, find.text('已删除 2 项缓存'));
    expect(find.textContaining('FLAC ·'), findsNothing);
    expect(mp3.existsSync(), isTrue);
    expect(flac.existsSync(), isFalse);
    expect(other.existsSync(), isFalse);
    expect(find.text('播放全部'), findsOneWidget);

    final alphaRow = find
        .ancestor(of: find.text('Alpha'), matching: find.byType(InkWell))
        .first;
    await tester.tap(
      find.descendant(of: alphaRow, matching: find.byTooltip('删除缓存')),
    );
    await _pumpDialogTransition(tester);
    expect(find.textContaining('删除《Alpha》的缓存文件'), findsOneWidget);
    await tester.tap(find.text('确定'));
    await _pumpDialogTransition(tester);
    await _expectEventually(tester, find.text('已删除缓存'));
    expect(mp3.existsSync(), isFalse);
    expect(find.text('还没有缓存的歌曲'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpWidget(const SizedBox());
  });

  test(
    'targeted lookup keeps order and finds IDs in multiple batches',
    () async {
      await dao.upsertSongs([_song('first', 'Older'), _song('last', 'Last')]);
      final ids = [
        'last',
        for (var i = 0; i < 1000; i++) 'missing-$i',
        'first',
        'last',
      ];
      expect((await dao.fetchByIds(ids)).map((song) => song.id), [
        'last',
        'first',
        'last',
      ]);
      await dao.upsertSongs([_song('first', 'Updated')]);
      expect((await dao.fetchByIds(ids)).map((song) => song.title), [
        'Last',
        'Updated',
        'Last',
      ]);
    },
  );
}
