# 한도 고르기 창과 한도 띠 풀기 — 가리는 것은 순수함수로, 누르고 넣는 것은 따로 띄운 tmux 서버의 가짜 칸으로 시험한다.
rule='────────────────────'
screen() { printf '⏺ 앞에 한 일\n%s\n\n%s\n❯ %s\n%s\n%s\n  [Opus] │ 폴더\n  ⏵⏵ bypass permissions on%s\n' "$1" "$rule" "$2" "$rule" "$3" "${4:-}"; }
b_wrap='  ⚠ Usage limit reached · wrapping up · limit resets 9:10am · clau.de/wrap-up · /usage-credits to keep using Claude Code'
b_plain='  ⚠ Usage limit reached · limit resets 9:10am · clau.de/wrap-up'
b_auto="$b_plain"$'\n    Continuing automatically at 9:10am · esc to cancel · /usage-credits to continue now'
t_auto='∷ Usage limit reached · set to continue automatically at 9:10am'
is "넣는 두 글에 숫자가 없다" "" "$(tr -cd '0-9' <<<"$UNSTICK_NUDGE$UNSTICK_BAND_NUDGE")"
yes "띠: 마무리(wrapping up)" unstick_is_band "$(screen '✻ Sautéed for 3m 31s · done' '' "$b_wrap")"
yes "띠: 시각만" unstick_is_band "$(screen '' '' "$b_plain")"
yes "띠: 저절로 이어 감(set to · Continuing automatically at)" unstick_is_band "$(screen "$t_auto" '' "$b_auto")"
yes "띠: Continuing automatically at 줄만" unstick_is_band "$(screen "$t_auto" '' "${b_auto#*$'\n'}")"
no "띠가 있어도 도는 중(걸린 시간)" unstick_is_band "$(screen '✽ Herding… (9s · ↓ 400 tokens)' '' "$b_plain")"
no "띠가 있어도 요약하는 중" unstick_is_band "$(screen '✢ Compacting conversation… (5m 9s)' '' "$b_wrap")"
no "띠가 있어도 도는 중(esc to interrupt)" unstick_is_band "$(screen '' '' "$b_wrap" ' · esc to interrupt')"
no "이어 간 뒤 위에 남은 글" unstick_is_band "$(screen "$t_auto" '' '')"
no "답에 띠 글을 옮겨 적음" unstick_is_band "$(screen "$b_plain" '' '')"
no "입력창에 띠 글을 쓰던 중" unstick_is_band "$(screen '' "$b_plain" '')"
no "한도에 가까워졌다는 알림" unstick_is_band "$(screen '' '' '  Approaching usage limit · resets 9:10am')"
no "확인 창(Yes/No)" unstick_is_band "$(printf '%s\n Bash command\n Do you want to proceed?\n❯ 1. Yes\n  2. No\n%s\n%s\n' "$rule" "$rule" "$b_plain")"
no "확인 창 위에 옛 입력창" unstick_is_band "$(printf '%s\n❯ 1. Yes\n  2. No, and tell Claude what to do differently (esc)\n' "$(screen '' '' "$b_plain")")"
no "한도 고르기 창(이것은 1번으로 닫는 쪽)" unstick_is_band "$(cat "$ROOT/tests/fixtures/limit-dialog-2.1.355.txt")"
no "빈 화면" unstick_is_band ""
# 계정을 옮기면 기다리던 칸의 띠가 「멈췄다」 는 글로 바뀐다. 좁은 칸에서는 두 줄로 접힌다.
s_one='∷ Automatic continue stopped · your login changed or ended · send a prompt to continue'
s_two=$'∷ Automatic continue stopped · your login changed or ended ·\n  send a prompt to continue'
h_two=$'  ⎿  You\xe2\x80\x99ve hit your weekly limit · resets 11am (Asia/Seoul)\n     /usage-credits to finish what you\xe2\x80\x99re working on.'
note='                                               4% until auto-compact'
yes "멈춤 글: 한 줄" unstick_is_band "$(screen "$s_one" '' '')"
yes "멈춤 글: 좁은 칸의 두 줄" unstick_is_band "$(screen "$t_auto"$'\n'"$s_two" '' '')"
yes "멈춤 글: 아래에 오른쪽 알림" unstick_is_band "$(screen "$s_two"$'\n'"$note" '' '')"
yes "한도 글만 있고 띠가 없음" unstick_is_band "$(screen "$h_two" '' '')"
yes "한도 글: 곧은 따옴표" unstick_is_band "$(screen "${h_two//$'\xe2\x80\x99'/\'}" '' '')"
yes "한도 글 뒤에 예약·뒤에서 돌던 일의 한 줄" unstick_is_band "$(screen "$h_two"$'\n∷ Running scheduled task (Jan 2 10:47am)\n⏺ Background command "x" completed (exit code 0)' '' '')"
no "멈춤 글 뒤에 이어 간 답" unstick_is_band "$(screen "$s_two"$'\n⏺ 이어서 합니다.\n✻ Baked for 8s · done' '' '')"
no "한도 글 뒤에 이어 간 답" unstick_is_band "$(screen "$h_two"$'\n› 계속\n⏺ 이어서 합니다.' '' '')"
no "한도 글 뒤에 새 글이 들어와 도는 중" unstick_is_band "$(screen "$h_two"$'\n✽ Herding… (9s · ↓ 400 tokens)' '' '')"
no "사람이 멈춘 것(계정을 옮겨서가 아님)" unstick_is_band "$(screen '∷ Automatic continue stopped · send a prompt to continue' '' '')"
no "답에 한도 글을 옮겨 적음" unstick_is_band "$(screen "⏺ You've hit your weekly limit · resets 11am 이라고 나왔습니다" '' '')"
no "멈춤 글이 있어도 확인 창" unstick_is_band "$(printf '%s\n❯ 1. Yes\n  2. No\n' "$s_one")"

# 입력창 읽기. 낮은 칸은 마지막 세 줄만 보이고 ❯ 가 사라진다(2.1.358, 72x10 에서 본 모양).
small() { printf '⏺ 앞에 한 일 ❯ 옛 글\n─── ↑ %s more ──────────── 이름 ─\n%s\n' "$1" "$2"; }
tail3=$'  적힌 시각은 옛 계정 것이니 기다리지 말고 멈춘 일을 지금 이어 가\n  주십시오. 예약은 CronList 로 확인하고, 끊긴 감시나 실패한\n  서브에이전트가 있으면 다시 걸어 주십시오.'
is "입력창: 비었음" empty "$(unstick_box "$(screen '' '' '')")"
is "입력창: 흐린 추천 문구만" empty "$(unstick_box "$(screen '' $'\e[2mTry "fix it"\e[22m' '')")"
is "입력창: 띠 글이 들어 있음" ours "$(unstick_box "$(screen '' "$UNSTICK_BAND_NUDGE" '')")"
is "입력창: 창 글이 들어 있음" ours "$(unstick_box "$(screen '' "$UNSTICK_NUDGE" '')")"
is "입력창: 줄이 접혀 앞부분만 첫 줄에 보임" ours "$(unstick_box "$(screen '' "${UNSTICK_BAND_NUDGE:0:40}" '')")"
is "입력창: 낮은 칸에 우리 글의 끝만 보임" ours "$(unstick_box "$(small 1 "$tail3")")"
is "입력창: 낮은 칸, 아래 선도 보임" ours "$(unstick_box "$(small 1 "$tail3"$'\n────────\n  [Opus] │ 폴더')")"
is "입력창: 낮은 칸에 다른 글" draft "$(unstick_box "$(small 2 $'  이것은 사람이 길게\n  쓰던 글입니다. 지우지 마십시오.')")"
is "입력창: 낮은 칸, 우리 글 뒤에 사람이 더 씀" draft "$(unstick_box "$(small 2 "$tail3 그런데 이것도")")"
is "입력창: 낮은 칸, 끝의 짧은 글만 같음" draft "$(unstick_box "$(small 1 '  다시 걸어 주십시오.')")"
is "입력창: 쓰던 글" draft "$(unstick_box "$(screen '' '쓰던 글' '')")"
is "입력창: 표만 같은 다른 글" draft "$(unstick_box "$(screen '' '[ccswitch 자동] 이건 뭐지' '')")"
is "입력창: 확인 창" none "$(unstick_box "$(printf '%s\n❯ 1. Yes\n  2. No\n' "$(screen '' '' '')")")"
is "입력창: 안 보임" none "$(unstick_box '⏺ 글만 있음')"
is "입력창: 언어 설정이 없을 때도 같음" ours "$(export LC_ALL=C; unstick_box "$(small 1 "$tail3")")"

yes "claude 칸" unstick_pane_ok claude "main work /home/u/repo"
yes "판 번호로 보이는 claude 칸" unstick_pane_ok 2.1.358 "main work /home/u/repo"
no "ssh 칸" unstick_pane_ok ssh "main work /home/u/repo"
no "셸 칸" unstick_pane_ok zsh "main work /home/u/repo"
no "창 이름이 private" unstick_pane_ok claude "main private /home/u/repo"
no "세션 이름이 Private" unstick_pane_ok claude "Private work /home/u/repo"
no "폴더가 private" unstick_pane_ok claude "main work /Users/private/repo"
echo "23 14 0" > "$USAGE_CACHE_DIR/account-31"; yes "여유 있는 계정" unstick_has_room 31
echo "- 14 0" > "$USAGE_CACHE_DIR/account-31"; yes "5h 창이 안 열린 계정" unstick_has_room 31
echo "95 14 0" > "$USAGE_CACHE_DIR/account-31"; no "5h 가 찬 계정" unstick_has_room 31
echo "10 99 0" > "$USAGE_CACHE_DIR/account-31"; no "7d 가 찬 계정" unstick_has_room 31
echo "10 14 0" > "$USAGE_CACHE_DIR/account-31"; touch -t 202001010000 "$USAGE_CACHE_DIR/account-31"; no "오래 못 본 계정" unstick_has_room 31
no "모르는 계정" unstick_has_room 32
no "지금 계정을 모름" unstick_has_room ""
rm -f "$USAGE_CACHE_DIR/account-31"

if [[ -z "$REAL_TMUX" ]]; then echo "  (tmux 가 없어 건너뜀)"; return 0; fi
printf '#!/bin/sh\necho x >> "%s/tmux-calls"\nexec "%s" -L "%s" "$@"\n' "$WORK" "$REAL_TMUX" "$SOCK" > "$WORK/bin/tmux"
chmod +x "$WORK/bin/tmux"; hash -r
# 가짜 칸: 화면을 보여 주고 누른 글쇠를 적은 뒤, 빈(또는 쓰던 글이 있는) 입력창을 보여 준다.
cat > "$WORK/pane.sh" <<'P'
stty -echo -icanon min 1 2>/dev/null
cat "$1"; IFS= read -r -n 1 k; echo "$k" > "$2.key"; printf '\033[2J\033[H❯ %s' "$3"; stty echo icanon
if [ "$4" = popup ]; then stty -icanon; IFS= read -r -n 5 k; stty -echo; printf '\033[2J\033[H❯ 1. Yes\n  2. No\n'; fi   # 글을 받는 사이 확인 창이 뜬다
IFS= read -r line; echo "$line" > "$2.typed"; sleep 60
P
# 칸에서 도는 프로그램 이름이 claude 로 보이게 bash 를 그 이름으로 복사해 쓴다. 맥은 /bin/bash 의 복사본을 바로 죽이므로
# (끝 코드 137) 3.2 로 시험할 때는 복사해도 도는 다른 bash 를 찾아 칸에만 쓴다.
n=0
while read -r b; do
    n=$((n+1)); mkdir -p "$WORK/fake$n"; cp "$b" "$WORK/fake$n/claude"
    ( "$WORK/fake$n/claude" -c : ) 2>/dev/null && { ln -s "$WORK/fake$n" "$WORK/fake"; break; }
done < <(echo "$BASH"; type -ap bash)
[[ -e "$WORK/fake" ]] || echo "  복사해 쓸 bash 가 없어 칸 시험은 실패로 나온다"
mk() { "$WORK/bin/tmux" new-window -d -t t: -n "$1" "exec '$WORK/fake/${4:-claude}' '$WORK/pane.sh' '$2' '$WORK/$1' '${3:-}' '${5:-}'"; }
# 띠가 뜬 가짜 칸: 화면을 보여 주고, 들어온 줄을 적은 뒤 입력창을 비운다. slow 면 첫 Enter 를 놓쳐 글이 입력창에 남는다.
cat > "$WORK/band.sh" <<'P'
draw() { printf '\033[2J\033[H'; cat "$1"; printf '\033[%s;3H%s' "$(grep -n '^❯' "$1" | cut -d: -f1)" "$2"; }
draw "$1" ''; held=''
if [ "$3" = popup ]; then IFS= read -r -n 5 k; stty -echo; printf '\033[2J\033[H❯ 1. Yes\n  2. No\n'; fi   # 글을 받는 사이 확인 창이 뜬다
while IFS= read -r line; do
    if [ "$3" = slow ] && [ -z "$held" ]; then held="$line"; draw "$1" "$held"; continue; fi
    echo "$held$line" >> "$2.typed"; draw "$1" ''
done
P
# 낮은 칸 흉내: 글을 다 받으면 ❯ 가 사라진 접힌 입력창($3)을 그린다. stuck 이면 Enter 를 몇 번 눌러도 비지 않는다.
cat > "$WORK/small.sh" <<'P'
export LC_ALL=C; stty -echo -icanon min 1; printf '\033[2J\033[H'; cat "$1"
IFS= read -r -n "$4" text; printf '\033[2J\033[H'; cat "$3"
while IFS= read -r line; do echo "$text$line" >> "$2.typed"; [ "$5" = stuck ] || { printf '\033[2J\033[H'; cat "$1"; }; done
P
mksmall() { "$WORK/bin/tmux" new-window -d -t t: -n "$1" "exec '$WORK/fake/claude' '$WORK/small.sh' '$WORK/s-stopped.txt' '$WORK/$1' '$WORK/s-small.txt' $(printf %s "$UNSTICK_BAND_NUDGE" | wc -c | tr -d ' ') '${2:-}'"; }
screen "$s_two" '' '' > "$WORK/s-stopped.txt"; small 1 "$tail3" > "$WORK/s-small.txt"
mkband() { "$WORK/bin/tmux" new-window -d -t t: -n "$1" "exec '$WORK/fake/${3:-claude}' '$WORK/band.sh' '$2' '$WORK/$1' '${4:-}'"; }
screen '' '' "$b_wrap" > "$WORK/s-band.txt"; screen '' '' "$b_auto" > "$WORK/s-auto.txt"; screen '' '쓰던 글' "$b_plain" > "$WORK/s-draft.txt"
printf '%s\n❯ 1. Yes\n  2. No\n' "$(screen '' '' "$b_plain")" > "$WORK/s-yesno.txt"; cp "$WORK/fake/claude" "$WORK/fake/ssh"
sed 's/1\. Stop and wait for limit to reset/1. Switch to usage credits/; s/2\. Switch to usage credits/2. Stop and wait for limit to reset/' \
    "$ROOT/tests/fixtures/limit-dialog-2.1.355.txt" > "$WORK/credits-first.txt"
{ cat "$ROOT/tests/fixtures/limit-dialog-2.1.355.txt"; printf '\n그 뒤로 이어진 글\n❯ \n'; } > "$WORK/scrolled.txt"
"$WORK/bin/tmux" -f /dev/null new-session -d -s t -x 100 -y 20 'sleep 60'
mk new "$ROOT/tests/fixtures/limit-dialog-2.1.355.txt"
mk old "$ROOT/tests/fixtures/limit-dialog-old.txt"
mk draft "$ROOT/tests/fixtures/limit-dialog-2.1.355.txt" "쓰던 글"
mk newpopup "$ROOT/tests/fixtures/limit-dialog-2.1.355.txt" '' claude popup
mk credits "$WORK/credits-first.txt"
mk scrolled "$WORK/scrolled.txt"
mk private-dialog "$ROOT/tests/fixtures/limit-dialog-2.1.355.txt"
mkband band "$WORK/s-band.txt"; mkband auto "$WORK/s-auto.txt"; mkband banddraft "$WORK/s-draft.txt"; mkband yesno "$WORK/s-yesno.txt"; mkband slow "$WORK/s-band.txt" claude slow; mkband popup "$WORK/s-band.txt" claude popup
mksmall small; mksmall stuck stuck
mkband my-private "$WORK/s-band.txt"; mkband remote "$WORK/s-band.txt" ssh
sleep 1
name_of() { local p; for p in $1; do "$WORK/bin/tmux" display-message -p -t "$p" '#{window_name}'; done | sort | tr '\n' ' '; }
: > "$WORK/tmux-calls"
# launchd 가 부를 때처럼 언어 설정과 TMUX 없이 — 그때 tmux 는 -F 로 낸 탭과 한글을 _ 로 바꾼다.
found=$(export LC_ALL=C; unset TMUX; unstick_find "$WORK/bin/tmux")
is "칸을 한 번에 훑는다(tmux 호출 수)" 2 "$(grep -c x "$WORK/tmux-calls")"
is "창이 뜬 칸만 고른다" "draft new newpopup old " "$(name_of "$(grep -v band: <<<"$found")")"
is "띠가 보이는 칸을 따로 고른다(ssh·private 은 보지 않음)" "auto band banddraft popup slow small stuck yesno " "$(name_of "$(sed -n 's/^band://p' <<<"$found")")"
identify_current_account() { echo 31; }
echo "99 14 0" > "$USAGE_CACHE_DIR/account-31"; unstick_bands "$WORK/bin/tmux" "$(grep band: <<<"$found")" "$(date +%s)"
is "지금 계정이 찼으면 띠 칸에 넣지 않는다" "" "$(cat "$WORK/band.typed" 2>/dev/null)"
echo "20 14 0" > "$USAGE_CACHE_DIR/account-31"
( export LC_ALL=C; unset TMUX; cmd_unstick ) > "$WORK/unstick.log"
sleep 1
for x in band auto slow small; do is "띠 칸에 이어 가기를 넣는다($x)" "$UNSTICK_BAND_NUDGE" "$(cat "$WORK/$x.typed" 2>/dev/null)"; done
for x in banddraft yesno popup my-private remote; do is "넣지 않는다($x)" "" "$(cat "$WORK/$x.typed" 2>/dev/null)"; done
said() { grep "($1)\|Unstick: $(grep band: <<<"$found" | sed 's/^band://' | while read -r p; do [[ "$("$WORK/bin/tmux" display-message -p -t "$p" '#{window_name}')" == "$1" ]] && echo "$p "; done)" "$WORK/unstick.log"; }
for x in band slow small; do is "보낸 칸은 깨웠다고 적는다($x)" 1 "$(said "$x" | grep -c 'nudged it to continue')"; done
for x in stuck popup; do is "보내지 못한 칸은 못 깨웠다고 적는다($x)" "1 0" "$(said "$x" | grep -c 'NOT sent') $(said "$x" | grep -c 'nudged it')"; done
is "private 창에서는 고르기 창도 누르지 않는다" "" "$(cat "$WORK/private-dialog.key" 2>/dev/null)"
unstick_bands "$WORK/bin/tmux" "$(grep band: <<<"$found")" "$(date +%s)"
for x in band slow; do is "같은 계정에서는 한 번만 넣는다($x)" 1 "$(wc -l < "$WORK/$x.typed" | tr -d ' ')"; done
echo "20 14 0" > "$USAGE_CACHE_DIR/account-33"; identify_current_account() { echo 33; }
unstick_bands "$WORK/bin/tmux" "$(grep 'band:' <<<"$found")" "$(date +%s)"; sleep 1
is "다른 계정으로 옮긴 뒤 또 멈췄으면 다시 넣는다" 2 "$(wc -l < "$WORK/band.typed" | tr -d ' ')"
rm -f "$USAGE_CACHE_DIR/account-33"
is "새 판(소문자) 창에서 1번을 누른다" 1 "$(cat "$WORK/new.key" 2>/dev/null)"
is "옛 판(대문자) 창에서 1번을 누른다" 1 "$(cat "$WORK/old.key" 2>/dev/null)"
is "빈 입력창에는 이어 가기를 넣는다" "$UNSTICK_NUDGE" "$(cat "$WORK/new.typed" 2>/dev/null)"
is "글을 넣는 사이 확인 창이 뜨면 1번만 누르고 Enter 는 누르지 않는다" "1|" "$(cat "$WORK/newpopup.key" 2>/dev/null)|$(cat "$WORK/newpopup.typed" 2>/dev/null)"
is "쓰던 글이 있으면 넣지 않는다" "" "$(cat "$WORK/draft.typed" 2>/dev/null)"
is "1번이 usage credits 면 손대지 않는다" "" "$(cat "$WORK/credits.key" 2>/dev/null)"
is "지나간 창(스크롤)은 손대지 않는다" "" "$(cat "$WORK/scrolled.key" 2>/dev/null)"
"$WORK/bin/tmux" kill-server 2>/dev/null
rm -f "$WORK/bin/tmux" "$USAGE_CACHE_DIR/account-31"; hash -r
