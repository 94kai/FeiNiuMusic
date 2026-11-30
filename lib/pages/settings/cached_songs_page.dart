import 'package:flutter/material.dart';

import '../../app/services/audio/stream_cache_service.dart';
import '../../app/services/db/dao/song_dao.dart';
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

/// 一条「已缓存歌曲」记录：本地文件 + 对应歌曲信息。
class _CachedSongEntry {
  const _CachedSongEntry({required this.song, required this.cached});

  /// 播放用的歌曲实体：`format` 已按缓存文件真实后缀固定，离线时不再依赖
  /// `/track/metadata` 解析格式，保证 `completeFileFor` 必定命中这份文件。
  final SongEntity song;

  final CachedAudioFile cached;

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
  static const double _itemExtent = 64;

  final PlayerService _player = PlayerService.instance;

  bool _loading = true;
  List<_CachedSongEntry> _entries = const [];
  int _totalBytes = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    List<CachedAudioFile> files;
    try {
      files = await StreamCacheService.instance.cachedFiles();
    } catch (_) {
      files = const [];
    }
    List<SongEntity> songs = const [];
    try {
      songs = await SongDao.instance.fetchAllCached();
    } catch (_) {}

    // 缓存文件名主体即 `safeCacheName(song.id)`，用它反查歌曲元数据。
    final bySafeId = <String, SongEntity>{
      for (final song in songs) StreamCacheService.safeCacheName(song.id): song,
    };

    final entries = <_CachedSongEntry>[];
    var total = 0;
    for (final file in files) {
      final song = bySafeId[file.songId];
      // 曲库已无这首歌（换账号/被删除）时无法播放，不展示。
      if (song == null || song.isCue) continue;
      total += file.sizeBytes;
      entries.add(
        _CachedSongEntry(
          song: song.copyWith(format: file.extension),
          cached: file,
        ),
      );
    }

    if (!mounted) return;
    setState(() {
      _entries = entries;
      _totalBytes = total;
      _loading = false;
    });
  }

  void _play(int index) {
    if (_entries.isEmpty) return;
    _player.playQueue(_entries.map((e) => e.song).toList(), index);
  }

  Future<void> _deleteEntry(_CachedSongEntry entry) async {
    final confirmed = await AppDialog.showConfirm(
      context,
      title: '删除本地缓存',
      content: '确定删除《${entry.song.title}》的缓存文件吗？之后播放需要重新下载。',
    );
    if (confirmed != true) return;
    await StreamCacheService.instance.deleteCachedFile(entry.cached);
    if (!mounted) return;
    AppToast.show(context, '已删除缓存');
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AppPageScaffold(
      appBar: const AppTopBar(
        title: '已缓存歌曲',
        backgroundColor: Colors.transparent,
        elevation: 0,
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _entries.isEmpty
          ? _buildEmpty(scheme)
          : Column(
              children: [
                _buildHeader(scheme),
                Expanded(child: _buildList()),
              ],
            ),
    );
  }

  Widget _buildHeader(ColorScheme scheme) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
      child: Row(
        children: [
          Icon(
            Icons.offline_pin_outlined,
            size: 18,
            color: scheme.primary,
          ),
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
            onPressed: () => _play(0),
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
          itemExtent: _itemExtent,
          itemCount: _entries.length,
          itemBuilder: (context, index) {
            final entry = _entries[index];
            final isCurrent = currentId == entry.song.id;
            return _CachedSongTile(
              entry: entry,
              isCurrent: isCurrent,
              isPlaying: isCurrent && _player.isPlaying.value,
              onTap: () => _play(index),
              onDelete: () => _deleteEntry(entry),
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
    required this.entry,
    required this.isCurrent,
    required this.isPlaying,
    required this.onTap,
    required this.onDelete,
  });

  final _CachedSongEntry entry;
  final bool isCurrent;
  final bool isPlaying;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final song = entry.song;
    return InkWell(
      onTap: onTap,
      onLongPress: onDelete,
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
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          song.artistDisplayName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '${entry.extension.toUpperCase()} · '
                        '${_formatSize(entry.sizeBytes)}',
                        style: TextStyle(
                          fontSize: 11,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            if (isPlaying) ...[
              const SizedBox(width: 6),
              PlayingBars(color: scheme.primary, animating: true),
            ],
            const SizedBox(width: 2),
            IconButton(
              tooltip: '删除缓存',
              iconSize: 20,
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints.tightFor(width: 36, height: 36),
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
