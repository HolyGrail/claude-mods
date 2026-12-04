#!/usr/bin/env bash
# SessionStart: マージ済みのローカルブランチを知らせる
#
# 目的: マージが済んだ作業ブランチは、誰かが気づくまで手元とリモートに残り続ける。
#       指示テキストで「削除を提案する」と頼む代わりに、セッション開始時に一覧を文脈へ入れる。
#
# 設定: .claude/settings.json の hooks.SessionStart から呼ばれる。
#       stdout はセッションの文脈に入るので、マージ済みのブランチがあるときだけ出力する。
#
# 判定: squash マージではコミットが作り直されるので、git branch --merged では見つからない。
#       既定ブランチへマージしても内容が変わらないブランチを、マージ済みとみなす。
#       自分のコミットを持たないブランチ（切ったばかりのもの）は、同じ判定になるので除く。
#       そのため、merge コミットや fast-forward でマージしたブランチは見つけない。
#
# 設計方針: ネットワークに出ない。手元の origin/<既定ブランチ> が古ければ見逃すだけになる。
#           ブランチは消さず、知らせるだけにする。どの分岐でも exit 0 にしてセッションの開始を止めない。

cd "${CLAUDE_PROJECT_DIR:-$PWD}" 2>/dev/null || exit 0
base="$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null)" || exit 0
base_tree="$(git rev-parse --quiet --verify "$base^{tree}" 2>/dev/null)" || exit 0

merged=""
while read -r branch; do
  git merge-base --is-ancestor "$branch" "$base" 2>/dev/null && continue
  [ "$(git merge-tree --write-tree "$base" "$branch" 2>/dev/null)" = "$base_tree" ] || continue
  if git rev-parse --quiet --verify "refs/remotes/origin/$branch" >/dev/null 2>&1; then
    merged="$merged $branch（origin にも残っています）"
  else
    merged="$merged $branch"
  fi
done < <(git for-each-ref --format='%(refname:short)' refs/heads)

if [ -n "$merged" ]; then
  echo "マージ済みのブランチが残っています:${merged}。ローカルとリモートの両方について、削除をユーザーに提案してください。削除そのものはユーザーの依頼を待ってください。"
fi
exit 0
