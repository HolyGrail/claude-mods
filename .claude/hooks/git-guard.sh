#!/usr/bin/env bash
# PreToolUse(Bash) ガード
#
# 目的: github スキル / AGENTS.md が「決定的に止めたい」とする Git 禁止事項を、
#       指示テキストではなく機械的に強制する。違反時は exit 2 で tool 呼び出しを
#       ブロックし、理由を stderr で Claude に返す。
# 参照: github スキル
#
# 設定: .claude/settings.json の hooks.PreToolUse(matcher: "Bash") から呼ばれる。
#       stdin に {"tool_input":{"command":"..."}} 形式の JSON を受け取る。
#
# 設計方針: パース不能・想定外入力では fail-open（exit 0）にしてセッションを壊さない。
#           確実に違反と判定できた時だけブロックする。
# 対象外: エージェントがうっかり打つ危険な操作を止めるためのもので、わざと難読化した
#         コマンドを防ぐ境界ではない。次の書き方は判定しない。
#         - シェルの展開で git という語を作る形（$'gi\x74'、{git,push}、$(echo git)、$変数）
#         - .git/config や ~/.gitconfig を直接書き換える形、include.path、
#           GIT_CONFIG_GLOBAL / GIT_CONFIG_SYSTEM で別の設定ファイルを指す形
#         - リダイレクトや値を取るオプションを挟んで git config の値を隠す形
#           （git config remote.origin.mirror 2>/dev/null true）
#         - sudo -u <ユーザー> のように、値を取るオプションを持つラッパーの後ろの GIT_CONFIG_* の代入
#         - git clone --mirror。作った clone の中では git push がミラー push になる
# 回帰テスト: 正本 soumaotsubo/foundation の tests/hooks/git-guard.test.sh

input="$(cat)"

extract_command() {
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$1" | jq -r '.tool_input.command // ""' 2>/dev/null
  elif command -v python3 >/dev/null 2>&1; then
    printf '%s' "$1" | python3 -c 'import sys,json
try:
    print(json.load(sys.stdin).get("tool_input",{}).get("command",""))
except Exception:
    pass' 2>/dev/null
  else
    # パーサ非搭載環境向けの粗いフォールバック
    printf '%s' "$1" | sed -n 's/.*"command"[[:space:]]*:[[:space:]]*"\(.*\)".*/\1/p'
  fi
}

cmd="$(extract_command "$input")"
[ -z "$cmd" ] && exit 0

# git / gh を含まないコマンドでは python3 を起動しない（hook の実行時間対策）。
# g'i't や g\it もシェルには git に見えるので、引用符とバックスラッシュを除いてから探す。
# GIT_CONFIG_* は、make やスクリプトが中で呼ぶ git にも効くので、git の語がなくても判定する。
printf '%s' "$cmd" | tr -d "'\"\\\\" | grep -Eq '(^|[^[:alnum:]_-])(git|gh)([^[:alnum:]_-]|$)|GIT_CONFIG_(COUNT|KEY_|VALUE_|PARAMETERS)' || exit 0

block() {
  echo "ブロック: $1" >&2
  echo "→ github スキルの規約に反しています。明示パス／安全な代替で実行してください。" >&2
  exit 2
}

# 本体: ヒアドキュメント本文とコメントを除き、区間（; && || | 改行）ごとに
# 引数へ分解して判定する。終了コード 0 = 許可、2 = ブロック（理由を stdout）、
# 3 = 解析できない（引用符の閉じ忘れなど）。
guard() {
  python3 - "$cmd" <<'PY'
import os
import re
import sys

command = sys.argv[1]


# 本文をコマンドとして実行するもの。同じ行にあれば、ヒアドキュメント本文も判定する
EXECUTES_STDIN = re.compile(r"(^|[\s;|&(/])(bash|sh|zsh|dash|ksh|fish|csh|tcsh|eval|source|\.|xargs)(\s|$|<)")


def strip_heredoc_bodies(text):
    lines = text.splitlines(keepends=True)
    kept = []
    pending = []
    # <<< は here-string なので本文を持たない
    heredoc = re.compile(r"(?<!<)<<(?!<)(-?)[ \t]*(?:'([^'\n]+)'|\"([^\"\n]+)\"|([A-Za-z_][A-Za-z0-9_]*))")
    for line in lines:
        if pending:
            delimiter, strip_tabs, executed = pending[0]
            candidate = line.rstrip("\r\n")
            if strip_tabs:
                candidate = candidate.lstrip("\t")
            if candidate == delimiter:
                pending.pop(0)
                kept.append("\n" if line.endswith("\n") else "")
            else:
                kept.append(line if executed else ("\n" if line.endswith("\n") else ""))
            continue
        kept.append(line)
        executed = bool(EXECUTES_STDIN.search(line))
        for match in heredoc.finditer(line):
            delimiter = next(group for group in match.groups()[1:] if group is not None)
            pending.append((delimiter, match.group(1) == "-", executed))
    return "".join(kept)


class Unparsable(Exception):
    pass


def split_segments(text):
    """区間に分ける。引用符の中の区切り文字は区切りとみなさない。コメントは捨てる。"""
    segments = []
    current = []
    quote = None
    escaped = False
    comment = False
    for char in text:
        if comment:
            if char == "\n":
                comment = False
                segments.append("".join(current))
                current = []
            continue
        if escaped:
            current.append(char)
            escaped = False
            continue
        if quote:
            current.append(char)
            if char == "\\" and quote == '"':
                escaped = True
            elif char == quote:
                quote = None
            continue
        if char in "'\"":
            quote = char
            current.append(char)
        elif char == "\\":
            current.append(char)
            escaped = True
        elif char == "#" and (not current or current[-1].isspace()):
            comment = True
        elif char in ";|&\n":
            segments.append("".join(current))
            current = []
        else:
            current.append(char)
    if quote or escaped:
        raise Unparsable()
    segments.append("".join(current))
    return segments


def words_of(segment):
    """引用符とエスケープを外した引数列にする。"""
    result = []
    value = []
    quote = None
    escaped = False
    active = False
    for char in segment:
        if escaped:
            value.append(char)
            escaped = False
            active = True
        elif quote:
            if char == "\\" and quote == '"':
                escaped = True
            elif char == quote:
                quote = None
            else:
                value.append(char)
        elif char in "'\"":
            quote = char
            active = True
        elif char == "\\":
            escaped = True
            active = True
        elif char.isspace():
            if active:
                result.append("".join(value))
            value = []
            active = False
        else:
            value.append(char)
            active = True
    if active:
        result.append("".join(value))
    return result


def option_values(args, options):
    """--opt value / --opt=value / -Xvalue（短いオプション）の値を返す。"""
    for index, arg in enumerate(args):
        for option in options:
            if arg == option and index + 1 < len(args):
                yield args[index + 1]
            elif option.startswith("--") and arg.startswith(option + "="):
                yield arg[len(option) + 1:]
            elif len(option) == 2 and arg.startswith(option) and len(arg) > 2:
                yield arg[2:]


def option_present(args, options):
    return any(arg == o or arg.startswith(o + "=") for arg in args for o in options)


def co_authored(args, text_options, file_options):
    if any(re.search(r"Co-Authored-By", v, re.I) for v in option_values(args, text_options)):
        return True
    for path in option_values(args, file_options):
        # 標準入力や FIFO・デバイスは読むと止まり得るので検査しない
        if path == "-" or not os.path.isfile(path):
            continue
        try:
            with open(path, "rb") as f:
                if re.search(br"Co-Authored-By", f.read(1024 * 1024 + 1), re.I):
                    return True
        except (OSError, ValueError):
            pass
    return False


# git のグローバルオプションのうち、次の引数を値として取るもの
GIT_OPTS_WITH_VALUE = {"-C", "-c", "--git-dir", "--work-tree", "--namespace",
                       "--super-prefix", "--config-env", "--exec-path", "--list-cmds"}
# git commit で次の引数を値として取るもの（値の中の -a を誤検知しない）
COMMIT_OPTS_WITH_VALUE = {"-m", "-F", "-C", "-c", "-t", "--message", "--file",
                          "--reuse-message", "--reedit-message", "--fixup", "--squash",
                          "--author", "--date", "--template", "--trailer", "--cleanup"}
ENV_ASSIGN = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
# 環境変数で git の設定を差し込む形。alias も remote.<名前>.push も書けて、中身を判定できない
GIT_CONFIG_ENV = re.compile(r"GIT_CONFIG_(COUNT|KEY_\d+|VALUE_\d+|PARAMETERS)=")
REMOTE_PUSH_KEY = re.compile(r"remote\..+\.(push|mirror)$", re.I)
# git config で、キーの前にあれば読み出しか削除になる語。後ろの語は値ではなく、絞り込みの条件になる
CONFIG_READS = {"get", "unset", "--get", "--get-all", "--get-regexp", "--unset", "--unset-all"}
# 2>/dev/null のようなリダイレクト。引数ではないので、設定の値とみなさない
REDIRECT = re.compile(r"\d*[<>]|&>")


def forced_by_config(key, value):
    """remote.<名前>.push の +refspec と remote.<名前>.mirror は、一度書くと、
    その後の引数なしの git push が強制になる。value が None なら読み出しなので通す。"""
    match = REMOTE_PUSH_KEY.match(key)
    if not match or value is None:
        return None
    if match.group(1).lower() == "push":
        if value.startswith("+") or ":+" in value:
            return "remote.<名前>.push に +refspec を設定すると、以後の git push が force push になるので禁止です"
    elif value.lower() not in ("false", "no", "off", "0"):
        return "remote.<名前>.mirror を有効にすると、以後の git push がリモートの全 ref を上書き・削除するので禁止です"
    return None


def abbreviates(arg, full):
    """git は長いオプションの一意な省略形（--al）も受け付ける。"""
    name = arg.split("=")[0]
    return len(name) > 2 and full.startswith(name)


def check_alias(value, depth):
    """alias は呼ぶときに引数を足せる（alias.p=push に p --force）ので、定義の時点では判定しきれない。
    禁止操作のサブコマンドとシェルの alias は、定義そのものを止める。"""
    words = words_of(value)
    # -c x=y push のようにオプションで始まる alias も、サブコマンドの後ろに引数を足せる
    if value.lstrip().startswith("!") or (words and (words[0] in ("push", "add", "commit") or words[0].startswith("-"))):
        return "push / add / commit、オプションで始まる形、シェル（!）の git alias は、呼ぶときの引数を判定できないので禁止です"
    return check_text("git " + value, depth + 1)


def check_git(args, depth=0):
    i = 0
    while i < len(args) and args[i].startswith("-"):
        # git -c alias.p='push --force' p のように、その場で alias を定義する形
        if args[i] == "-c" and i + 1 < len(args):
            key, _, value = args[i + 1].partition("=")
            if key.lower().startswith("alias."):
                reason = check_alias(value, depth)
                if reason:
                    return reason
            reason = forced_by_config(key, value)
            if reason:
                return reason
        if args[i].split("=")[0] == "--config-env":
            setting = args[i].partition("=")[2] or (args[i + 1] if i + 1 < len(args) else "")
            if setting.lower().startswith("alias.") or REMOTE_PUSH_KEY.match(setting.rpartition("=")[0]):
                return "git --config-env で alias や remote.<名前>.push / mirror を設定する形は中身を判定できないので禁止です"
        i += 2 if args[i] in GIT_OPTS_WITH_VALUE else 1
    if i >= len(args):
        return None
    sub, rest = args[i], args[i + 1:]

    # git config alias.p "push --force" で、後から呼べる alias を作る形
    if sub == "config":
        for index, arg in enumerate(rest):
            if CONFIG_READS.intersection(rest[:index]):
                break
            if arg.lower().startswith("alias.") and index + 1 < len(rest):
                reason = check_alias(rest[index + 1], depth)
                if reason:
                    return reason
            value = next((a for a in rest[index + 1:] if not a.startswith("-")), None)
            reason = forced_by_config(arg, None if value and REDIRECT.match(value) else value)
            if reason:
                return reason

    # --mirror=fetch は取得の設定だけなので通す
    if sub == "remote" and "add" in rest:
        if any(abbreviates(a, "--mirror") and a.partition("=")[2] != "fetch" for a in rest):
            return "git remote add --mirror は remote.<名前>.mirror を有効にし、以後の git push がリモートの全 ref を上書き・削除するので禁止です"

    if sub == "add":
        for arg in rest:
            if arg in (".", "./", "-A") or abbreviates(arg, "--all") or re.fullmatch(r"-[a-zA-Z]*A[a-zA-Z]*", arg):
                return "git add . / -A / --all は禁止です。git add -- <path> で明示的にステージングしてください"

    if sub == "commit":
        skip = False
        for arg in rest:
            if skip:
                skip = False
                continue
            if arg == "--":
                break
            if arg in COMMIT_OPTS_WITH_VALUE:
                skip = True
                continue
            # -am のような連結短縮フラグも検出。-ma（= -m a）は m より前に a が来ないので通す。
            if abbreviates(arg, "--all") or re.match(r"-[a-ln-zA-LN-Z]*a", arg):
                return "git commit -a / --all は禁止です。git add -- <path> で明示的にステージしてからコミットしてください"
        if co_authored(rest, ("-m", "--message"), ("-F", "--file")):
            return "コミットメッセージに Co-Authored-By を含めないでください"

    if sub == "push":
        # --force は --force-with-lease と併用しても無条件の上書きになるので、lease があっても止める
        # git は長いオプションの省略形（--forc、--mir、--del）も受け付ける
        def given(full, short):
            return any(abbreviates(a, full)
                       or re.fullmatch(r"-[a-zA-Z0-9]*%s[a-zA-Z0-9]*" % short, a) for a in rest)

        if given("--force", "f"):
            return "git push --force / -f は禁止です。必要なら --force-with-lease だけを使い、ユーザー承認を得てください"
        positional = [a for a in rest if not a.startswith("-")]
        # +ref と src:+dst は、その ref だけを --force で送るのと同じ
        if any(a.startswith("+") or ":+" in a for a in positional):
            return "git push の +refspec は force push と同じなので禁止です。必要なら --force-with-lease を使い、ユーザー承認を得てください"
        # --mirror に短い形はない。[^\W\w] は何にも一致しない
        if given("--mirror", r"[^\W\w]"):
            return "git push --mirror はリモートの全 ref を上書き・削除するので禁止です"
        deleted = [a[1:] for a in positional if a.startswith(":")]
        if given("--delete", "d"):
            deleted += positional
        if any(re.fullmatch(r"(refs/heads/)?(main|master)", ref) for ref in deleted):
            return "git push で main / master を削除することは禁止です"

    # 起点を省くと手元の HEAD から切るので、古い main や別の作業ブランチの上に気づかず積んでしまう。
    # 起点を明示していれば、どこを指していても通す（別のブランチに積む指示を受けた場合のため）。
    flag = None
    if sub == "switch":
        flag = next((a for a in rest if a.split("=")[0] in ("--create", "--force-create") or re.fullmatch(r"-[a-zA-Z]*[cC]", a)), None)
    elif sub == "checkout":
        flag = next((a for a in rest if re.fullmatch(r"-[a-zA-Z]*[bB]", a)), None)
    elif sub == "worktree" and rest[:1] == ["add"] and "--detach" not in rest and "-d" not in rest:
        rest = rest[1:]
        # -b がなければ、パスの末尾の名前でブランチを作る
        flag = next((a for a in rest if a in ("-b", "-B")), "")
    if flag is not None:
        positional = [a for a in rest if not a.startswith("-")]
        # 名前（worktree はパスも）の後ろに、起点がもう 1 つ要る
        need = 2 + (sub == "worktree" and flag != "") - ("=" in flag)
        if len(positional) < need:
            return ("ブランチの起点を省くと、手元の HEAD から切ります。起点を明示してください。"
                    "既定はリモートの既定ブランチです（例: git switch -c <名前> origin/main）")

    return None


def check_gh_pr(sub, args):
    if sub == "merge":
        # main には 1 PR につき merge(scope): 説明 のコミットを 1 つだけ残す
        if "--squash" not in args and "-s" not in args:
            return "マージは squash で行ってください（gh pr merge --squash）。merge commit と rebase は使いません"
        if not option_present(args, ("--subject", "-t")) or not option_present(args, ("--body", "-b", "--body-file", "-F")):
            return 'gh pr merge には --subject "merge(scope): 説明" と --body "" を明示してください（デフォルトの件名と本文は禁止）'
        if not all(re.match(r"merge\([^)]+\): .+", v) for v in option_values(args, ("--subject", "-t"))):
            return 'gh pr merge の --subject は "merge(scope): 説明" の形にしてください'
        if any(re.search(r"#[0-9]+", v) for v in option_values(args, ("--subject", "-t"))):
            return "gh pr merge の --subject に #番号を含めないでください"

    if sub == "create":
        if option_present(args, ("--fill", "--fill-first", "--fill-verbose")):
            return "gh pr create の --fill / --fill-first / --fill-verbose は使わず、--body または --body-file で本文を明示してください"
        if not option_present(args, ("--body", "-b", "--body-file", "-F")):
            return 'gh pr create には --body "<本文>" または --body-file <file> で PR 本文を明示してください'

    if sub in ("create", "edit", "merge"):
        text_options = ("--body", "-b", "--title", "-t", "--subject")
        file_options = ("--body-file", "-F")
        if co_authored(args, text_options, file_options):
            return "PR 本文・タイトル・マージ件名に Co-Authored-By を含めないでください"
    return None


def closing_paren(text, start):
    """start の ( に対応する ) の位置。なければ -1。"""
    depth = 0
    quote = None
    i = start
    while i < len(text):
        char = text[i]
        if char == "\\" and quote != "'":
            i += 2
            continue
        if quote:
            if char == quote:
                quote = None
        elif char in "'\"":
            quote = char
        elif char == "(":
            depth += 1
        elif char == ")":
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return -1


def inner_commands(text):
    """$( )、` `、( ) の中身を返す。区間に分けた先頭の語だけを見ると、これらの中の git を見逃す。
    対応する閉じがなければ、そこで打ち切る（外側の判定は別に済んでいる）。"""
    quote = None
    i = 0
    while i < len(text):
        char = text[i]
        if char == "\\" and quote != "'":
            i += 2
            continue
        end = None
        if quote == "'":
            if char == "'":
                quote = None
        elif char == "'" and quote is None:
            quote = "'"
        elif char == '"':
            quote = None if quote else '"'
        elif char == "`":
            end = text.find("`", i + 1)
        # 二重引用符の中では、$( だけがコマンドとして実行される
        elif char == "(" and (quote is None or text[i - 1:i] == "$"):
            end = closing_paren(text, i)
        if end is not None:
            if end < 0:
                return
            yield text[i + 1:end]
            i = end
        i += 1


# 後ろに実行するコマンドを取る語。読み飛ばして、その先の git / gh を判定する
WRAPPERS = {"env", "command", "exec", "builtin", "sudo", "nice", "time", "nohup", "xargs", "export", "declare", "typeset",
            "if", "then", "else", "elif", "do", "while", "until", "!", "{", "}"}
SHELLS = {"bash", "sh", "zsh", "dash", "ksh", "fish", "csh", "tcsh"}
MAX_DEPTH = 5
# 候補の語ごとに後ろを判定し直すので、時間は語の数の 2 乗で増える。hook が時間切れで素通りしないよう上限を置く
MAX_WORDS = 500


def base(word):
    return word.rsplit("/", 1)[-1]


def check(words, depth):
    wrapped = False
    while words:
        if base(words[0]) in WRAPPERS:
            wrapped = True
        elif ENV_ASSIGN.match(words[0]):
            if GIT_CONFIG_ENV.match(words[0]):
                return "GIT_CONFIG_COUNT / GIT_CONFIG_KEY_* / GIT_CONFIG_VALUE_* / GIT_CONFIG_PARAMETERS で設定を差し込む形は、中身を判定できないので禁止です"
        elif not (wrapped and words[0].startswith("-")):
            break
        words = words[1:]
    if not words:
        return None
    # bash<<<"..." のように、空白なしで here-string を続けた形
    words = words[0].split("<<<", 1) + words[1:]
    name = base(words[0])
    if name in SHELLS:
        # -c の文字列も <<< の文字列も、引数をそのままコマンドとして判定する。$'...' は $ が先頭に残る
        for arg in words[1:]:
            reason = check_text(arg.lstrip("<$"), depth + 1)
            if reason:
                return reason
        return None
    if name == "eval":
        return check_text(" ".join(words[1:]), depth + 1)
    if name not in ("git", "gh"):
        # timeout 5 git ...、doas git ...、sudo -u user git ... のように、知らないラッパーや
        # 値を取るオプションの後ろにある git / gh / シェルも、そこからコマンドとして判定する。
        # ラッパーを一覧で持つと漏れるので、一覧に頼らず全部の語を見る。
        for index, word in enumerate(words[1:], 1):
            if base(word) in ("git", "gh", "eval", "env") or base(word) in SHELLS:
                reason = check(words[index:], depth)
                if reason:
                    return reason
        return None
    if name == "git":
        return check_git(words[1:], depth)
    if name == "gh" and len(words) >= 3 and words[1] == "pr":
        return check_gh_pr(words[2], words[3:])
    return None


def check_text(text, depth=0):
    if depth > MAX_DEPTH:
        # 正規表現の判定は引用符の中を見ないので、そちらへ回しても通ってしまう
        return "シェルの入れ子が深すぎて判定できません。入れ子を減らして実行してください"
    for segment in split_segments(text):
        words = words_of(segment)
        if len(words) > MAX_WORDS:
            return "1 つのコマンドの語が多すぎて判定できません。分けて実行してください"
        reason = check(words, depth)
        if reason:
            return reason
    for inner in inner_commands(text):
        reason = check_text(inner, depth + 1)
        if reason:
            return reason
    return None


try:
    reason = check_text(strip_heredoc_bodies(command))
# 想定外の例外でも素通りさせず、正規表現の判定へ回す
except Exception:
    sys.exit(3)
if reason:
    print(reason)
    sys.exit(2)
sys.exit(0)
PY
}

if command -v python3 >/dev/null 2>&1; then
  reason="$(guard 2>/dev/null)"
  status=$?
  [ "$status" -eq 2 ] && block "$reason"
  [ "$status" -ne 3 ] && exit 0
fi

# python3 がない、または解析できない入力では、引用符内を除いた粗い正規表現だけで判定する。
flags="$(printf '%s' "$cmd" | sed "s/'[^']*'//g; s/\"[^\"]*\"//g")"
fhas() { printf '%s' "$flags" | grep -Eq -- "$1"; }

if fhas 'git[[:space:]]+add([[:space:]]+[^&|;]*)?([[:space:]]-A|[[:space:]]--all|[[:space:]]\.([[:space:]]|$))'; then
  block "git add . / -A / --all は禁止です。git add -- <path> で明示的にステージングしてください"
fi
if fhas 'git[[:space:]]+commit[^&|;]*([[:space:]]--all([[:space:]]|$)|[[:space:]]-[a-ln-zA-LN-Z]*a)'; then
  block "git commit -a / --all は禁止です。git add -- <path> で明示的にステージしてからコミットしてください"
fi
if fhas 'git[[:space:]]+push[^&|;]*(--force([[:space:]]|$)|[[:space:]]-f([[:space:]]|$))'; then
  block "git push --force / -f は禁止です。必要なら --force-with-lease だけを使い、ユーザー承認を得てください"
fi
if fhas 'git[[:space:]]+push[^&|;]*[[:space:]]([^[:space:]]*:)?\+'; then
  block "git push の +refspec は force push と同じなので禁止です。必要なら --force-with-lease を使い、ユーザー承認を得てください"
fi
if fhas 'gh[[:space:]]+pr[[:space:]]+merge' && ! fhas 'gh[[:space:]]+pr[[:space:]]+merge[^&|;]*--squash'; then
  block "マージは squash で行ってください（gh pr merge --squash）。merge commit と rebase は使いません"
fi

exit 0
