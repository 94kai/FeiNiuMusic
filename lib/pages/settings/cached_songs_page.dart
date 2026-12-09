import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/services/audio/stream_cache_service.dart';
import '../../app/services/db/dao/song_dao.dart';
import '../../app/services/debug_log_service.dart';
import '../../app/services/player_service.dart';
import '../../app/state/song_state.dart';
import '../../components/index.dart';

/// 缓存文件大小展示（与缓存设置页口径一致）。
String _formatSize(int bytes) {
  if (bytes <= 0) return '0 B';
  const suffixes = ['B', 'KB', 'MB', 'GB', 'TB'];
  var i = 0;
  double size = bytes.toDouble();
  while (size >= 1024 && i < suffixes.length - 1) {
    size /= 1024;
    i++;
  }
  return '${size.toStringAsFixed(size >= 100 ? 0 : 1)} ${suffixes[i]}';
}

String _formatCachedAt(DateTime cachedAt) {
  final local = cachedAt.toLocal();
  String twoDigits(int value) => value.toString().padLeft(2, '0');
  return '${local.year}-${twoDigits(local.month)}-${twoDigits(local.day)} '
      '${twoDigits(local.hour)}:${twoDigits(local.minute)}';
}

/// 一条「已缓存歌曲」记录：本地文件 + 对应歌曲信息。
class _CachedSongEntry {
  const _CachedSongEntry({required this.song, required this.cached});

  /// 播放用的歌曲实体：`format` 已按缓存文件真实后缀固定，离线时不再依赖
  /// `/track/metadata` 解析格式，保证 `completeFileFor` 必定命中这份文件。
  final SongEntity song;

  final CachedAudioFile cached;

  String get path => cached.file.path;

  int get sizeBytes => cached.sizeBytes;

  String get extension => cached.extension;
}

/// 已缓存歌曲列表：本地已完整落盘的歌曲，可直接离线播放。
class CachedSongsPage extends StatefulWidget {
  const CachedSongsPage({super.key});

  @override
  State<CachedSongsPage> createState() => _CachedSongsPageState();
}

class _CachedSongsPageState extends State<CachedSongsPage> {
  static const _refreshDelay = Duration(milliseconds: 100);

  final PlayerService _player = PlayerService.instance;
  final _cache = StreamCacheService.instance;
  final _songDao = SongDao.instance;

  bool _loading = true;
  bool _refreshing = false;
  bool _refreshPending = false;
  Timer? _refreshTimer;
  List<_CachedSongEntry> _entries = const [];
  Map<String, int> _playCounts = const {};
  int _totalBytes = 0;
  bool _selecting = false;
  bool _deleting = false;
  // The same song can have more than one cached file.
  final Set<String> _selectedPaths = {};

  @override
  void initState() {
    super.initState();
    _cache.cachedFilesChanges.addListener(_queueRefresh);
    _songDao.changes.addListener(_queueRefresh);
    unawaited(_load());
  }

  @override
  void dispose() {
    _cache.cachedFilesChanges.removeListener(_queueRefresh);
    _songDao.changes.removeListener(_queueRefresh);
    _refreshTimer?.cancel();
    super.dispose();
  }

  void _queueRefresh() {
    _refreshTimer ??= Timer(_refreshDelay, () {
      _refreshTimer = null;
      unawaited(_load());
    });
  }

  Future<void> _load() async {
    if (_refreshing) {
      _refreshPending = true;
      return;
    }
    _refreshing = true;
    try {
      await _scan();
    } finally {
      _refreshing = false;
      if (mounted && _refreshPending) {
        _refreshPending = false;
        _queueRefresh();
      }
    }
  }

  Future<Map<String, SongEntity>> _loadMetadata(
    List<CachedAudioFile> files,
  ) async {
    final stems = files.map((file) => file.songId).toSet();
    final songs = await _songDao.fetchByIds(stems.toList());
    final byId = {for (final song in songs) song.id: song};

    // GUIDs match directly. Only these misses can also be produced by
    // safeCacheName replacing an unsafe character or an empty ID.
    final legacyStems = stems.where((stem) {
      return !byId.containsKey(stem) && (stem.contains('_') || stem == 'song');
    }).toSet();
    if (legacyStems.isNotEmpty) {
      try {
        for (final song in await _songDao.fetchAll()) {
          final stem = StreamCacheService.safeCacheName(song.id);
          if (legacyStems.contains(stem)) byId[stem] = song;
        }
      } catch (error) {
        DebugLogService.instance.add(
          '[AudioCache] cached-songs legacy metadata query failed '
          'type=${error.runtimeType}',
        );
      }
    }
    return byId;
  }

  Future<void> _scan() async {
    final logs = DebugLogService.instance;
    final unmatchedIds = logs.enabled.value ? <String>[] : null;
    List<CachedAudioFile> files;
    try {
      files = await _cache.cachedFiles();
    } catch (error) {
      DebugLogService.instance.add(
        '[AudioCache] cached-songs scan failed type=${error.runtimeType}',
      );
      files = const [];
    }
    Map<String, SongEntity> bySafeId = const {};
    try {
      bySafeId = await _loadMetadata(files);
    } catch (error) {
      DebugLogService.instance.add(
        '[AudioCache] cached-songs metadata query failed '
        'type=${error.runtimeType}',
      );
    }

    final entries = <_CachedSongEntry>[];
    var total = 0;
    var unmatched = 0;
    var cue = 0;
    for (final file in files) {
      final song = bySafeId[file.songId];
      // 曲库已无这首歌（换账号/被删除）时无法播放，不展示。
      if (song == null) {
        unmatched++;
        if (unmatchedIds != null &&
            unmatchedIds.length < 8 &&
            _diagnosticGuid.hasMatch(file.songId)) {
          unmatchedIds.add(file.songId);
        }
        continue;
      }
      if (song.isCue) {
        cue++;
        continue;
      }
      total += file.sizeBytes;
      entries.add(
        _CachedSongEntry(
          song: song.copyWith(format: file.extension),
          cached: file,
        ),
      );
    }

    if (!mounted) return;
    final songIds = entries.map((entry) => entry.song.id).toSet();
    final paths = entries.map((entry) => entry.path).toSet();
    setState(() {
      _entries = entries;
      _totalBytes = total;
      _loading = false;
      _playCounts = {
        for (final count in _playCounts.entries)
          if (songIds.contains(count.key)) count.key: count.value,
      };
      _selectedPaths.removeWhere((path) => !paths.contains(path));
      if (entries.isEmpty) _selecting = false;
    });
    // The list stays usable even if the optional stats query is slow or fails.
    unawaited(_loadPlayCounts(entries, songIds.toList()));
    logs.add(
      '[AudioCache] cached-songs scanned=${files.length} '
      'metadata=${bySafeId.length} unmatched=$unmatched cue=$cue '
      'displayed=${entries.length}'
      '${unmatchedIds?.isNotEmpty == true ? ' unmatchedIds=${unmatchedIds!.join(',')}' : ''}',
    );
  }

  static final _diagnosticGuid = RegExp(
    r'^(?:[0-9a-fA-F]{32}|[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})$',
  );

  Future<void> _loadPlayCounts(
    List<_CachedSongEntry> entries,
    List<String> songIds,
  ) async {
    if (songIds.isEmpty) return;
    try {
      final counts = await _songDao.fetchPlayCountsByIds(songIds);
      if (!mounted || !identical(entries, _entries)) return;
      setState(() => _playCounts = counts);
    } catch (error) {
      DebugLogService.instance.add(
        '[AudioCache] cached-songs play-count query failed '
        'type=${error.runtimeType}',
      );
    }
  }

  void _play(int index) {
    if (_entries.isEmpty || _selecting || _deleting) return;
    _player.playQueue(_entries.map((e) => e.song).toList(), index);
  }

  void _setSelecting(bool selecting) {
    if (_deleting || (selecting && _entries.isEmpty)) return;
    setState(() {
      _selecting = selecting;
      _selectedPaths.clear();
    });
  }

  void _toggleSelection(String path) {
    if (_deleting) return;
    setState(() {
      if (!_selectedPaths.remove(path)) _selectedPaths.add(path);
    });
  }

  void _toggleSelectAll() {
    if (_deleting) return;
    final allSelected = _selectedPaths.length == _entries.length;
    setState(() {
      _selectedPaths.clear();
      if (!allSelected) _selectedPaths.addAll(_entries.map((e) => e.path));
    });
  }

  Future<void> _deleteEntries(
    List<_CachedSongEntry> entries, {
    bool batch = false,
  }) async {
    if (entries.isEmpty || _deleting) return;
    final target = batch
        ? '选中的 ${entries.length} 项'
        : '《${entries.single.song.title}》的';
    final confirmed = await AppDialog.showConfirm(
      context,
      title: '删除本地缓存',
      content: '确定删除$target缓存文件吗？之后播放需要重新下载。',
      isDestructive: true,
    );
    if (confirmed != true || !mounted) return;
    setState(() => _deleting = true);
    var failed = 0;
    for (final entry in entries) {
      try {
        await _cache.deleteCachedFile(entry.cached);
        if (await entry.cached.file.exists()) failed++;
      } catch (error) {
        failed++;
        DebugLogService.instance.add(
          '[AudioCache] cached-songs delete failed type=${error.runtimeType}',
        );
      }
    }
    if (!mounted) return;
    await _load();
    if (!mounted) return;
    setState(() {
      _deleting = false;
      _selecting = false;
      _selectedPaths.clear();
    });
    final deleted = entries.length - failed;
    AppToast.show(
      context,
      failed == 0
          ? (batch ? '已删除 $deleted 项缓存' : '已删除缓存')
          : '已删除 $deleted 项缓存，$failed 项失败',
      type: failed == 0 ? ToastType.success : ToastType.error,
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return PopScope(
      canPop: !_selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _selecting) _setSelecting(false);
      },
      child: AppPageScaffold(
        appBar: AppTopBar(
          title: _selecting ? '已选 ${_selectedPaths.length} 项' : '已缓存歌曲',
          backgroundColor: Colors.transparent,
          leading: _selecting
              ? IconButton(
                  tooltip: '退出多选',
                  icon: const Icon(Icons.close),
                  onPressed: _deleting ? null : () => _setSelecting(false),
                )
              : null,
          actions: [
            if (!_selecting && _entries.isNotEmpty)
              IconButton(
                tooltip: '批量删除',
                icon: const Icon(Icons.checklist_rounded),
                onPressed: _deleting ? null : () => _setSelecting(true),
              ),
          ],
        ),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : _entries.isEmpty
            ? _buildEmpty(scheme)
            : Column(
                children: [
                  if (_selecting)
                    _buildSelectionHeader()
                  else
                    _buildHeader(scheme),
                  Expanded(child: _buildList()),
                ],
              ),
      ),
    );
  }

  Widget _buildSelectionHeader() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        runAlignment: WrapAlignment.center,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 16,
        children: [
          TextButton(
            onPressed: _deleting ? null : _toggleSelectAll,
            child: Text(
              _selectedPaths.length == _entries.length ? '取消全选' : '全选',
            ),
          ),
          TextButton.icon(
            onPressed: _deleting || _selectedPaths.isEmpty
                ? null
                : () => _deleteEntries(
                    _entries
                        .where((entry) => _selectedPaths.contains(entry.path))
                        .toList(),
                    batch: true,
                  ),
            icon: const Icon(Icons.delete_outline_rounded),
            label: Text(_deleting ? '正在删除…' : '删除所选'),
          ),
        ],
      ),
    );
  }

  Widget _buildHeader(ColorScheme scheme) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
      child: Row(
        children: [
          Icon(Icons.offline_pin_outlined, size: 18, color: scheme.primary),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '共 ${_entries.length} 首 · ${_formatSize(_totalBytes)}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 13),
            ),
          ),
          TextButton.icon(
            onPressed: _deleting ? null : () => _play(0),
            icon: const Icon(Icons.play_arrow_rounded, size: 20),
            label: const Text('播放全部'),
          ),
        ],
      ),
    );
  }

  Widget _buildList() {
    final bottomPadding = AppPageScaffold.scrollableBottomPadding(
      context,
      showMiniPlayer: true,
    );
    return AnimatedBuilder(
      animation: Listenable.merge([_player.currentSong, _player.isPlaying]),
      builder: (context, _) {
        final currentId = _player.currentSong.value?.id;
        return ListView.builder(
          padding: EdgeInsets.fromLTRB(16, 0, 16, bottomPadding),
          itemCount: _entries.length,
          itemBuilder: (context, index) {
            final entry = _entries[index];
            final isCurrent = currentId == entry.song.id;
            return _CachedSongTile(
              key: ValueKey(entry.path),
              entry: entry,
              playCount: _playCounts[entry.song.id],
              isCurrent: isCurrent,
              isPlaying: isCurrent && _player.isPlaying.value,
              isSelecting: _selecting,
              isSelected: _selectedPaths.contains(entry.path),
              onTap: _deleting
                  ? null
                  : _selecting
                  ? () => _toggleSelection(entry.path)
                  : () => _play(index),
              onDelete: _deleting ? null : () => _deleteEntries([entry]),
            );
          },
        );
      },
    );
  }

  Widget _buildEmpty(ColorScheme scheme) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.download_for_offline_outlined,
              size: 64,
              color: scheme.onSurfaceVariant,
            ),
            const SizedBox(height: 16),
            Text('还没有缓存的歌曲', style: Theme.of(context).textTheme.bodyLarge),
            const SizedBox(height: 8),
            Text(
              '播放歌曲时会自动缓存到本地，可在网络不好时到这里离线播放',
              textAlign: TextAlign.center,
              style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }
}

class _CachedSongTile extends StatelessWidget {
  const _CachedSongTile({
    super.key,
    required this.entry,
    required this.playCount,
    required this.isCurrent,
    required this.isPlaying,
    required this.isSelecting,
    required this.isSelected,
    required this.onTap,
    required this.onDelete,
  });

  final _CachedSongEntry entry;
  final int? playCount;
  final bool isCurrent;
  final bool isPlaying;
  final bool isSelecting;
  final bool isSelected;
  final VoidCallback? onTap;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final song = entry.song;
    final detailStyle = TextStyle(fontSize: 10, color: scheme.onSurfaceVariant);
    return InkWell(
      onTap: onTap,
      onLongPress: isSelecting ? null : onDelete,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            ArtworkWidget(song: song, size: 48, borderRadius: 8),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    song.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: isCurrent ? scheme.primary : scheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    song.artistDisplayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 2),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: AlignmentDirectional.centerStart,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '${entry.extension.toUpperCase()} · '
                          '${_formatSize(entry.sizeBytes)}',
                          style: detailStyle,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          _formatCachedAt(entry.cached.cachedAt),
                          style: detailStyle,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          playCount == null ? '次数未知' : '$playCount 次',
                          style: detailStyle,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            if (isPlaying) ...[
              const SizedBox(width: 6),
              PlayingBars(color: scheme.primary, animating: true),
            ],
            const SizedBox(width: 2),
            if (isSelecting)
              Checkbox(
                value: isSelected,
                onChanged: onTap == null ? null : (_) => onTap!(),
              )
            else
              IconButton(
                tooltip: '删除缓存',
                iconSize: 20,
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints.tightFor(
                  width: 36,
                  height: 36,
                ),
                padding: EdgeInsets.zero,
                color: scheme.onSurfaceVariant,
                onPressed: onDelete,
                icon: const Icon(Icons.delete_outline_rounded),
              ),
          ],
        ),
      ),
    );
  }
}
