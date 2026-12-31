# 매분 점검의 조각들.
mkdir -p "$HOME/.claude"; f="$HOME/.claude/.credentials.json"
detect_platform() { echo macos; }
read_live_store() { [[ "$1" == keychain ]] && echo "$KC_ITEM"; }
KC_ITEM='{"x":1}'
is "남은 파일이 없으면 조용하다" "" "$(warn_leftover_credentials_file)"
echo '{}' > "$f"; touch -t 202612010000 "$f"
yes "키체인 맥에 남은 파일을 알린다" grep -q 'Leftover' <<<"$(warn_leftover_credentials_file)"
is "같은 파일은 한 번만" "" "$(warn_leftover_credentials_file)"
touch -t 202612020000 "$f"
yes "파일이 다시 쓰이면 또 알린다" grep -q 'Leftover' <<<"$(warn_leftover_credentials_file)"
KC_ITEM=""; touch -t 202612030000 "$f"
is "키체인에 로그인이 없으면 그 파일이 진짜라 말하지 않는다" "" "$(warn_leftover_credentials_file)"
yes "파일은 지우지 않는다" test -f "$f"
rm -f "$f"

echo "0 5 0 0 false 0 0" > "$USAGE_CACHE_DIR/account-4"; touch -t 202612010000 "$USAGE_CACHE_DIR/account-4"
yes "오래된 캐시의 나이" test "$(usage_cache_age 4)" -gt 3600
echo "0 5 0 0 false 0 0" > "$USAGE_CACHE_DIR/account-4"
yes "방금 쓴 캐시의 나이" test "$(usage_cache_age 4)" -lt 5
is "본 적 없으면 아주 큰 값" 999999999 "$(usage_cache_age 77)"
unset -f detect_platform read_live_store
eval "$(sed -n '/^detect_platform() {/,/^}/p; /^read_live_store() {/,/^}/p' "$ROOT/ccswitch.sh")"

# 매시 할 일: 그 분을 놓쳐도 10분 안에 메우고, 두 번 하지는 않는다
T0=$(( $(date +%s) / 3600 * 3600 )); NOW=$T0
date() { if [[ "$*" == "+%s" ]]; then echo "$NOW"; else command date "$@"; fi; }
base=$(( 10#$(fmt_epoch "$T0" '+%M') )); at() { NOW=$(( T0 + $1 * 60 + ${2:-0} )); }   # 몇 분 뒤의 몇 초
m=$(( (base + 46) % 60 )); due() { hourly_due t "$m" && echo 함 || echo 안함; }
at 48;     is "처음 켠 맥은 지나간 분을 메우지 않는다" 안함 "$(due)"
at 105 59; is "그 1분 전에는 아직" 안함 "$(due)"
at 107 2;  is "처음 차례부터 놓쳐도 1분 뒤에 메운다" 함 "$(due)"
at 108;    is "메운 뒤에는 다시 하지 않는다" 안함 "$(due)"
at 166 59; is "그 분에 한다" 함 "$(due)"
at 167 58; is "한 뒤에는 다시 하지 않는다" 안함 "$(due)"
at 246;    is "오래 놓쳤으면(20분) 다음 차례를 기다린다" 안함 "$(due)"
at 286 1;  is "다음 차례에 한다" 함 "$(due)"
unset -f date at due

# 풀 점검은 cmd_tick 이 정한 대로 한다
cmd_switch_lowest() { echo 점검; }; live_login_expired() { false; }; identify_current_account() { echo ""; }
echo '{"accounts":{},"sequence":[]}' > "$SEQUENCE_FILE"
is "때가 되면(놓친 것도) 점검한다" 점검 "$(SWEEP_DUE=1 cmd_tick_pool | tail -1)"
is "아니면 하지 않는다" "" "$(SWEEP_DUE=0 cmd_tick_pool)"
unset SWEEP_DUE

# 5h 창이 막혔는지
full() { five_hour_full "$@" && echo 막힘 || echo 열림; }
is "5h 가 찼고 풀리기 전" 막힘 "$(full 90 2000 1000)"
is "아직 덜 찼다" 열림 "$(full 89 2000 1000)"
is "풀릴 때가 지났다" 열림 "$(full 100 1000 1000)"
is "5h 제한이 없는 계정(풀리는 때 0)" 열림 "$(full 0 0 1000)"
is "값을 모르면 막혔다고 하지 않는다" 열림 "$(full - "" 1000)"

# 「5h 제한 없음」 은 건드린 뒤 창이 아직 열려 있어야 할 때만 적는다
nofive() { ( mkdir -p "$FIVE_HOUR_STATE_DIR"; rm -f "$FIVE_HOUR_STATE_DIR/none-7-z@x"; echo $(( $(date +%s) - $1 )) > "$FIVE_HOUR_STATE_DIR/touched-7-z@x"
    update_no_five_hour 7 z@x "$2"; has_no_five_hour 7 z@x && echo 없음 || echo 모름 ); }
is "건드린 지 두 시간인데 창이 없으면 제한 없음" 없음 "$(nofive 7200 0)"
is "5시간이 되기 몇 분 앞이면 창이 막 닫힌 것일 수 있다" 모름 "$(nofive 17940 0)"
is "창이 보이면 제한이 있다" 모름 "$(nofive 7200 1010000)"

# 7d 가 방금 새로 채워진 계정으로는, 5h 창이 열려 있을 때만 옮긴다
( pool_eligible() { :; }; account_has_backup() { :; }; cmd_switch_to() { echo "옮김 $1"; }
  now=$(date +%s); echo '{"accounts":{"8":{"email":"a8@x"}},"sequence":[8]}' > "$SEQUENCE_FILE"
  move() { echo "$1 51 $2 $(( now - 5 )) false 0 0" > "$USAGE_CACHE_DIR/account-8"; SWEEP_DUE=0 cmd_tick_pool | grep -c '옮김 8'; }
  echo "$(move 99 $(( now + 9000 ))) $(move 40 $(( now + 9000 ))) $(move 99 $(( now - 60 )))" ) > "$WORK/fast"
is "5h 가 막힌 계정은 두고, 여유가 있거나 풀린 계정으로는 옮긴다" "0 1 1" "$(cat "$WORK/fast")"

# 초기화권 알림: 못 보낸 것은 다음 분에 다시 보낸다
relogin_tg_host() { :; }; tg_send() { [[ -f "$WORK/tg-down" ]] && return 1; echo "$1" >> "$WORK/sent"; echo 1; }
: > "$WORK/sent"; echo "12-25 ♻️ 1번" > "$RESET_CLAIM_LOG"; touch "$WORK/tg-down"
reset_claims_forward m1; is "못 보내면 보낸 것이 없다" "" "$(cat "$WORK/sent")"
mv "$WORK/tg-down" "$WORK/tg-up"; echo "12-25 ♻️ 2번" >> "$RESET_CLAIM_LOG"; reset_claims_forward m1; reset_claims_forward m1
is "다음에 못 보낸 것부터 차례로, 한 번씩만" "[m1] 12-25 ♻️ 1번|[m1] 12-25 ♻️ 2번|" "$(tr '\n' '|' < "$WORK/sent")"

# crontab 을 못 읽으면 고치지 않는다
cat > "$WORK/bin/crontab" <<'C'
#!/bin/bash
D=$(dirname "$0")/..; if [ "$1" = -l ]; then case "$(cat "$D/cron-mode")" in none) echo "crontab: no crontab for t" >&2; exit 1;; broken) echo "crontab: Operation not permitted" >&2; exit 1;; *) cat "$D/cron-tab";; esac; else cat > "$D/cron-tab"; fi
C
chmod +x "$WORK/bin/crontab"; hash -r; tab() { cat "$WORK/cron-tab"; }
echo "0 3 * * * 집-백업" > "$WORK/cron-tab"; echo ok > "$WORK/cron-mode"; ( cmd_cron_install ) > /dev/null
is "남의 줄을 두고 더한다" "1 1" "$(tab | grep -c 집-백업) $(tab | grep -cF "$CRON_MARKER")"
echo broken > "$WORK/cron-mode"; ( cmd_cron_remove ) > /dev/null 2>&1; rc=$?
is "못 읽으면 그만두고 남의 줄도 그대로다" "1 1" "$rc $(tab | grep -c 집-백업)"
echo ok > "$WORK/cron-mode"; ( cmd_cron_remove ) > /dev/null
is "지울 때도 남의 줄은 둔다" "1 0" "$(tab | grep -c 집-백업) $(tab | grep -cF "$CRON_MARKER")"
