import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:feiniu_music/app/services/audio/cache_source.dart';
import 'package:feiniu_music/app/services/audio/stream_cache_service.dart';
import 'package:feiniu_music/app/state/settings_cache_state.dart';

void main() {
  final overrides = HttpOverrides.current;
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = overrides;
  final cache = StreamCacheService.instance;
  late Directory temporary;
  late Directory retained;

  setUp(() async {
    cache.resetForTest();
    AppCacheSettings.resetForTest();
    SharedPreferences.setMockInitialValues({});
    final root = await Directory.systemTemp.createTemp('retain_audio_test');
    addTearDown(() => root.delete(recursive: true));
    temporary = Directory('${root.path}/cache');
    retained = Directory('${root.path}/support');
    await cache.setDirectoryForTest(temporary, retained: retained);
  });

  test(
    'migrates complete originals without breaking prepared playback',
    () async {
      final playing = await File(
        '${temporary.path}/playing.flac',
      ).writeAsBytes([1, 2]);
      final saved = await File('${temporary.path}/saved.mp3').writeAsBytes([3]);
      await File(
        '${temporary.path}/saved.mp3.mime',
      ).writeAsString('audio/mpeg');
      final part = await File(
        '${temporary.path}/other.mp3.part',
      ).writeAsBytes([4]);
      final transcode = await File(
        '${temporary.path}/tc_song_opus.mp4',
      ).writeAsBytes([5]);
      expect(
        (await cache.completeFileFor(
          'playing',
          ext: 'flac',
          forPlayback: true,
        ))?.path,
        playing.path,
      );

      expect(AppCacheSettings.retainCachedSongs.value, isFalse);
      await AppCacheSettings.setRetainCachedSongs(true);
      await cache.migrateRetainedSongs();

      expect(await playing.exists(), isTrue);
      expect(await saved.exists(), isFalse);
      expect(await part.exists(), isTrue);
      expect(await transcode.exists(), isTrue);
      final entries = await cache.cachedFiles();
      expect(
        entries.map((entry) => entry.songId),
        unorderedEquals(['playing', 'saved']),
      );
      expect(
        entries.every((entry) => entry.file.parent.path == retained.path),
        isTrue,
      );
      expect(
        await File('${retained.path}/saved.mp3.mime').readAsString(),
        'audio/mpeg',
      );

      await cache.deleteCachedFile(
        entries.singleWhere((entry) => entry.songId == 'playing'),
      );
      expect(await playing.exists(), isFalse);
      expect(await cache.completeFileFor('playing', ext: 'flac'), isNull);
    },
  );

  test(
    'new downloads publish outside cache and survive disable, quota and clear',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      const bytes = [1, 2, 3];
      server.listen((request) async {
        request.response.headers.contentType = ContentType('audio', 'flac');
        request.response.contentLength = bytes.length;
        request.response.add(bytes);
        await request.response.close();
      });

      await AppCacheSettings.setRetainCachedSongs(true);
      await cache.migrateRetainedSongs();
      AppCacheSettings.resetForTest();
      await AppCacheSettings.ensureLoaded();
      expect(AppCacheSettings.retainCachedSongs.value, isTrue);
      await cache.migrateRetainedSongs();
      final source = StreamAudioCacheSource(
        songId: 'download',
        uri: Uri.parse('http://127.0.0.1:${server.port}/track'),
        headers: const {},
        cacheFile: File('${temporary.path}/download.flac'),
        publish: cache.publishOriginalForTest,
      );
      await source.precache();
      expect(await source.partFile.exists(), isFalse);
      expect(source.cacheFile.parent.path, retained.path);
      expect(await source.cacheFile.readAsBytes(), bytes);
      expect((await source.request()).contentType, 'audio/flac');

      // Force an on-disk publication error without filling the test volume.
      await Directory('${retained.path}/blocked.flac').create();
      final blocked = StreamAudioCacheSource(
        songId: 'blocked',
        uri: source.uri,
        headers: const {},
        cacheFile: File('${temporary.path}/blocked.flac'),
        publish: cache.publishOriginalForTest,
      );
      await expectLater(
        blocked.precache(),
        throwsA(isA<FileSystemException>()),
      );
      expect(await blocked.partFile.exists(), isFalse);
      expect(await source.cacheFile.readAsBytes(), bytes);

      AppCacheSettings.cacheLimitMb.value = 1;
      await AppCacheSettings.setRetainCachedSongs(false);
      final normal = File('${temporary.path}/normal.mp3');
      final part = await File('${normal.path}.part').writeAsBytes(bytes);
      expect(cache.publishOriginalForTest(part, normal).path, normal.path);
      await File(
        '${temporary.path}/overflow.mp3',
      ).writeAsBytes(List.filled(2 * 1024 * 1024, 0));
      await cache.evictIfNeeded();
      await cache.clearTemporary();
      expect(await normal.exists(), isFalse);

      cache.resetForTest();
      await cache.setDirectoryForTest(temporary, retained: retained);
      final hit = await cache.completeFileFor('download', ext: 'flac');
      expect(await hit?.readAsBytes(), bytes);
      expect(await cache.retainedSize(), bytes.length);
      expect((await cache.cachedFiles()).single.songId, 'download');
    },
  );
}
