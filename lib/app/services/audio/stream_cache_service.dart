import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../db/dao/song_dao.dart';
import '../debug_log_service.dart';
import '../feiniu/api_client.dart';
import '../feiniu/transcode_service.dart';
import '../../state/settings_cache_state.dart';
import '../../state/song_state.dart';
import 'cache_source.dart';

/// 音频流缓存管理器 —— 注册表 + 上限淘汰
///
/// - 缓存目录：`getTemporaryDirectory()/stream_cache/`（系统标准缓存目录，系统
///   空间不足时可自动清理）。迁移自旧的 `getApplicationSupportDirectory()/stream_cache/`
///   （app 私有目录，系统不会清）。首次进入新目录时把旧目录一次性清理掉。
/// - 自动保留开启时，完整原始音频发布到独立 app-support 目录，不参与淘汰。
/// - 注册表 `Map<songId, StreamAudioCacheSource>`：播放器与预缓存器**共享同一实例**，
///   保证每个缓存文件只有一个下载循环。
/// - 淘汰：总量超限时按 mtime 删最旧**完整文件**，直到 ≤ 上限。保护当前播放歌曲与
///   所有活跃下载（注册表键）；绝不删除 `.part`（进行中）与 `.mime`（元数据）。
class StreamCacheService {
  static final StreamCacheService instance = StreamCacheService._internal();

  /// 当前使用的缓存目录名（位于系统缓存目录下）。
  static const String dirName = 'stream_cache';
  static const String retainedDirName = 'retained_audio';

  /// 旧版缓存目录名（位于 app-support 目录下）。升级后首次运行清理一次，
  /// 由 [_prefsLegacyCleanupDone] 标记去重，只清一次。
  static const String legacyDirName = 'stream_cache';

  /// 旧版缓存目录是否已清理的持久化标记（SharedPreferences）。
  static const String _prefsLegacyCleanupDone =
      'stream_cache_legacy_cleanup_done';

  /// 兜底扩展名（无法确认格式时的默认后缀）。
  static const String defaultExtension = 'mp3';

  /// 会话内已确认的格式 → 扩展名缓存（避免反复解析格式）。
  final Map<String, String> _formatExtensions = {};

  final Map<String, StreamAudioCacheSource> _sources = {};
  Directory? _dir;
  Future<void>? _initFuture;
  Future<void>? _staleCleanup;
  Future<Directory?>? _retainedInit;
  Directory? _retainedDir;
  Future<void>? _retentionMigration;
  final Set<String> _temporaryPlaybackPaths = {};
  final Set<String> _transcodeDownloads = {};
  final _cachedFilesRevision = ValueNotifier<int>(0);

  /// Signals when a complete original file is published or evicted.
  Listenable get cachedFilesChanges => _cachedFilesRevision;

  /// 当前播放歌曲 id —— 由 PlayerService 每次切歌时设置（避免服务间循环依赖）。
  String? currentSongId;

  void _trace(String songId, String message) {
    DebugLogService.instance.add('[AudioCache] id=$songId $message');
  }

  StreamCacheService._internal() {
    AppCacheSettings.cacheLimitMb.addListener(_onLimitChanged);
    AppCacheSettings.retainCachedSongs.addListener(_onRetentionChanged);
  }

  /// 缓存是否开启（本方案缓存始终开启，默认 1GB 上限；`> 0` 即为开启）
  bool get isEnabled => AppCacheSettings.cacheLimitMb.value > 0;

  Future<Directory> _ensureDir() async {
    final dir = await _resolveDir();
    if (!await dir.exists()) await dir.create(recursive: true);
    // 所有首次写入者共用同一个清理任务；后续不会扫到本次运行的在途文件。
    await (_staleCleanup ??= _cleanupStaleFiles(dir));
    await migrateRetainedSongs();
    await evictIfNeeded();
    return dir;
  }

  Future<Directory?> _resolveRetainedDir() => _retainedInit ??= () async {
    try {
      final support = await getApplicationSupportDirectory();
      final dir = Directory(p.join(support.path, retainedDirName));
      _retainedDir = dir;
      return dir;
    } catch (error) {
      DebugLogService.instance.add(
        '[AudioCache] retained-dir failed type=${error.runtimeType}',
      );
      return null;
    }
  }();

  void _onRetentionChanged() {
    if (AppCacheSettings.retainCachedSongs.value) {
      _retentionMigration = (_retentionMigration ?? Future<void>.value()).then(
        (_) => _migrateRetainedSongs(),
      );
    } else {
      unawaited(evictIfNeeded());
    }
  }

  static bool _isOriginalCache(String name) =>
      !name.startsWith('tc_') &&
      !name.endsWith('.part') &&
      !name.endsWith('.mime') &&
      name.lastIndexOf('.') > 0;

  /// Import completed files without disrupting open or prepared playback sources.
  Future<void> migrateRetainedSongs() async {
    if (!AppCacheSettings.retainCachedSongs.value) return;
    await (_retentionMigration ??= _migrateRetainedSongs());
  }

  Future<void> _migrateRetainedSongs() async {
    if (!AppCacheSettings.retainCachedSongs.value) return;
    try {
      final retained = await _resolveRetainedDir();
      if (retained == null) return;
      final temp = await _resolveDir();
      if (!await temp.exists()) return;
      await retained.create(recursive: true);
      await for (final entity in temp.list(followLinks: false)) {
        if (!AppCacheSettings.retainCachedSongs.value) break;
        final name = p.basename(entity.path);
        if (entity is! File || !_isOriginalCache(name)) continue;
        final target = File(p.join(retained.path, name));
        final stem = _stemFromCacheName(name);
        // Existing audio sources can still reopen the temporary path.
        final keepOriginal =
            _temporaryPlaybackPaths.contains(entity.path) ||
            (currentSongId != null && safeCacheName(currentSongId!) == stem) ||
            _sources.keys.any((id) => safeCacheName(id) == stem);
        final staging = File('${target.path}.migration.part');
        try {
          if (target.existsSync() || entity.lengthSync() == 0) continue;
          if (keepOriginal) {
            final modified = await entity.lastModified();
            await entity.copy(staging.path);
            await staging.setLastModified(modified);
            if (!entity.existsSync() ||
                !AppCacheSettings.retainCachedSongs.value ||
                target.existsSync()) {
              continue;
            }
            staging.renameSync(target.path);
          } else {
            entity.renameSync(target.path);
          }
          _preserveMime(entity, target, keepOriginal: keepOriginal);
        } on FileSystemException catch (error) {
          _trace(
            stem,
            'retain-migration-failed errno=${error.osError?.errorCode}',
          );
        } finally {
          try {
            if (staging.existsSync()) staging.deleteSync();
          } on FileSystemException catch (_) {}
        }
      }
    } catch (error) {
      DebugLogService.instance.add(
        '[AudioCache] retain-migration failed type=${error.runtimeType}',
      );
    } finally {
      _cachedFilesRevision.value++;
    }
  }

  void _preserveMime(File from, File to, {bool keepOriginal = false}) {
    final mime = File('${from.path}.mime');
    try {
      if (!mime.existsSync()) return;
      if (keepOriginal) {
        mime.copySync('${to.path}.mime');
      } else {
        mime.renameSync('${to.path}.mime');
      }
    } on FileSystemException catch (error) {
      _trace(
        p.basename(from.path),
        'retain-mime-failed errno=${error.osError?.errorCode}',
      );
    }
  }

  File _publishOriginal(File part, File temporary) {
    if (!AppCacheSettings.retainCachedSongs.value) {
      return part.renameSync(temporary.path);
    }
    final retained = _retainedDir;
    if (retained == null) {
      throw FileSystemException('Retained audio directory is unavailable');
    }
    if (!retained.existsSync()) retained.createSync(recursive: true);
    final saved = part.renameSync(
      p.join(retained.path, p.basename(temporary.path)),
    );
    _preserveMime(temporary, saved);
    return saved;
  }

  @visibleForTesting
  File publishOriginalForTest(File part, File temporary) =>
      _publishOriginal(part, temporary);

  /// 仅解析缓存目录（含建目录），不做任何扫描/淘汰维护。
  ///
  /// `completeFileFor` 等「只想命中已有缓存文件」的路径用它：启动秒播
  /// 关键路径避免每次构建源都全量 `evictIfNeeded` 拖慢首音；扫描/淘汰
  /// 推迟到首次真实下载/写入（`sourceForSong` 走 [_ensureDir]）之前。
  Future<Directory> _resolveDir() async {
    final existing = _dir;
    if (existing != null) return existing;
    final inFlight = _initFuture;
    if (inFlight != null) {
      await inFlight;
      return _dir!;
    }
    final future = () async {
      final temp = await getTemporaryDirectory();
      final dir = Directory(p.join(temp.path, dirName));
      if (!await dir.exists()) await dir.create(recursive: true);
      _dir = dir;
      // 迁移到系统缓存目录后，清理旧版 app-support 目录中的缓存。
      // 仅首次运行执行一次（标记去重），避免每次启动都删除文件。
      unawaited(cleanupLegacyDirOnce());
    }();
    _initFuture = future;
    await future;
    return _dir!;
  }

  /// 测试用：注入缓存目录，跳过 getApplicationSupportDirectory 插件调用
  @visibleForTesting
  Future<void> setDirectoryForTest(Directory dir, {Directory? retained}) async {
    if (!await dir.exists()) await dir.create(recursive: true);
    _dir = dir;
    _initFuture = Future<void>.value();
    _staleCleanup = null;
    _retainedDir = retained;
    _retainedInit = Future.value(retained);
  }

  @visibleForTesting
  void resetForTest() {
    _sources.clear();
    _formatExtensions.clear();
    _scheduledDownloadIds.clear();
    _pendingDownloads.clear();
    _activeDownloads = 0;
    _dir = null;
    _initFuture = null;
    _staleCleanup = null;
    _retainedInit = null;
    _retainedDir = null;
    _retentionMigration = null;
    _temporaryPlaybackPaths.clear();
    _transcodeDownloads.clear();
    currentSongId = null;
  }

  /// 净化 songId 为合法文件名片段（缓存文件名主体，反向解析也靠它）
  static String safeCacheName(String songId) {
    final cleaned = songId.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    return cleaned.isEmpty ? 'song' : cleaned;
  }

  /// 缓存文件后缀：随歌曲实际格式（避免 ExoPlayer/mpv 按 `.mp3` 扩展名
  /// 误判 FLAC/DSF 内容为 MP3 而无法识别）。
  ///
  /// 优先读歌曲自带的 `format`；为空时查会话内已解析缓存；仍为空则按
  /// MIME 映射；最终兜底 [defaultExtension]。
  Future<String> extensionForSong(SongEntity song) async {
    final cached = _formatExtensions[song.id];
    if (cached != null) return cached;

    var ext = _extensionForFormat(song.format);
    if (ext == null) {
      final fmt = await FeiNiuTranscodeService.instance.resolvedFormatFor(song);
      if (fmt != null && fmt.trim().isNotEmpty) {
        ext = _extensionForFormat(fmt);
      }
    }

    // 仍无法确认格式：按下载时记录的 Content-Type 回退映射（轻量，不出网）。
    final extFinal = ext ?? await _extensionFromMime(song.id);
    _formatExtensions[song.id] = extFinal;
    return extFinal;
  }

  /// 同步读缓存文件后缀（不解析格式/不出网；未知返回 null）。
  String? extensionForSongSync(SongEntity song) {
    final cached = _formatExtensions[song.id];
    if (cached != null) return cached;
    final ext =
        _extensionForFormat(song.format) ??
        _extensionForFormat(
          FeiNiuTranscodeService.instance.resolvedFormatForSync(song),
        );
    if (ext != null) _formatExtensions[song.id] = ext;
    return ext;
  }

  static String? _extensionForFormat(String? format) {
    final f = format?.trim().toLowerCase();
    if (f == null || f.isEmpty) return null;
    // 已知容器格式 → 对应扩展名；未知格式（如 "lossless"/"hires"）→ null
    const map = <String, String>{
      'mp3': 'mp3',
      'mpeg': 'mp3',
      'm4a': 'm4a',
      'aac': 'aac',
      'ogg': 'ogg',
      'oga': 'ogg',
      'opus': 'ogg',
      'flac': 'flac',
      'wav': 'wav',
      'dsf': 'dsf',
      'dff': 'dff',
      'dsd': 'dsf',
      'ape': 'ape',
      'wma': 'wma',
      'aiff': 'aiff',
      'aif': 'aiff',
      'dts': 'dts',
    };
    return map[f];
  }

  static String? _extensionForMime(String mime) {
    final m = mime.trim().toLowerCase();
    if (m.contains('flac')) return 'flac';
    if (m.contains('mp3') || m.contains('mpeg')) return 'mp3';
    if (m.contains('m4a') || m.contains('aac') || m.contains('mp4')) {
      return 'm4a';
    }
    if (m.contains('ogg')) return 'ogg';
    if (m.contains('wav') || m.contains('wave')) return 'wav';
    if (m.contains('dsd') || m.contains('dsf')) return 'dsf';
    if (m.contains('wma')) return 'wma';
    if (m.contains('ape')) return 'ape';
    return null;
  }

  Future<String> _extensionFromMime(String songId) async {
    try {
      final retained = await _resolveRetainedDir();
      final temporary = _dir;
      for (final path in [
        if (retained != null)
          p.join(retained.path, '${safeCacheName(songId)}.mp3.mime'),
        if (temporary != null) '${_cacheFileBaseFor(songId)}.mime',
      ]) {
        final mimeFile = File(path);
        if (await mimeFile.exists()) {
          final ext = _extensionForMime(await mimeFile.readAsString());
          if (ext != null) return ext;
        }
      }
    } catch (_) {}
    return defaultExtension;
  }

  /// 缓存文件主名（`${safeCacheName}.<ext>`）。
  File _cacheFileFor(String songId, String ext) {
    final base = _dir?.path ?? '';
    return File(p.join(base, '${safeCacheName(songId)}.$ext'));
  }

  /// 无后缀的基础路径（用于 .part/.mime 等旁路文件）。
  String _cacheFileBaseFor(String songId) {
    final base = _dir?.path ?? '';
    return p.join(base, '${safeCacheName(songId)}.mp3');
  }

  /// 完整缓存文件（存在则返回，供播放走 `AudioSource.file` 秒播）。
  ///
  /// 轻量路径：先解析目录（不扫描/不淘汰），直接查 `existsSync()`——
  /// 缓存命中是启动秒播的关键路径，避免每次构建源都全量 `evictIfNeeded`
  /// 拖慢首音。目录扫描/淘汰由 [_ensureDir] 在首次真实下载/写入前执行。
  ///
  /// [ext] 指定扩展名（默认按歌曲格式动态解析）；历史缓存为 `.mp3` 后缀
  /// 时自动兼容（新下载统一按实际格式后缀命名）。
  Future<File?> completeFileFor(
    String songId, {
    SongEntity? song,
    String? ext,
    bool forPlayback = false,
  }) async {
    if (!isEnabled) return null;
    final retained = await _resolveRetainedDir();
    Directory? temp;
    try {
      temp = await _resolveDir();
    } on FileSystemException catch (error) {
      _trace(songId, 'temporary-dir-failed errno=${error.osError?.errorCode}');
    }
    final resolved =
        ext ?? (song != null ? await extensionForSong(song) : defaultExtension);
    for (final dir in <Directory>[?retained, ?temp]) {
      for (final extension in [resolved, if (resolved != 'mp3') 'mp3']) {
        final file = File(
          p.join(dir.path, '${safeCacheName(songId)}.$extension'),
        );
        if (!file.existsSync()) continue;
        if (forPlayback && dir == temp) _temporaryPlaybackPaths.add(file.path);
        if (forPlayback && song != null) {
          unawaited(_saveCachedSongMetadata(song, origin: 'playback-hit'));
        }
        return file;
      }
    }
    return null;
  }

  Future<void> _saveCachedSongMetadata(
    SongEntity song, {
    required String origin,
  }) async {
    if (song.isCue || song.id.isEmpty) return;
    try {
      final inserted = await SongDao.instance.insertIfMissing(song);
      if (inserted) _trace(song.id, 'cache-metadata-inserted origin=$origin');
    } catch (error) {
      _trace(
        song.id,
        'cache-metadata-save-failed origin=$origin type=${error.runtimeType}',
      );
    }
  }

  /// 转码缓存文件基础名（`tc_<safeId>_<codec>.mp4`）。
  ///
  /// 与原始流缓存（`<safeId>.<ext>`）区分；带 codec，flac/mp3 转码是两个
  /// 不同文件，不会串。
  String _transcodeFileBase(String songId, String codec) {
    final base = _dir?.path ?? '';
    return p.join(base, 'tc_${safeCacheName(songId)}_$codec');
  }

  /// 转码完整缓存文件（存在则返回，供播放走 `AudioSource.file` 零流量秒播）。
  ///
  /// 与 [completeFileFor] 同为轻量路径：只解析目录、查 `existsSync()`，
  /// 不触发扫描/淘汰。未命中返回 null（播放器回退转码 HLS 在线）。
  Future<File?> transcodeCompleteFileFor(String songId, String codec) async {
    if (!isEnabled) return null;
    await _resolveDir();
    final file = File('${_transcodeFileBase(songId, codec)}.mp4');
    if (await file.exists()) return file;
    return null;
  }

  /// 后台把转码 HLS 流（m3u8 的 init.mp4 + 各 m4s 分片）下载拼接成单个
  /// 完整文件（fire-and-forget，不阻塞播放）。
  ///
  /// 首次播放转码 HLS 完成后调用；第二次起命中本地 [transcodeCompleteFileFor]
  /// 零流量。失败会清理本次的 `.part`，不影响播放。
  Future<void> cacheTranscodedSong(
    String songId,
    String codec,
    String hlsUrl,
  ) async {
    if (!isEnabled) return;
    File? partFile;
    String? ownedPath;
    RandomAccessFile? output;
    try {
      await _ensureDir();
      final finalFile = File('${_transcodeFileBase(songId, codec)}.mp4');
      if (finalFile.existsSync() || !_transcodeDownloads.add(finalFile.path)) {
        return;
      }
      ownedPath = finalFile.path;
      final api = FeiNiuApiClient.instance;
      final m3u8 = await api.fetchM3u8Text(hlsUrl);
      if (m3u8 == null) return;
      final segments = _parseTranscodeM3u8(m3u8, hlsUrl);
      if (segments.isEmpty) return;
      partFile = File('${finalFile.path}.part');
      output = await partFile.open(mode: FileMode.write);
      for (final uri in segments) {
        final bytes = await api.fetchBytes(uri);
        if (bytes == null || bytes.isEmpty) return;
        await output.writeFrom(bytes);
      }
      await output.close();
      output = null;
      await partFile.rename(finalFile.path);
      partFile = null;
      unawaited(evictIfNeeded());
    } catch (error) {
      debugPrint('[StreamCache] 转码缓存失败: ${error.runtimeType}');
    } finally {
      try {
        await output?.close();
      } catch (_) {}
      try {
        if (partFile != null && await partFile.exists()) {
          await partFile.delete();
        }
      } catch (_) {}
      if (ownedPath != null) _transcodeDownloads.remove(ownedPath);
    }
  }

  /// 解析转码 VOD m3u8 的分片顺序（init.mp4 + 各 media segment），并解析为
  /// 绝对地址（相对路径按 m3u8 所在目录拼接）。忽略字节范围（#EXT-X-BYTERANGE）
  /// 与变体列表（本服务端输出固定 fMP4 VOD）。
  static List<String> _parseTranscodeM3u8(String m3u8, String baseUrl) {
    final lines = m3u8.split('\n').map((l) => l.trim()).toList();
    final uris = <String>[];
    // init 段：#EXT-X-MAP:URI="..."
    final mapMatch = RegExp(r'#EXT-X-MAP:\s*URI="([^"]+)"').firstMatch(m3u8);
    if (mapMatch != null) uris.add(mapMatch.group(1)!);
    // media 段：每个 #EXTINF 之后的第一个非空、非注释行
    for (var i = 0; i < lines.length; i++) {
      if (!lines[i].startsWith('#EXTINF:')) continue;
      for (var j = i + 1; j < lines.length; j++) {
        final l = lines[j];
        if (l.isEmpty || l.startsWith('#')) continue;
        uris.add(l);
        break;
      }
    }
    final base = Uri.parse(baseUrl);
    return uris.map((u) {
      final uri = Uri.parse(u);
      return uri.hasScheme ? u : base.resolve(u).toString();
    }).toList();
  }

  /// 获取（或创建）某首歌的缓存源。播放器与预缓存器共享同一实例。
  Future<StreamAudioCacheSource> sourceForSong(SongEntity song) async {
    final existing = _sources[song.id];
    if (existing != null) return existing;

    await _ensureDir();
    final ext = await extensionForSong(song);
    // 网盘音乐可能被服务器 302 反向代理到 CDN/内网地址：先预解析最终 URL
    // （同源保留 Cookie / 跨主机剥离）。缓存下载器用 dart:io HttpClient，
    // SDK shouldCopyHeaderOnRedirect 仅同 scheme+port 复制 Cookie，跨主机
    // 跟随 302 会丢 music-token → 401 → 播放转圈；用解析后的最终 URL 下载
    // 绕开重定向差异。失败时 resolveStreamUrl 静默回退原始 URL，行为不变。
    final resolved = await FeiNiuApiClient.instance.resolveStreamUrl(
      FeiNiuApiClient.instance.streamUrl(song.id),
    );
    // await 期间播放器和预缓存可能同时解析了同一首歌，只发布一个写入者。
    final shared = _sources[song.id];
    if (shared != null) return shared;
    final source = StreamAudioCacheSource(
      songId: song.id,
      uri: Uri.parse(resolved.url),
      headers: resolved.headers,
      cacheFile: _cacheFileFor(song.id, ext),
      publish: _publishOriginal,
    );
    _sources[song.id] = source;
    // 下载完成（无论成败）后移出注册表并尝试淘汰
    unawaited(
      source.downloadDone.then((_) {
        _onSourceFinished(song.id);
        final storage = source.cacheFile.parent.path == _retainedDir?.path
            ? 'retained'
            : 'temporary';
        _trace(song.id, 'cache-published storage=$storage');
        unawaited(_saveCachedSongMetadata(song, origin: 'download'));
        // downloadDone succeeds only after the .part file is renamed.
        _cachedFilesRevision.value++;
      }, onError: (_) => _onSourceFinished(song.id)),
    );
    return source;
  }

  void _onSourceFinished(String songId) {
    _sources.remove(songId);
    unawaited(evictIfNeeded());
  }

  /// 删除某首歌的临时缓存，用于播放出错后的强制刷新。
  Future<void> invalidate(String songId) async {
    _trace(songId, 'invalidate');
    await _ensureDir();
    _sources.remove(songId);
    final base = _cacheFileBaseFor(songId);
    final candidates = <File>[
      File(base),
      File('$base.part'),
      File('$base.mime'),
    ];
    // 历史/其它后缀的完整文件也一并清除
    for (final ext in [
      'mp3',
      'flac',
      'm4a',
      'ogg',
      'wav',
      'dsf',
      'dff',
      'ape',
      'wma',
      'aiff',
      'dts',
    ]) {
      final f = File(_cacheFileFor(songId, ext).path);
      if (!candidates.contains(f)) candidates.add(f);
    }
    // 转码缓存（tc_<id>_<codec>.mp4 及其 .part）也一并清除
    candidates.addAll(await _transcodeFilesFor(songId));
    for (final f in candidates) {
      try {
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  }

  /// 某首歌的全部转码缓存文件（`tc_<safeId>_<codec>.mp4` / `.part` / 各 codec）。
  Future<List<File>> _transcodeFilesFor(String songId) async {
    final files = <File>[];
    try {
      await _resolveDir();
      final dir = _dir!;
      final prefix = 'tc_${safeCacheName(songId)}_';
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (name.startsWith(prefix)) files.add(entity);
      }
    } catch (_) {}
    return files;
  }

  /// 预缓存一首歌（fire-and-forget 后台下载）。
  /// 不触播放器、不调 reportTrackPlay —— 播放上报只在歌曲成为 current 时触发。
  /// 受 [AppCacheSettings.precacheNextSong] 开关控制（用于"缓存下一首"链）。
  void precacheSong(SongEntity song) {
    if (!isEnabled || !AppCacheSettings.precacheNextSong.value) return;
    _trace(song.id, 'cache-request origin=next format=${song.format}');
    unawaited(_precacheSongAsync(song));
  }

  /// 缓存当前播放的 media_kit 原始流（fire-and-forget 后台下载）。
  ///
  /// 与 [precacheSong] 的区别：**不受 `precacheNextSong` 开关控制**。media_kit
  /// 直连 `/track/stream` 播原始流本身不留缓存，必须显式下载到本地，下次播
  /// 同一首命中 `Media(file)` 秒播。该方法是 media_kit 播放的基础缓存，不依赖
  /// 用户是否开启"缓存下一首"。仅受全局缓存开关 [isEnabled] 控制。
  void cacheSong(SongEntity song) {
    if (!isEnabled) {
      _trace(song.id, 'cache-skip origin=current reason=disabled');
      return;
    }
    _trace(song.id, 'cache-request origin=current format=${song.format}');
    unawaited(_precacheSongAsync(song));
  }

  /// 后台下载并发上限：media_kit 每首歌都会触发整首下载，慢网/中继下同时
  /// 下载多首会打开大量 HTTP 连接 + 文件句柄，叠加 mpv/封面后逼近 macOS
  /// 单进程 FD 上限（ulimit -n=256）→ EMFILE「Too many open files」。
  /// 超出的下载排入队列串行执行，不阻塞播放、不丢任务。
  static const int _maxConcurrentDownloads = 2;
  int _activeDownloads = 0;
  final List<Future<void> Function()> _pendingDownloads = [];
  final Set<String> _scheduledDownloadIds = {};

  Future<void> _precacheSongAsync(SongEntity song) {
    return _scheduleDownload(song.id, () async {
      try {
        if (await completeFileFor(song.id, song: song) != null) {
          _trace(song.id, 'cache-hit existing-file');
          await _saveCachedSongMetadata(song, origin: 'background-hit');
          return;
        }
        final source = await sourceForSong(song);
        if (source.isComplete) {
          _trace(song.id, 'cache-hit existing-file');
          await _saveCachedSongMetadata(song, origin: 'background-hit');
          return;
        }
        await source.precache();
      } catch (error) {
        // 不输出请求 URL 或认证信息，不影响播放。
        final code = error is FileSystemException
            ? error.osError?.errorCode
            : null;
        _trace(
          song.id,
          'cache-task-failed error=${error.runtimeType} errno=$code',
        );
      }
    });
  }

  Future<void> _scheduleDownload(
    String songId,
    Future<void> Function() download,
  ) async {
    // 活跃或已排队的相同曲目只保留一个任务。GUID 在当前飞牛音乐库内唯一；
    // 这也避免播放队列重载时重复闭包长期堆积。
    if (!_scheduledDownloadIds.add(songId)) {
      _trace(songId, 'queue-dedup');
      return;
    }

    final done = Completer<void>();
    Future<void> run() async {
      _activeDownloads++;
      _trace(
        songId,
        'queue-start active=$_activeDownloads pending=${_pendingDownloads.length}',
      );
      try {
        await download();
        done.complete();
      } catch (error, stackTrace) {
        done.completeError(error, stackTrace);
      } finally {
        _activeDownloads--;
        _scheduledDownloadIds.remove(songId);
        _drainPendingDownloads();
      }
    }

    if (_activeDownloads < _maxConcurrentDownloads) {
      unawaited(run());
    } else {
      _pendingDownloads.add(run);
      _trace(
        songId,
        'queue-wait active=$_activeDownloads pending=${_pendingDownloads.length}',
      );
    }
    await done.future;
  }

  @visibleForTesting
  Future<void> scheduleDownloadForTest(
    String songId,
    Future<void> Function() download,
  ) => _scheduleDownload(songId, download);

  void _drainPendingDownloads() {
    while (_activeDownloads < _maxConcurrentDownloads &&
        _pendingDownloads.isNotEmpty) {
      unawaited(_pendingDownloads.removeAt(0)());
    }
  }

  /// 链式预缓存的等待节点：等待某首歌缓存下载完成。
  /// 已完整 → 立即返回；有在途下载 → join；无下载 → 返回（链不启动）。
  Future<void> waitForComplete(String songId, {SongEntity? song}) async {
    if (!isEnabled) return;
    if (await completeFileFor(songId, song: song) != null) return;
    final source = _sources[songId];
    if (source == null) return;
    try {
      await source.precache();
    } catch (_) {
      // 下载失败不阻断链
    }
  }

  /// 上限淘汰：总量超限时删最旧完整文件直到 ≤ 上限。
  Future<void> evictIfNeeded({Set<String>? protectedSongIds}) async {
    if (!isEnabled) return;
    final dir = _dir;
    // 目录未初始化（从未下载过）无需扫描/淘汰
    if (dir == null) return;

    final limitBytes = AppCacheSettings.cacheLimitMb.value * 1024 * 1024;

    final protected = <String>{
      if (currentSongId != null) safeCacheName(currentSongId!),
      for (final id in _sources.keys) safeCacheName(id),
      for (final id in protectedSongIds ?? const <String>{}) safeCacheName(id),
    };

    // 非完整缓存（.part/.mime 旁路文件）不参与上限统计
    final entries = <File>[];
    int total = 0;
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (name.endsWith('.part') || name.endsWith('.mime')) continue;
        if (AppCacheSettings.retainCachedSongs.value &&
            _isOriginalCache(name)) {
          continue;
        }
        try {
          total += await entity.length();
        } catch (_) {
          continue;
        }
        final stem = _stemFromCacheName(name); // 去扩展名
        if (protected.contains(stem)) continue;
        entries.add(entity);
      }
    } catch (_) {}

    if (total <= limitBytes) return;

    entries.sort((a, b) {
      int compare(a, b) {
        try {
          return a.statSync().modified.compareTo(b.statSync().modified);
        } catch (_) {
          return 0;
        }
      }

      return compare(a, b);
    });

    var removedCompleteFile = false;
    for (final file in entries) {
      if (total <= limitBytes) break;
      if (AppCacheSettings.retainCachedSongs.value &&
          _isOriginalCache(p.basename(file.path))) {
        continue;
      }
      final stem = _stemFromCacheName(p.basename(file.path));
      try {
        final bytes = await file.length();
        total -= bytes;
        await file.delete();
        _temporaryPlaybackPaths.remove(file.path);
        if (!p.basename(file.path).startsWith('tc_')) {
          removedCompleteFile = true;
        }
        _trace(stem, 'cache-evicted reason=quota bytes=$bytes');
        // 顺带删除 .mime 旁路文件
        final mime = File('${file.path}.mime');
        if (await mime.exists()) await mime.delete();
        _sources.removeWhere((id, _) => safeCacheName(id) == stem);
      } catch (_) {
        // Windows 打开中的文件删除会失败，静默跳过
      }
    }
    if (removedCompleteFile) _cachedFilesRevision.value++;
  }

  /// 从缓存文件名剥离扩展名，得到 songId 净化名（`<name>.mp3`/`<name>.flac`…）。
  /// 兼容未知后缀（截掉最后一个 `.` 之后部分）。
  static String _stemFromCacheName(String name) {
    final dot = name.lastIndexOf('.');
    return dot > 0 ? name.substring(0, dot) : name;
  }

  void _onLimitChanged() {
    unawaited(evictIfNeeded());
  }

  /// 首次写入前清理上次运行遗留的临时文件和无音频的类型记录。
  Future<void> _cleanupStaleFiles(Directory dir) async {
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final path = entity.path;
        try {
          if (path.endsWith('.part') ||
              (path.endsWith('.mime') &&
                  !await File(p.withoutExtension(path)).exists())) {
            await entity.delete();
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// 一次性清理旧版缓存目录（`getApplicationSupportDirectory()/stream_cache`）。
  ///
  /// 缓存目录已迁移到系统缓存目录（见 [_resolveDir]），旧目录内的文件已无人消费。
  /// 仅首次运行执行一次：删除成功后写入 [_prefsLegacyCleanupDone] 标记，下次启动
  /// 不再重复扫描/删除；若删除失败（目录被占用等）不写标记，下次启动重试。
  /// 目录不存在也照常写标记。任何失败均静默忽略，不阻塞启动。
  ///
  /// [legacyDir] 测试用：传入临时目录模拟旧版缓存目录，跳过插件调用。
  Future<void> cleanupLegacyDirOnce({Directory? legacyDir}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_prefsLegacyCleanupDone) ?? false) return;
      Directory? legacy;
      if (legacyDir != null) {
        legacy = legacyDir;
      } else {
        final support = await getApplicationSupportDirectory();
        legacy = Directory(p.join(support.path, legacyDirName));
      }
      var deleted = false;
      if (await legacy.exists()) {
        await legacy.delete(recursive: true);
        deleted = true;
      }
      // 目录不存在也算清理完成；删除失败会抛异常落到 catch，不写标记。
      await prefs.setBool(_prefsLegacyCleanupDone, true);
      if (deleted && kDebugMode) {
        debugPrint('[StreamCache] 已清理旧版缓存目录: ${legacy.path}');
      }
    } catch (_) {
      // 清理失败静默忽略：不写标记，下次启动重试（不影响缓存正常使用）
    }
  }

  /// 缓存总大小（字节）
  Future<int> totalSize() async {
    try {
      await _ensureDir();
      int total = 0;
      await for (final f in _dir!.list(recursive: true, followLinks: false)) {
        if (f is File) total += await f.length();
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  Future<int> retainedSize() async {
    final dir = await _resolveRetainedDir();
    if (dir == null) return 0;
    var total = 0;
    try {
      if (!await dir.exists()) return 0;
      await for (final file in dir.list(followLinks: false)) {
        if (file is File && _isOriginalCache(p.basename(file.path))) {
          total += (await file.stat()).size;
        }
      }
    } on FileSystemException catch (error) {
      _trace('retained', 'size-failed errno=${error.osError?.errorCode}');
    }
    return total;
  }

  /// 已完整落盘的原始流缓存清单（按缓存时间倒序）。
  ///
  /// 只统计能本地播放的原始流文件（`<safeId>.<ext>`）：`.part`/`.mime` 旁路
  /// 文件与转码 HLS 拼接缓存（`tc_*`）不算，前者不完整、后者不一定被当前
  /// 引擎命中。
  ///
  /// 只解析目录（[_resolveDir]），**不**做在途清理与上限淘汰：打开缓存列表
  /// 不应影响正在进行的下载。
  Future<List<CachedAudioFile>> cachedFiles() async {
    final logs = DebugLogService.instance;
    if (!isEnabled) {
      logs.add('[AudioCache] disk-scan skipped reason=disabled');
      return const [];
    }
    final dirs = <Directory>[];
    await migrateRetainedSongs();
    final retained = await _resolveRetainedDir();
    if (retained != null) dirs.add(retained);
    try {
      dirs.add(await _resolveDir());
    } catch (error) {
      logs.add(
        '[AudioCache] disk-scan resolve-failed error=${error.runtimeType}',
      );
    }
    final files = <CachedAudioFile>[];
    final seen = <String>{};
    var parts = 0;
    var transcodes = 0;
    var statFailures = 0;
    for (final dir in dirs) {
      try {
        if (!await dir.exists()) continue;
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is! File) continue;
          final name = p.basename(entity.path);
          if (name.endsWith('.part')) {
            parts++;
            continue;
          }
          if (name.endsWith('.mime')) continue;
          if (name.startsWith('tc_')) {
            transcodes++;
            continue;
          }
          if (!_isOriginalCache(name) || seen.contains(name)) continue;
          final dot = name.lastIndexOf('.');
          try {
            final stat = await entity.stat();
            if (stat.type != FileSystemEntityType.file || stat.size == 0) {
              continue;
            }
            seen.add(name);
            files.add(
              CachedAudioFile(
                songId: name.substring(0, dot),
                extension: name.substring(dot + 1).toLowerCase(),
                file: entity,
                sizeBytes: stat.size,
                cachedAt: stat.modified,
              ),
            );
          } catch (_) {
            statFailures++;
          }
        }
      } catch (error) {
        logs.add('[AudioCache] disk-scan failed error=${error.runtimeType}');
      }
    }
    logs.add(
      '[AudioCache] disk-scan complete=${files.length} parts=$parts '
      'transcodes=$transcodes statFailures=$statFailures',
    );
    files.sort((a, b) => b.cachedAt.compareTo(a.cachedAt));
    return files;
  }

  /// 删除一份原始流缓存（连同它的 `.mime`/`.part` 旁路文件）。
  /// 转码缓存不动，由 [invalidate] 负责整套清理。
  Future<void> deleteCachedFile(CachedAudioFile entry) async {
    await _retentionMigration;
    final name = p.basename(entry.file.path);
    final paths = <String>{entry.file.path};
    final retained = await _resolveRetainedDir();
    if (retained != null) paths.add(p.join(retained.path, name));
    try {
      paths.add(p.join((await _resolveDir()).path, name));
    } catch (_) {}
    for (final path in paths) {
      _temporaryPlaybackPaths.remove(path);
      for (final suffix in ['', '.mime', '.part', '.migration.part']) {
        try {
          final file = File('$path$suffix');
          if (await file.exists()) await file.delete();
        } catch (_) {}
      }
    }
    _formatExtensions.remove(entry.songId);
  }

  /// 清空临时音频缓存，不删除持久化保留的歌曲。
  Future<void> clearTemporary() async {
    try {
      await migrateRetainedSongs();
      final dir = await _resolveDir();
      if (!await dir.exists()) return;
      final activeNames = _sources.keys.map(safeCacheName).toSet();
      await for (final entity in dir.list(followLinks: false)) {
        final name = p.basename(entity.path);
        final audioName = name.endsWith('.part') || name.endsWith('.mime')
            ? p.withoutExtension(name)
            : name;
        if (_transcodeDownloads.contains(p.join(dir.path, audioName)) ||
            activeNames.contains(_stemFromCacheName(audioName))) {
          continue;
        }
        try {
          await entity.delete(recursive: true);
          _temporaryPlaybackPaths.remove(entity.path);
        } catch (_) {}
      }
    } catch (_) {}
    _cachedFilesRevision.value++;
  }
}

/// 一份已完整落盘的原始流缓存文件。
///
/// [songId] 为文件名主体（`safeCacheName(song.id)`），GUID 歌单 id 与文件名一致，
/// 可直接拿去做 songId 匹配。
class CachedAudioFile {
  const CachedAudioFile({
    required this.songId,
    required this.extension,
    required this.file,
    required this.sizeBytes,
    required this.cachedAt,
  });

  /// 歌曲 id（文件名净化后的形式）
  final String songId;

  /// 缓存文件真实后缀（mp3/flac/m4a…），可用于固定播放时的格式解析
  final String extension;

  final File file;

  /// 文件字节数
  final int sizeBytes;

  /// 缓存落地时间（文件 mtime = 下载完成时间）
  final DateTime cachedAt;
}
