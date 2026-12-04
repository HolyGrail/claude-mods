#!/usr/bin/env bash
# SessionStart: core.hooksPath を .githooks に向ける
#
# 目的: core.hooksPath は clone ごとのローカル設定で、未設定でも何もエラーにならない。
#       新しい clone や worktree で .githooks/commit-msg が黙って無効になるのを、
#       指示テキストではなくセッション開始時の設定で防ぐ。
#
# 設定: .claude/settings.json の hooks.SessionStart から呼ばれる。
#       stdout はセッションの文脈に入るので、状態を変えたときと警告のときだけ出力する。
#
# 設計方針: 設定済みの値（別のパスを含む）と .git/hooks の既存フックは上書きしない。
#           どの分岐でも exit 0 にしてセッションの開始を止めない。

project_dir="${CLAUDE_PROJECT_DIR:-$PWD}"

git -C "$project_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1 || exit 0
[ -e "$project_dir/.githooks/commit-msg" ] || exit 0
git -C "$project_dir" config --get core.hooksPath >/dev/null 2>&1 && exit 0

hooks_dir="$(git -C "$project_dir" rev-parse --path-format=absolute --git-path hooks 2>/dev/null)"
custom="$(ls -A "$hooks_dir" 2>/dev/null | grep -v '\.sample$' | tr '\n' ' ')"
if [ -n "$custom" ]; then
  echo "警告: core.hooksPath が未設定で、.githooks/commit-msg の検査が効いていません。.git/hooks に既存フック（${custom}）があるため自動では設定していません。統合の方針をユーザーに確認してから git config core.hooksPath .githooks を実行してください。"
  exit 0
fi

if git -C "$project_dir" config core.hooksPath .githooks 2>/dev/null; then
  echo "core.hooksPath=.githooks を設定しました（.githooks/commit-msg が有効になります）。"
fi
exit 0
