import 'package:flutter/material.dart';

import '../../../app/state/settings_state.dart';
import 'home_glass_play_button.dart';

/// 首页功能入口卡片数据
class HomeQuickAction {
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback? onTap;

  /// 卡片上的「直接播放」按钮回调。为 null 时不显示按钮。
  final VoidCallback? onPlay;

  /// 卡片强调色：渐变背景 + 图标 + 播放按钮的主色调。
  /// 不同入口用不同色相，避免千篇一律。
  final Color accent;

  const HomeQuickAction({
    required this.icon,
    required this.title,
    required this.subtitle,
    this.onTap,
    this.onPlay,
    this.accent = const Color(0xFF3B82F6),
  });
}

/// 首页功能入口 — 最近播放 / 收藏 / 已缓存。
///
/// 每张卡片用专属强调色的渐变背景 + 大号水印图标（右侧背景），
/// 文字在左上，右下半透明播放按钮，形成简洁的视觉焦点。
///
/// 两个以上入口时自动切换**紧凑模式**：1/3 屏宽放不下播放按钮，改为纯入口卡片
/// （缩小字号与内边距、去掉右下播放按钮），保证三列并排不挤压。
class HomeQuickActions extends StatelessWidget {
  final List<HomeQuickAction> actions;

  const HomeQuickActions({super.key, required this.actions});

  @override
  Widget build(BuildContext context) {
    // 三列及以上按 1/3 屏宽布局，改用紧凑卡片（带播放按钮会挤掉标题）。
    final compact = actions.length > 2;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < actions.length; i++) ...[
          if (i > 0) const SizedBox(width: 12),
          Expanded(
            child: _QuickActionCard(action: actions[i], compact: compact),
          ),
        ],
      ],
    );
  }
}

class _QuickActionCard extends StatelessWidget {
  final HomeQuickAction action;
  final bool compact;

  const _QuickActionCard({required this.action, this.compact = false});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final accent = action.accent;
    final onPlay = action.onPlay;
    final isTv = AppLayoutSettings.tvMode.value;

    final radius = compact ? 18.0 : 20.0;
    return Container(
      height: isTv ? 104 : (compact ? 84 : 88),
      decoration: BoxDecoration(
        // 强调色渐变背景，让卡片有立体感
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            accent.withValues(alpha: 0.20),
            accent.withValues(alpha: 0.08),
          ],
        ),
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: accent.withValues(alpha: 0.18)),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: action.onTap,
            child: Stack(
              children: [
                // 大号水印图标（右下背景）
                Positioned(
                  right: compact ? -8 : -6,
                  bottom: compact ? -12 : -14,
                  child: Icon(
                    action.icon,
                    size: compact ? 62 : 92,
                    color: accent.withValues(alpha: compact ? 0.10 : 0.12),
                  ),
                ),
                // 文字：垂直居中（右侧留出播放按钮的空间）
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    compact ? 13 : 16,
                    0,
                    compact ? 13 : (onPlay != null ? 60 : 16),
                    0,
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        action.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: compact ? 14 : 16,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.2,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        action.subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: compact ? 10.5 : 12,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                // 直接播放按钮 — 右下角绝对定位（半透明圆底）。紧凑模式不显示：
                // 1/3 屏宽下按钮会压住标题，入口卡片点击即可进入列表播放。
                if (onPlay != null && !compact)
                  Positioned(
                    right: 12,
                    bottom: 12,
                    child: HomeGlassPlayButton(
                      onPlay: onPlay,
                      size: 48,
                      color: scheme.onSurface,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
