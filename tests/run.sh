#!/bin/bash
# ccswitch 시험 묶음: bash tests/run.sh [묶음 이름 …]
# HOME 을 임시 폴더로 바꾸고 curl·tmux 를 가짜로 끼워, 실제 계정·키체인·세션·API 에는 닿지 않는다.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)

# 이름을 안 주면 묶음마다 따로 띄워 나란히 돌린다(묶음은 저마다 임시 HOME 을 쓴다).
if (( $# == 0 )); then
    out=$(mktemp -d "${TMPDIR:-/tmp}/ccswitch-test-out.XXXXXX"); pids=() rc=0
    for f in "$ROOT"/tests/test-*.sh; do
        name=$(basename "$f" .sh); name=${name#test-}
        "$BASH" "$0" "$name" > "$out/$name" 2>&1 & pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p" || rc=1; done
    cat "$out"/*; rm -rf "$out"
    (( rc == 0 )) && echo "모두 통과" || echo "실패한 묶음이 있다"
    exit "$rc"
fi
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ccswitch-test.XXXXXX")
mkdir -p "$WORK/home" "$WORK/bin" "$WORK/none"
REAL_TMUX=$(command -v tmux || true)
SOCK="ccswitch-test-$$"
export HOME="$WORK/home" USER="${USER:-$(id -un)}" PATH="$WORK/bin:$WORK/none:$PATH"
# 가짜를 끼우지 않은 채 부르면 진짜 대신 이것이 받아 실패한다. 2026-12-23 가짜를 치운 뒤에 붙인 시험이 진짜 security·curl 을 불렀다
# (HOME 이 임시 폴더라 키체인을 못 찾아 실제 로그인은 무사했다).
for x in security curl osascript terminal-notifier claude ssh tmux crontab launchctl; do
    printf '#!/bin/sh\necho "$(basename "$0") $1" >> "%s/real-calls"\nexit 97\n' "$WORK" > "$WORK/none/$x"
done
chmod +x "$WORK"/none/*
trap '[[ -n "$REAL_TMUX" ]] && "$REAL_TMUX" -L "$SOCK" kill-server 2>/dev/null; rm -rf "$WORK"' EXIT

# shellcheck disable=SC1091
source "$ROOT/ccswitch.sh"
set +e   # 실패도 끝까지 세려고 끈다
mkdir -p "$BACKUP_DIR" "$USAGE_CACHE_DIR"

PASS=0 FAIL=0
is() { # 이름 기대 실제
    if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); printf '  ✗ %s\n      기대: %s\n      실제: %s\n' "$1" "$2" "$3"; fi
}
yes() { local n="$1"; shift; if "$@"; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "  ✗ $n (참이어야 함: $*)"; fi; }
no() { local n="$1"; shift; if "$@"; then FAIL=$((FAIL+1)); echo "  ✗ $n (거짓이어야 함: $*)"; else PASS=$((PASS+1)); fi; }

for f in "$ROOT"/tests/test-*.sh; do
    name=$(basename "$f" .sh); name=${name#test-}
    if (( $# > 0 )); then [[ " $* " == *" $name "* ]] || continue; fi
    echo "── $name"
    # shellcheck disable=SC1090
    source "$f"
done
[[ ! -s "$WORK/real-calls" ]] || { FAIL=$((FAIL+1)); echo "  ✗ 가짜를 끼우지 않고 부른 도구:"; sort "$WORK/real-calls" | uniq -c; }
echo "통과 $PASS · 실패 $FAIL"
(( FAIL == 0 ))
