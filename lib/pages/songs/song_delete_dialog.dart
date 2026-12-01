import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../app/services/audio/stream_cache_service.dart';
import '../../app/services/feiniu/folder_service.dart';
import '../../app/services/player_service.dart';
import '../../app/state/song_state.dart';
import '../../components/feedback/app_toast.dart';

enum _SongDeleteMode { libraryOnly, withFile }

Future<void> confirmSongDeletion(
  BuildContext context,
  SongEntity song, {
  AsyncCallback? onDeleted,
}) async {
  if (!context.mounted) return;
  final scheme = Theme.of(context).colorScheme;
  final mode = await showDialog<_SongDeleteMode>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      icon: const Icon(Icons.delete_outline_rounded),
      title: const Text('删除歌曲'),
      content: Text(
        '「${song.title}」将从音乐库及关联歌单中移除。\n\n'
        '仅移出音乐库会保留服务器上的文件；删除文件则无法恢复。'
        '${song.isCue ? '\n删除文件会连带影响同一 CUE 文件中的其他曲目。' : ''}',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () =>
              Navigator.of(dialogContext).pop(_SongDeleteMode.libraryOnly),
          child: const Text('仅移出音乐库'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: scheme.error,
            foregroundColor: scheme.onError,
          ),
          onPressed: () =>
              Navigator.of(dialogContext).pop(_SongDeleteMode.withFile),
          child: const Text('删除文件'),
        ),
      ],
    ),
  );
  if (mode == null || !context.mounted) return;

  final deleteFile = mode == _SongDeleteMode.withFile;
  try {
    await FeiNiuFolderService.instance.deleteTracks([
      song.id,
    ], deleteFile: deleteFile);
  } catch (error) {
    if (!context.mounted) return;
    final message = error.toString().replaceFirst('Exception: ', '');
    AppToast.show(context, '删除失败：$message', type: ToastType.error);
    return;
  }

  try {
    await PlayerService.instance.removeSongsById([song.id]);
  } catch (error, stack) {
    if (kDebugMode) debugPrint('删除歌曲后更新播放队列失败：$error\n$stack');
  }
  if (deleteFile) {
    unawaited(StreamCacheService.instance.invalidate(song.id));
  }
  if (!context.mounted) return;
  AppToast.show(
    context,
    deleteFile ? '已移除并删除文件' : '已从音乐库移除',
    type: ToastType.success,
  );
  try {
    await onDeleted?.call();
  } catch (error, stack) {
    if (kDebugMode) debugPrint('删除歌曲后刷新列表失败：$error\n$stack');
  }
}
