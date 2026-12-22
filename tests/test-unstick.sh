# 한도 고르기 창 풀기 — 따로 띄운 tmux 서버의 가짜 칸으로 시험한다.
if [[ -z "$REAL_TMUX" ]]; then echo "  (tmux 가 없어 건너뜀)"; return 0; fi
printf '#!/bin/sh\necho x >> "%s/tmux-calls"\nexec "%s" -L "%s" "$@"\n' "$WORK" "$REAL_TMUX" "$SOCK" > "$WORK/bin/tmux"
chmod +x "$WORK/bin/tmux"; hash -r
# 가짜 칸: 화면을 보여 주고 누른 글쇠를 적은 뒤, 빈(또는 쓰던 글이 있는) 입력창을 보여 준다.
cat > "$WORK/pane.sh" <<'P'
stty -echo -icanon min 1 2>/dev/null
cat "$1"; IFS= read -r -n 1 k; echo "$k" > "$2.key"; printf '\033[2J\033[H❯ %s' "$3"; IFS= read -r line; echo "$line" > "$2.typed"; sleep 60
P
mk() { "$WORK/bin/tmux" new-window -d -t t: -n "$1" "/bin/bash '$WORK/pane.sh' '$2' '$WORK/$1' '${3:-}'"; }
sed 's/1\. Stop and wait for limit to reset/1. Switch to usage credits/; s/2\. Switch to usage credits/2. Stop and wait for limit to reset/' \
    "$ROOT/tests/fixtures/limit-dialog-2.1.355.txt" > "$WORK/credits-first.txt"
{ cat "$ROOT/tests/fixtures/limit-dialog-2.1.355.txt"; printf '\n그 뒤로 이어진 글\n❯ \n'; } > "$WORK/scrolled.txt"
"$WORK/bin/tmux" -f /dev/null new-session -d -s t -x 100 -y 20 'sleep 60'
mk new "$ROOT/tests/fixtures/limit-dialog-2.1.355.txt"
mk old "$ROOT/tests/fixtures/limit-dialog-old.txt"
mk draft "$ROOT/tests/fixtures/limit-dialog-2.1.355.txt" "쓰던 글"
mk credits "$WORK/credits-first.txt"
mk scrolled "$WORK/scrolled.txt"
sleep 1
name_of() { local p; for p in $1; do "$WORK/bin/tmux" display-message -p -t "$p" '#{window_name}'; done | sort | tr '\n' ' '; }
: > "$WORK/tmux-calls"
found=$(unstick_find "$WORK/bin/tmux")
is "칸을 한 번에 훑는다(tmux 호출 수)" 2 "$(grep -c x "$WORK/tmux-calls")"
is "창이 뜬 칸만 고른다" "draft new old " "$(name_of "$found")"
cmd_unstick > "$WORK/unstick.log"
sleep 1
is "새 판(소문자) 창에서 1번을 누른다" 1 "$(cat "$WORK/new.key" 2>/dev/null)"
is "옛 판(대문자) 창에서 1번을 누른다" 1 "$(cat "$WORK/old.key" 2>/dev/null)"
is "빈 입력창에는 이어 가기를 넣는다" "$UNSTICK_NUDGE" "$(cat "$WORK/new.typed" 2>/dev/null)"
is "쓰던 글이 있으면 넣지 않는다" "" "$(cat "$WORK/draft.typed" 2>/dev/null)"
is "1번이 usage credits 면 손대지 않는다" "" "$(cat "$WORK/credits.key" 2>/dev/null)"
is "지나간 창(스크롤)은 손대지 않는다" "" "$(cat "$WORK/scrolled.key" 2>/dev/null)"
"$WORK/bin/tmux" kill-server 2>/dev/null
rm -f "$WORK/bin/tmux"; hash -r
