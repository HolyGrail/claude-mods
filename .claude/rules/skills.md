---
paths:
  - "**/SKILL.md"
  - ".agents/skills/**"
  - ".claude/skills/**"
---

# Skill 作成・編集時のルール

- 複数プロジェクト共通 Skill の git 正本は `foundation/skills/<name>/SKILL.md`、プロジェクト固有 Skill は対象プロジェクトの `.agents/skills/<name>/SKILL.md` に置き、`.claude/skills/<name>` から symlink を張ってください。共通 Skill はホームの `~/.agents/skills` を直接編集せず、`foundation/skills/` を編集して `sozenium sync` で配ってください。claude.ai でだけ使う Skill は `foundation/claude-ai/<name>/` に置き、ホームへは配りません。
- `frontmatter` は `name` と `description` を短く具体的にし、モデルが「いつ起動するか」を判断できるようにしてください。
- 補助スクリプト・テンプレート・参照資料は、その Skill ディレクトリ内にまとめてください。
- 長い参照テーブルや手順の詳細は本文に詰め込みすぎず、補助ファイルへ分けて必要時だけ読ませてください（progressive disclosure）。
- 成果物は原則として日本語で書いてください。
- 例外として、英語で配布された輸入 Skill（外部由来 Skill）は、原文の英語を維持して構いません。
