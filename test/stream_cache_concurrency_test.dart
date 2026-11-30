import 'dart:async';
import 'dart:io';

import 'package:feiniu_music/app/services/audio/stream_cache_service.dart';
import 'package:feiniu_music/app/services/debug_log_service.dart';
import 'package:feiniu_music/app/services/feiniu/api_client.dart';
import 'package:feiniu_music/app/state/song_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

const _ioTimeout = Duration(seconds: 5);
final _firstChunk = List<int>.filled(4096, 1);
final _lastChunk = List<int>.filled(4096, 2);

SongEntity _song(String id) =>
    SongEntity(id: id, title: id, artist: '[]', format: 'mp3');

void main() {
  final httpOverrides = HttpOverrides.current;
  TestWidgetsFlutterBinding.ensureInitialized();
  // These tests use a real loopback server rather than the widget binding's HTTP stub.
  HttpOverrides.global = httpOverrides;
  final cache = StreamCacheService.instance;
  final api = FeiNiuApiClient.instance;
  late Directory dir;
  late Completer<bool> finishTransfer;

  setUp(() async {
    cache.resetForTest();
    addTearDown(cache.resetForTest);
    dir = await Directory.systemTemp.createTemp('stream_cache_concurrency_');
    addTearDown(() => dir.delete(recursive: true));
    await cache.setDirectoryForTest(dir);

    finishTransfer = Completer<bool>();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      if (!finishTransfer.isCompleted) finishTransfer.complete(false);
      await server.close(force: true);
    });
    server.listen((request) async {
      final response = request.response;
      switch (request.uri.path) {
        case '/playlist.m3u8':
          response.write(
            '#EXTM3U\n#EXTINF:1,\n/a.m4s\n#EXTINF:1,\n/missing.m4s\n',
          );
          await response.close();
          return;
        case '/a.m4s':
          response.add(_firstChunk);
          await response.close();
          return;
        case '/missing.m4s':
          response.statusCode = HttpStatus.notFound;
          await response.close();
          return;
      }
      if (request.headers.value(HttpHeaders.rangeHeader) == 'bytes=0-0') {
        // URL resolution only probes the headers; it must not block on the body.
        response.statusCode = HttpStatus.partialContent;
        response.contentLength = 0;
        await response.close();
        return;
      }

      response.bufferOutput = false;
      response.headers.contentType = ContentType('audio', 'mpeg');
      response.contentLength = _firstChunk.length + _lastChunk.length;
      response.add(_firstChunk);
      await response.flush();
      if (await finishTransfer.future) {
        response.add(_lastChunk);
        await response.close();
      } else {
        // Close before sending all of the advertised body to fail the download.
        await server.close(force: true);
      }
    });
    final previousBaseUrl = api.baseUrl;
    addTearDown(() => api.setBaseUrl(previousBaseUrl));
    await api.setBaseUrl('http://${server.address.address}:${server.port}');
  });

  test('preparing a second song preserves the active partial download', () async {
    final stale = File(p.join(dir.path, 'stale.mp3.part'));
    await stale.writeAsBytes([0]);
    final first = await cache.sourceForSong(_song('first'));
    expect(
      await stale.exists(),
      isFalse,
      reason: 'first use cleans stale parts',
    );

    // A byte-range request returns only after the first bytes have reached disk.
    await first.request(0, 1).timeout(_ioTimeout);
    expect(first.isDownloading, isTrue);
    expect(await first.partFile.length(), greaterThan(0));

    await cache.sourceForSong(_song('second'));
    expect(await first.partFile.exists(), isTrue);

    finishTransfer.complete(true);
    await first.downloadDone.timeout(_ioTimeout);
    expect(await first.cacheFile.readAsBytes(), [
      ..._firstChunk,
      ..._lastChunk,
    ]);
    expect(await first.mimeFile.readAsString(), 'audio/mpeg');
    expect(await first.partFile.exists(), isFalse);
  });

  test('a truncated transfer cleans up and logs its failure stage', () async {
    final logs = DebugLogService.instance;
    SharedPreferences.setMockInitialValues({});
    addTearDown(logs.resetForTest);
    await logs.setEnabled(true);
    final source = await cache.sourceForSong(_song('broken'));
    await source.request(0, 1).timeout(_ioTimeout);
    expect(await source.partFile.length(), greaterThan(0));
    expect(await source.mimeFile.readAsString(), 'audio/mpeg');

    final failure = expectLater(
      source.downloadDone.timeout(_ioTimeout),
      throwsA(isA<HttpException>()),
    );
    finishTransfer.complete(false);
    await failure;

    expect(await source.cacheFile.exists(), isFalse);
    expect(await source.partFile.exists(), isFalse);
    expect(await source.mimeFile.exists(), isFalse);
    final trace = logs.exportText();
    expect(trace, contains('id=broken download-response status=200'));
    expect(trace, contains('id=broken download-failed stage=read-body'));
    expect(trace, contains('expected=8192'));
    expect(trace, isNot(contains(api.baseUrl)));
    expect(trace, isNot(contains(dir.path)));
    await logs.flush();
  });

  test('a missing transcode segment removes the partial MP4', () async {
    await cache.cacheTranscodedSong(
      'transcoded',
      'mp3',
      '${api.baseUrl}/playlist.m3u8',
    );
    expect(
      await File(p.join(dir.path, 'tc_transcoded_mp3.mp4.part')).exists(),
      isFalse,
    );
    expect(await cache.transcodeCompleteFileFor('transcoded', 'mp3'), isNull);
  });
}
