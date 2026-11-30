#!/usr/bin/env bash
# 把 dev 分支同步到 fork 的 main。
#
# 约定（最简模型）：
#   main = 上游作者的镜像，永远不直接提交。更新方式：GitHub 仓库页点 "Sync fork"。
#   dev  = 自己的全部改动。每次 main 更新后，把 dev rebase 到 main 上。
#
# 用法：
#   ./scripts/sync_upstream.sh           # rebase：自己的提交排在上游之后（推荐）
#   ./scripts/sync_upstream.sh --merge   # merge：不改写历史，冲突处理更简单
#
# 冲突时脚本会停下并打印处理步骤，不会强推、不会丢改动。

set -euo pipefail

MODE="${1:-rebase}"
cd "$(dirname "$0")/.."

CUR="$(git rev-parse --abbrev-ref HEAD)"
if [ "$CUR" = "main" ] || [ "$CUR" = "master" ]; then
  echo "当前在 $CUR 分支。$CUR 只做上游镜像，请切到自己的分支（如 dev）再同步。" >&2
  exit 1
fi

if [ -n "$(git status --porcelain)" ]; then
  echo "工作区有未提交改动，请先 commit 或 git stash，再运行本脚本。" >&2
  exit 1
fi

echo "==> 拉取 origin（fork）"
git fetch origin --prune

BASE=origin/main
git rev-parse --verify -q "$BASE" >/dev/null || { echo "找不到 $BASE" >&2; exit 1; }

COUNT="$(git rev-list --count "HEAD..$BASE")"
echo "==> $BASE 比 $CUR 多 $COUNT 个提交"
if [ "$COUNT" -eq 0 ]; then
  echo "已经包含 main 的全部提交，无需同步。"
  echo "   （如果上游刚发了新版本，先去 GitHub 仓库页点 “Sync fork” 让 main 更新）"
  exit 0
fi

git log --oneline --no-decorate "HEAD..$BASE" | head -20

echo
if [ "$MODE" = "--merge" ]; then
  echo "==> git merge $BASE"
  if ! git merge --no-edit "$BASE"; then
    echo "冲突：解决后 git add -A && git commit；放弃则 git merge --abort" >&2
    exit 1
  fi
  echo
  echo "==> 完成，推送：git push origin $CUR"
else
  echo "==> git rebase $BASE"
  if ! git rebase "$BASE"; then
    echo "冲突：git status 查看冲突文件，修好后 git add -A && git rebase --continue；" >&2
    echo "      放弃本次 rebase：git rebase --abort" >&2
    exit 1
  fi
  echo
  echo "==> 完成，推送（历史被改写，需要 lease）："
  echo "    git push --force-with-lease origin $CUR"
fi
