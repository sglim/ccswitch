# 매분 점검(cmd_tick_pool)을 처음부터 끝까지 — 가짜 API·키체인으로 계정 셋을 돌린다.
E="$WORK/e2e"; mkdir -p "$E/kc" "$E/usage" "$BACKUP_DIR/configs" "$BACKUP_DIR/credentials" "$HOME/.claude"
cat > "$WORK/bin/security" <<S
#!/bin/bash
. "$ROOT/tests/fixtures/security-stdin.sh"
cmd=\$1; shift; s="" w=""
while [ \$# -gt 0 ]; do case "\$1" in -s) s=\$2; shift 2;; -a) shift 2;; -w) if [ "\$cmd" = add-generic-password ]; then w=\$2; shift 2; else shift; fi;; *) shift;; esac; done
f="$E/kc/\$(printf '%s' "\$s" | shasum | cut -c1-20)"
case "\$cmd" in add-generic-password) printf '%s' "\$w" > "\$f";; find-generic-password) [ -f "\$f" ] && cat "\$f" && echo || exit 44;; delete-generic-password) rm -f "\$f";; esac
S
# 가짜 API: 토큰 T<번호> → usage/<번호> 파일(「7d리셋까지초 7d% 남은권 권끝까지초」, 429 면 그 낱말)로 답한다.
cat > "$WORK/bin/curl" <<'C'
#!/bin/bash
E="$CC_E2E"; out="" hdr="" fmt="" auth="" url="" k=0
while [ $# -gt 0 ]; do case "$1" in -o) out=$2; shift 2;; -D) hdr=$2; shift 2;; -w) fmt=$2; shift 2;; -H) case "$2" in Authorization*) echo "토큰이 명령줄에 있다" >> "$E/leak";; esac; shift 2;; -K) k=1; shift 2;; -m|--max-time|-X|--data) shift 2;; http*) url=$1; shift;; *) shift;; esac; done
if [ $k = 1 ]; then in=$(cat); auth=$(grep -o 'Bearer [^"]*' <<<"$in"); u=$(grep -o 'https[^"]*' <<<"$in"); url=${u:-$url}; fi
n=${auth##*Bearer T}; echo "$n ${url##*/}" >> "$E/calls"; code=200
iso() { date -u -r $(( $(date +%s) + $1 )) '+%Y-%m-%dT%H:%M:%S.123456+00:00'; }
case "$url" in
  *profile*) body="{\"account\":{\"uuid\":\"U$n\"},\"organization\":{\"uuid\":\"O$n\"}}";;
  *reset_rate_limits*) [ -f "$E/raced" ] && { read -r nat pct left ends < "$E/usage/$n"; echo "$nat $(cat "$E/raced") 0 $ends" > "$E/usage/$n"; echo "$pct" > "$E/old"; cp "$E/lag" "$E/lag-left" 2>/dev/null; }; read -r nat pct left ends < "$E/usage/$n"; if [ "$left" -gt 0 ]; then echo "$nat 0 0 $ends" > "$E/usage/$n"; body='{"result":"reset","resets_left":0}'; else body='{"result":"already_used"}'; fi;;
  *usage*) read -r nat pct left ends < "$E/usage/$n"
     read -r lag 2>/dev/null < "$E/lag-left" && [ "$lag" -gt 0 ] && { pct=$(cat "$E/old"); echo $((lag-1)) > "$E/lag-left"; }
     if [ "$nat" = 429 ]; then code=429; body='{"error":{"type":"rate_limit_error"}}'
     else body="{\"five_hour\":$(cat "$E/five-$n" 2>/dev/null || echo null),\"seven_day\":{\"utilization\":$pct,\"resets_at\":\"$(iso $nat)\"},\"extra_usage\":{\"is_enabled\":false},\"limits\":[{\"group\":\"weekly\",\"kind\":\"weekly_scoped\",\"percent\":$(cat "$E/fable-$n" 2>/dev/null || echo 0),\"scope\":{\"model\":{\"display_name\":\"Fable\"}}}],\"cedar_ember\":{\"eligible\":true,\"grants\":[{\"id\":\"g$n\",\"resets_left\":$left,\"usable_now\":$([ "$left" -gt 0 ] && echo true || echo false),\"ends_at\":\"$(iso $ends)\",\"clears\":[\"seven_day\"]}]}}"; fi;;
esac
[ -n "$hdr" ] && : > "$hdr"; if [ -n "$out" ]; then printf '%s' "$body" > "$out"; else printf '%s' "$body"; fi
[ -n "$fmt" ] && printf '%s' "$code"; exit 0
C
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/osascript"; cp "$WORK/bin/osascript" "$WORK/bin/terminal-notifier"; cp "$WORK/bin/osascript" "$WORK/bin/claude"
chmod +x "$WORK"/bin/*; hash -r; export CC_E2E="$E"
H=3600
tok() { local x=$(( ($(date +%s)+20000)*1000 )); echo "{\"claudeAiOauth\":{\"accessToken\":\"T$1\",\"refreshToken\":\"R$1\",\"expiresAt\":$x,\"refreshTokenExpiresAt\":$(( x + 2000000000 ))}}"; }
cfg() { echo "{\"oauthAccount\":{\"emailAddress\":\"a$1@x\",\"accountUuid\":\"U$1\",\"organizationUuid\":\"O$1\",\"organizationName\":\"o$1\"}}"; }
setup() { # 지금계정 — 세 계정(1·2·3)을 새로 깐다
    /usr/bin/find "$USAGE_CACHE_DIR" "$RESET_GRANT_DIR" "$E/kc" "$BACKUP_DIR/five-hour" -type f -delete 2>/dev/null
    rm -f "$BACKUP_DIR"/emergency-* "$BACKUP_DIR/reset-claims.log" "$OWNER_CACHE_FILE" "$E/calls"
    echo "{\"accounts\":{\"1\":{\"email\":\"a1@x\",\"uuid\":\"U1\",\"organizationUuid\":\"O1\",\"handicap\":${HC1:-0}},\"2\":{\"email\":\"a2@x\",\"uuid\":\"U2\",\"organizationUuid\":\"O2\"},\"3\":{\"email\":\"a3@x\",\"uuid\":\"U3\",\"organizationUuid\":\"O3\"}},\"sequence\":[1,2,3],\"activeAccountNumber\":$1}" > "$SEQUENCE_FILE"
    mkdir -p "$BACKUP_DIR/five-hour"
    local n; for n in 1 2 3; do cfg $n > "$BACKUP_DIR/configs/.claude-config-$n-a$n@x.json"; write_account_credentials $n a$n@x "$(tok $n)"; date +%s > "$BACKUP_DIR/five-hour/none-$n-a$n@x"; done
    cfg $1 > "$HOME/.claude.json"; cp "$HOME/.claude.json" "$HOME/.claude/.claude.json" 2>/dev/null
    "$WORK/bin/security" add-generic-password -s "Claude Code-credentials" -a "$USER" -w "$(tok $1)"
}
u() { echo "$2 $3 $4 $5" > "$E/usage/$1"; }   # 번호 리셋까지초 7d% 남은권 권끝까지초
tick() { ( CCSWITCH_SWEEP_MINUTE=$(( (10#$(date +%M) + 30) % 60 )) cmd_tick_pool ) > "$E/log" 2>&1; }
cur() { identify_current_account; }

setup 1; u 1 $((100*H)) 99 1 $((72*H)); u 2 $((100*H)) 5 0 $((72*H)); u 3 $((120*H)) 5 0 $((72*H)); tick
is "차면(99%) 옮기지 않고 초기화권을 쓴다 — 그대로 1번" 1 "$(cur)"
is "정말 썼다(남은 권)" "$((100*H)) 0 0 $((72*H))" "$(cat "$E/usage/1")"
yes "쓴 기록을 남긴다" grep -q '♻️ Account-1' "$BACKUP_DIR/reset-claims.log"
tick
is "다음 분에는 다시 쓰지 않는다" 1 "$(grep -c reset_rate_limits "$E/calls")"

setup 1; u 1 $((100*H)) 60 1 $((72*H)); u 2 $((100*H)) 5 0 $((72*H)); u 3 $((120*H)) 5 0 $((72*H)); tick
is "안 찼으면 아무 일도 없다" "1 " "$(cur) $(grep reset_rate "$E/calls")"

setup 1; u 1 $((100*H)) 99 0 $((72*H)); u 2 $((90*H)) 5 0 $((72*H)); u 3 $((120*H)) 5 0 $((72*H)); tick
is "권이 없는데 차면 리셋이 이른 2번으로 옮긴다" 2 "$(cur)"

setup 1; u 1 $((19*H)) 99 1 $((72*H)); u 2 $((100*H)) 5 1 $((72*H)); u 3 $((120*H)) 5 0 $((72*H)); tick
is "19시간 뒤 저절로 리셋될 1번의 권은 아끼고 2번으로 옮긴다" "2 " "$(cur) $(grep reset_rate "$E/calls")"
yes "아낀다고 말한다" grep -q "keeping Account-1's reset grant" "$E/log"

setup 1; u 1 $((19*H)) 99 1 $((72*H)); u 2 $((100*H)) 100 0 $((72*H)); u 3 $((120*H)) 100 0 $((72*H)); tick
is "다른 계정이 다 찼으면 아끼지 않고 쓴다" "1 1" "$(cur) $(grep -c reset_rate_limits "$E/calls")"

HC1=20 setup 1; u 1 $((100*H)) 80 1 $((72*H)); u 2 $((100*H)) 5 0 $((72*H)); u 3 $((120*H)) 5 0 $((72*H)); tick
is "handicap 20 은 80% 에서 권을 쓴다" "1 1" "$(cur) $(grep -c reset_rate_limits "$E/calls")"
HC1=20 setup 1; u 1 $((100*H)) 80 0 $((72*H)); u 2 $((100*H)) 5 0 $((72*H)); u 3 $((120*H)) 5 0 $((72*H)); tick
is "handicap 20 은 권이 없으면 80% 에서 떠난다" 2 "$(cur)"

setup 1; u 1 $((100*H)) 30 1 $((72*H)); u 2 $((100*H)) 40 1 $((20*60)); u 3 $((120*H)) 0 1 $((20*60))
for n in 2 3; do ( fetch_account_utilization $n a$n@x ) >/dev/null 2>&1; done; tick
is "쉬는 2번(40%)의 권이 20분 뒤 끝나면 쓴다. 0% 인 3번에는 안 쓴다" "2 " "$(grep reset_rate "$E/calls" | cut -d' ' -f1 | tr '\n' ' ')"

setup 1; echo 429 > "$E/usage/1"; u 2 $((100*H)) 5 0 $((72*H)); u 3 $((120*H)) 5 0 $((72*H))
echo "0 50 0 $(( $(date +%s) + 100*H )) false 0 0" > "$USAGE_CACHE_DIR/account-1"; tick
is "방금 본 계정이 한 번 429 면 조용하다" "1 " "$(cur) $(cat "$E/log")"
touch -t "$(date -v-20M '+%Y%m%d%H%M')" "$USAGE_CACHE_DIR/account-1"; tick
yes "20분째 못 보고 있으면 말한다" grep -q 'Emergency check blind: no usage reading' "$E/log"

# 빠르게 차면 문턱을 낮춰 미리 움직인다
fast() { # 앞 7d%, 몇 초 전, 지금 7d%, 남은 권
    setup 1; u 1 $((100*H)) $3 $4 $((72*H)); u 2 $((90*H)) 5 0 $((72*H)); u 3 $((120*H)) 5 0 $((72*H))
    echo "0 $1 0 $(( $(date +%s) + 100*H )) false 0 0" > "$USAGE_CACHE_DIR/account-1"; touch -t "$(date -v-$2S '+%Y%m%d%H%M.%S')" "$USAGE_CACHE_DIR/account-1"; tick; }
fast 94 60 97 1; is "1분에 3%p 오르며 97% 면 초기화권을 쓴다" "1 0" "$(cur) $(cut -d' ' -f2 "$E/usage/1")"
fast 94 60 97 0; is "권이 없으면 97% 에서 옮긴다(지금 계정을 다시 고르지 않는다)" 2 "$(cur)"
fast 96 540 97 0; is "천천히 오르면 97% 에서는 머문다" 1 "$(cur)"
fast 40 60 60 1; is "빨라도 아직 멀면 머문다" "1 60" "$(cur) $(cut -d' ' -f2 "$E/usage/1")"
fast 90 60 95 0; is "아무리 빨라도 95% 아래로는 낮추지 않는다(95 에서 옮김)" 2 "$(cur)"
fast 88 60 94 0; is "94% 는 머문다" 1 "$(cur)"

# 5h 제한이 있는 계정(1번)은 90% 에서 떠나고, 넘긴 동안은 정기 판단도 다시 고르지 않는다
five() { # 1번의 5h%, 지금 계정, 2·3번의 7d%
    setup $2; rm -f "$BACKUP_DIR/five-hour/none-1-a1@x"
    echo "{\"utilization\":$1,\"resets_at\":\"$(date -u -r $(( $(date +%s) + 5000 )) '+%Y-%m-%dT%H:%M:%S.123456+00:00')\"}" > "$E/five-1"
    u 1 $((22*H)) 74 0 $((72*H)); u 2 $((90*H)) $3 0 $((72*H)); u 3 $((120*H)) $3 0 $((72*H)); }
sweep() { ( CCSWITCH_SWEEP_MINUTE=$(( 10#$(date +%M) )) cmd_tick_pool ) > "$E/log" 2>&1; }
five 89 1 6; tick; is "5h 89% 는 머문다" 1 "$(cur)"
five 90 1 6; tick; is "5h 90% 면 옮긴다" "2 1" "$(cur) $(grep -c 'saturated (5h=90% 7d=74%)' "$E/log")"
five 91 1 100; tick; is "나머지가 모두 찼으면 91% 여도 머문다" 1 "$(cur)"
five 40 2 6; sweep; is "주간이 곧 풀리면 5h 가 남은 계정부터 쓴다" 1 "$(cur)"
five 90 2 6; sweep; is "5h 가 90% 면 주간이 곧 풀려도 고르지 않는다" 2 "$(cur)"
rm -f "$E/five-1"

# 두 맥이 같은 때 상한에 닿는다: 다른 맥이 한발 먼저 권을 썼다(raced = 그 뒤의 7d%)
echo 1 > "$E/raced"; HC1=20 setup 1; u 1 $((100*H)) 80 1 $((72*H)); u 2 $((90*H)) 5 0 $((72*H)); u 3 $((120*H)) 5 0 $((72*H)); tick
is "다른 맥이 이미 비웠으면 그대로 머문다" "1 1" "$(cur) $(grep -c 'already used on another machine' "$E/log")"
no "«못 썼습니다» 글을 남기지 않는다" test -s "$BACKUP_DIR/reset-claims.log"
sleep() { echo "$1" >> "$E/slept"; }   # 다시 묻기 전에 기다리는 것
echo 2 > "$E/lag"; HC1=20 setup 1; u 1 $((100*H)) 80 1 $((72*H)); u 2 $((90*H)) 5 0 $((72*H)); u 3 $((120*H)) 5 0 $((72*H)); tick
is "비워진 값이 늦게 나와도(두 번은 옛 값) 기다려 다시 보고 머문다" "1 1 2" "$(cur) $(grep -c 'already used on another machine' "$E/log") $(grep -c '^5$' "$E/slept")"
no "그때도 «못 썼습니다» 글을 남기지 않는다" test -s "$BACKUP_DIR/reset-claims.log"
/bin/rm "$E/lag" "$E/lag-left"
echo 80 > "$E/raced"; HC1=20 setup 1; u 1 $((100*H)) 80 1 $((72*H)); u 2 $((90*H)) 5 0 $((72*H)); u 3 $((120*H)) 5 0 $((72*H)); tick
is "이미 썼다는데 그대로 80% 면 상한을 지켜 옮긴다" "2 1" "$(cur) $(grep -c '못 썼습니다' "$BACKUP_DIR/reset-claims.log")"
/bin/rm "$E/raced"; unset -f sleep

# 로그인이 곧 끝나는 지금 계정을 떠나 연장되게 한다(선택)
ending() { # 설정 시간, 1번 로그인 남은 시간, 2번, 3번
    setup 1; u 1 $((100*H)) 60 1 $((72*H)); u 2 $((90*H)) 5 1 $((72*H)); u 3 $((120*H)) 5 1 $((72*H)); local n h
    jq --argjson v $1 '.settings.leaveLoginHours=$v' "$SEQUENCE_FILE" > "$E/seq" && cp "$E/seq" "$SEQUENCE_FILE"
    for n in 1 2 3; do h=$2; shift; c=$(tok $n | jq -c --argjson x $(( ($(date +%s) + h*H) * 1000 )) '.claudeAiOauth.refreshTokenExpiresAt=$x'); write_account_credentials $n a$n@x "$c"; [ $n = 1 ] && "$WORK/bin/security" add-generic-password -s "Claude Code-credentials" -a "$USER" -w "$c"; done
    ( CCSWITCH_SWEEP_MINUTE=$(( 10#$(date +%M) )) cmd_tick_pool ) > "$E/log" 2>&1; }
ending 24 20 500 500; is "로그인이 20시간 남은 지금 계정을 정기 점검 때 떠난다(권은 쓰지 않는다)" "2 " "$(cur) $(grep reset_rate "$E/calls")"
ending 0 20 500 500; is "설정이 없으면 예전처럼 머문다" 1 "$(cur)"
ending 24 30 500 500; is "30시간 남았으면 아직 머문다" 1 "$(cur)"
ending 24 20 10 500; is "옮길 곳도 로그인이 넉넉한 계정으로" 3 "$(cur)"
ending 24 20 10 10; is "모두 곧 끝나면 그대로 둔다" 1 "$(cur)"

# Fable 지키기: 7d 는 남았는데 Fable 이 먼저 찬다
fb() { # 켬(true/false) 1번앞Fable 1번Fable 2번Fable 3번Fable [1번 7d%]
    setup 1; u 1 $((100*H)) ${6:-60} 1 $((72*H)); u 2 $((90*H)) 5 1 $((72*H)); u 3 $((120*H)) 5 0 $((72*H)); rm -f "$FABLE_USED_FILE"
    jq --argjson g $1 '.settings.fableGuard=$g' "$SEQUENCE_FILE" > "$E/seq" && cp "$E/seq" "$SEQUENCE_FILE"
    echo $3 > "$E/fable-1"; echo $4 > "$E/fable-2"; echo $5 > "$E/fable-3"; local n
    for n in 2 3; do ( fetch_account_utilization $n a$n@x ) >/dev/null 2>&1; done
    echo "0 ${6:-60} 0 $(( $(date +%s) + 100*H )) false 0 $2" > "$USAGE_CACHE_DIR/account-1"; touch -t "$(date -v-60S '+%Y%m%d%H%M.%S')" "$USAGE_CACHE_DIR/account-1"; tick; }
fb true 93 95 0 0; is "Fable 이 분당 2%p 오르며 95% 면 Fable 이 남은 계정으로 옮긴다(권은 쓰지 않는다)" "2 " "$(cur) $(grep reset_rate "$E/calls")"
fb false 93 99 0 0; is "끄면(기본) 예전 그대로 머문다" "1 " "$(cur) $(cat "$E/log")"
fb true 93 95 99 0; is "Fable 이 찬 2번은 건너뛰고 3번으로" 3 "$(cur)"
fb true 93 95 99 99; is "Fable 이 남은 계정이 없으면 머문다" "1 " "$(cur) $(cat "$E/log")"
fb true 99 99 0 0; is "Fable 을 안 쓰는 중이면(오르지 않음) 머문다" 1 "$(cur)"
fb true 60 62 0 0; is "아직 멀면 머문다" 1 "$(cur)"
fb true 93 95 0 0; ( CCSWITCH_SWEEP_MINUTE=$(( 10#$(date +%M) )) cmd_tick_pool ) > "$E/log" 2>&1; is "옮긴 뒤 정기 점검이 와도 되돌아가지 않는다" 2 "$(cur)"
rm -f "$E"/fable-* "$FABLE_USED_FILE"

# 조회가 막힌 동안 상태줄이 적은 값(live-usage/<7d 리셋>)으로 본다
blocked() { # 마지막으로 본 7d%, 몇 분 전, 상태줄 값, [리셋이 다르면 1]
    setup 1; echo 429 > "$E/usage/1"; u 2 $((90*H)) 5 0 $((72*H)); u 3 $((120*H)) 5 0 $((72*H)); R=$(( $(date +%s) + 100*H ))
    echo "0 $1 0 $R false 0 0" > "$USAGE_CACHE_DIR/account-1"; touch -t "$(date -v-$2M '+%Y%m%d%H%M.%S')" "$USAGE_CACHE_DIR/account-1"
    rm -rf "$LIVE_USAGE_DIR"; mkdir -p "$LIVE_USAGE_DIR"; echo "$3" > "$LIVE_USAGE_DIR/$(( R + ${4:-0} * H ))"; }
blocked 92 12 "- 99"; tick
is "상태줄이 99% 라면 조회 없이도 옮긴다" "2 1" "$(cur) $(grep -c 'saturated (5h=0% 7d=99%)' "$E/log")"
blocked 92 12 "- 95"; tick
is "95% 면 그대로 두고, 봤으니 못 본다는 말도 없다" "1  95" "$(cur) $(cat "$E/log") $(awk '{print $2}' "$USAGE_CACHE_DIR/account-1")"
blocked 0 12 "- 99"; tick
is "초기화권을 쓴 뒤 옛 세션이 적은 99% 는 믿지 않는다" "1 0" "$(cur) $(awk '{print $2}' "$USAGE_CACHE_DIR/account-1")"
blocked 92 12 "- 91"; tick
is "1 낮은 것은 반올림 차이다 — 본 것으로 치고 높은 쪽을 쓴다" "1  92" "$(cur) $(cat "$E/log") $(awk '{print $2}' "$USAGE_CACHE_DIR/account-1")"
blocked 92 12 "- 40"; tick
is "마지막으로 본 것보다 낮은 값은 옛것이다" "1 92" "$(cur) $(awk '{print $2}' "$USAGE_CACHE_DIR/account-1")"
blocked 92 12 "- 99" 7; tick
is "리셋 시각이 다르면 다른 계정 것이다" "1 1" "$(cur) $(grep -c 'check blind' "$E/log")"
blocked 92 12 "- 99"; touch -t "$(date -v-5M '+%Y%m%d%H%M')" "$LIVE_USAGE_DIR/$R"; tick
is "3분 넘은 값은 쓰지 않는다" 1 "$(cur)"
blocked 92 12 "- 99"; echo "0 5 0 $R false 0 0" > "$USAGE_CACHE_DIR/account-3"; tick
is "리셋 시각이 같은 계정이 둘이면 쓰지 않는다" 1 "$(cur)"
blocked 92 12 "깨진 줄"; tick
is "깨진 줄은 쓰지 않는다" 1 "$(cur)"

# 정기 점검 때 지금 계정만 429 — 상태줄 값이 있으면 실측으로 치고, 없으면 예전처럼 추정치다
gone() { ( CCSWITCH_SWEEP_MINUTE=$(( 10#$(date +%M) )) cmd_tick_pool ) > "$E/log" 2>&1; }
blocked 60 12 "- 61"; echo 429 > "$E/usage/2"; echo 429 > "$E/usage/3"; for n in 2 3; do echo "0 5 0 $(( $(date +%s) + 90*H )) false 0 0" > "$USAGE_CACHE_DIR/account-$n"; done; gone
is "상태줄로 본 멀쩡한 계정을 두고 추정치뿐인 계정으로 옮기지 않는다" "1 1 0" "$(cur) $(grep -cE '^\* +1 .* 61 ' "$E/log") $(grep -cE '^\* +1 .*61\?' "$E/log")"
blocked 60 12 "- 61"; rm -f "$LIVE_USAGE_DIR"/*; gone
is "상태줄 값도 없고 12분 전에 본 것이면 추정치(60?)" 1 "$(grep -cE '^. +1 .*60\?' "$E/log")"
blocked 60 4 "- 61"; rm -f "$LIVE_USAGE_DIR"/*; echo 429 > "$E/usage/2"; echo "0 5 0 $(( $(date +%s) + 90*H )) false 0 0" > "$USAGE_CACHE_DIR/account-2"; echo 429 > "$E/usage/3"; gone
is "4분 전에 본 멀쩡한 지금 계정을 두고 추정치뿐인 계정으로 옮기지 않는다" "1 0" "$(cur) $(grep -cE '^. +1 .*60\?' "$E/log")"
blocked 60 12 "- 61"; rm -f "$LIVE_USAGE_DIR"/* "$USAGE_CACHE_DIR/account-1"; gone
is "429 인데 캐시도 없으면 옮기지 않고 멈춘다" "1 1" "$(cur) $(grep -c 'Aborted: rate-limited' "$E/log")"

# 1번의 로그인이 끝난 채 정기 점검이 온다(권이 하나도 없는 판)
setup 2; u 1 $((100*H)) 5 0 $((72*H)); u 2 $((100*H)) 60 0 $((72*H)); u 3 $((83*H)) 5 0 $((72*H)); write_account_credentials 1 a1@x ""
( unset RESET_HOLD_AT RESET_DUE_WHY; CCSWITCH_SWEEP_MINUTE=$(( 10#$(date +%M) )) cmd_tick_pool ) > "$E/log" 2>&1
is "맨 앞 계정의 로그인이 끝났어도 정기 전환이 된다" "3 0" "$(cur) $(grep -c 'unbound' "$E/log")"

# 등록하지 않은 계정(9번)으로 로그인해 둔 것을 전환이 지우지 않는다
kc() { "$WORK/bin/security" add-generic-password -s "Claude Code-credentials" -a "$USER" -w "$1"; }
rt() { jq -r .claudeAiOauth.refreshToken; }
live() { "$WORK/bin/security" find-generic-password -s "Claude Code-credentials" -a "$USER" -w | rt; }
sweep() { ( CCSWITCH_SWEEP_MINUTE=$(( 10#$(date +%M) )) cmd_tick_pool ) > "$E/log" 2>&1; }
newer() { tok $1 | jq -c '.claudeAiOauth.expiresAt+=9000000'; }
stranger() { # 설정 파일이 말하는 계정
    setup 1; u 1 $((100*H)) ${2:-50} 0 $((72*H)); u 2 $((90*H)) 5 0 $((72*H)); u 3 $((120*H)) 5 0 $((72*H)); u 9 $((99*H)) 1 0 $((72*H))
    cfg $1 > "$HOME/.claude.json"; cp "$HOME/.claude.json" "$HOME/.claude/.claude.json"; kc "$(newer 9)"; }
stranger 9; sweep
is "등록 안 된 계정으로 /login 한 뒤 정기 점검이 와도 그 로그인이 남는다" "R9 1" "$(live) $(grep -c '전환하지 않는다' "$E/log")"
( cmd_switch_to 2 ) > "$E/log" 2>&1
is "손으로 옮겨도 멈추고 등록하라고 말한다" "R9 1" "$(live) $(grep -c -- '--add-account' "$E/log")"
stranger 1; ( cmd_switch_to 2 ) > "$E/log" 2>&1
is "설정 파일이 1번이라 해도 남의 토큰을 1번 칸에 덮지 않는다" "R1 R9" "$(read_account_credentials 1 a1@x | rt) $(live)"
stranger 1 99; tick; : > "$E/calls"; tick
is "그 상태로 1번이 차도 매분 전 계정을 조회하지 않는다" "0" "$(grep -c '^[23] ' "$E/calls")"
stranger 9; kc ""; rm -f "$E/kc"/*; ( cmd_switch_to 2 ) > "$E/log" 2>&1
is "로그아웃한 뒤에는 옮긴다" R2 "$(live)"
stranger 9; kc "$(newer 9 | jq -c '.claudeAiOauth.refreshTokenExpiresAt=1000')"; ( cmd_switch_to 2 ) > "$E/log" 2>&1
is "이미 만료된 로그인이면 잃을 것이 없어 옮긴다" R2 "$(live)"
# 토큰이 만료되면 주인 조회가 안 된다(빈 accessToken 으로 흉내)
stranger 1; kc "$(tok 1 | jq -c '.claudeAiOauth|=(.refreshToken="Rold"|.accessToken=""|.expiresAt=1000)')"; ( cmd_switch_to 2 ) > "$E/log" 2>&1
is "백업에 더 새것이 있는 옛 토큰은 막지 않는다" "R1 R2" "$(read_account_credentials 1 a1@x | rt) $(live)"
stranger 1; kc "$(newer 1 | jq -c '.claudeAiOauth|=(.refreshToken="Rnew"|.accessToken="")')"; ( cmd_switch_to 2 ) > "$E/log" 2>&1
is "주인을 못 알아낸 새 토큰은 예전처럼 설정 파일의 칸에 담고 옮긴다" "Rnew R2" "$(read_account_credentials 1 a1@x | rt) $(live)"

# 비워진 로그인 — Claude Code 는 refresh token 이 거절되면 토큰을 빈 문자열로 비운다. 만료 시각도 해시도 없어 멀쩡한 줄 알았다(2026-12-23).
BLANK='{"claudeAiOauth":{"accessToken":"","refreshToken":"","expiresAt":0,"refreshTokenExpiresAt":0}}'
blank_live() { setup 1; u 1 $((100*H)) 40 0 $((72*H)); u 2 $((90*H)) 5 0 $((72*H)); u 3 $((120*H)) 5 0 $((72*H)); "$WORK/bin/security" add-generic-password -s "Claude Code-credentials" -a "$USER" -w "$BLANK"; }
blank_live; tick
is "지금 계정의 로그인이 비워지면 매분 점검이 바로 옮긴다" "2 1" "$(cur) $(grep -c 'Login expired: Account-1' "$E/log")"
is "비워진 값이 백업 칸을 덮지 않는다" R1 "$(read_account_credentials 1 a1@x | jq -r .claudeAiOauth.refreshToken)"
blank_live; write_account_credentials 1 a1@x "$(tok 1 | jq -c '.claudeAiOauth.expiresAt=1000')"; tick
is "백업 칸의 access 까지 만료됐어도 옮긴다" 2 "$(cur)"
blank_live; write_account_credentials 2 a2@x "$BLANK"; tick
is "칸이 비워진 계정으로는 옮기지 않는다" 3 "$(cur)"
is "refresh token 칸이 아예 없는 옛 자격증명은 죽은 것으로 보지 않는다" 1 "$(refresh_expired '{"claudeAiOauth":{"accessToken":"A"}}'; echo $?)"
is "토큰을 명령줄로 넘기지 않는다(ps 에 보인다)" 0 "$(cat "$E/leak" 2>/dev/null | wc -l | tr -d ' ')"
# 리셋 직전에만 handicap 을 낮춘다(.settings.handicapRelease = 남겨 둘 %p)
M=60
rel() { # <지금 계정> <1번 리셋까지 초> <1번 7d> [handicap] — 1번이 handicap 계정
    HC1=${4:-10} setup $1; rm -f "$HANDICAP_RELEASE_DIR"/*; jq '.settings.handicapRelease=3' "$SEQUENCE_FILE" > "$E/seq" && cat "$E/seq" > "$SEQUENCE_FILE"
    u 1 $2 $3 0 $((72*H)); u 2 $((6*H)) 5 0 $((72*H)); u 3 $((120*H)) 5 0 $((72*H))
    for n in 1 2 3; do ( fetch_account_utilization $n a$n@x ) >/dev/null 2>&1; done; : > "$E/calls"
}
aged() { touch -t "$(date -v-$2S '+%Y%m%d%H%M.%S')" "$USAGE_CACHE_DIR/account-$1"; }
rel 1 $((50*M)) 93; tick; is "리셋 50분 전이면 원래 상한(90%)을 넘겨도 머문다" 1 "$(cur)"
rel 1 $((70*M)) 90; tick; is "70분 전이면 아직 90% 에서 떠난다" 2 "$(cur)"
rel 1 $((110*M)) 80 20; tick; is "handicap 20 은 두 시간 전부터 낮춘다" 1 "$(cur)"
rel 1 $((130*M)) 80 20; tick; is "그보다 앞이면 80% 에서 떠난다" 2 "$(cur)"
rel 1 $((50*M)) 97; tick; is "3%p 를 남기고 97% 에서 떠난다" 2 "$(cur)"
u 1 $((49*M)) 96 0 $((72*H)); ( fetch_account_utilization 1 a1@x ) > /dev/null 2>&1; tick; tick
is "한 번 떠나면 그 리셋까지 돌아오지 않는다" 2 "$(cur)"
( cmd_switch_lowest ) > "$E/log" 2>&1; is "정기 점검도 다시 데려오지 않는다" 2 "$(cur)"
u 1 $((168*H)) 0 0 $((72*H)); ( fetch_account_utilization 1 a1@x ) > /dev/null 2>&1
is "리셋되면 원래 handicap 이다" 10 "$(handicap_now 1 10 "$(awk '{print $4}' "$USAGE_CACHE_DIR/account-1")")"
rel 2 $((50*M)) 90; tick; is "90% 에서 떠났던 계정이 풀리면 정기 점검 전에 돌아온다" "1 1" "$(cur) $(grep -c 'Handicap release: Account-1' "$E/log")"
rel 2 $((70*M)) 90; tick; is "풀리기 전에는 돌아오지 않고 조회도 하지 않는다" "2 0" "$(cur) $(grep -c '^1 ' "$E/calls")"
rel 2 $((50*M)) 90; u 1 $((50*M)) 98 0 $((72*H)); tick; is "캐시는 90% 여도 지금 98% 면 돌아오지 않는다" "2 0" "$(cur) $(grep -c '^3 ' "$E/calls")"
rel 2 $((50*M)) 90; echo 429 > "$E/usage/1"; tick; is "지금 값을 못 보면 돌아오지 않는다" 2 "$(cur)"
u 1 $((50*M)) 90 0 $((72*H)); tick; is "다음 분에 보이면 돌아온다" 1 "$(cur)"
rel 2 $((50*M)) 90; write_account_credentials 1 a1@x "$(tok 1 | jq -c '.claudeAiOauth.refreshTokenExpiresAt=1000')"; tick; : > "$E/calls"; tick
is "옮길 수 없는 계정이면 매분 모든 계정을 다시 조회하지 않는다" "2 0" "$(cur) $(grep -c '^3 ' "$E/calls")"
rel 1 $((50*M)) 93; aged 1 100; echo 429 > "$E/usage/1"; tick; is "1분 남짓 못 본 것은 괜찮다" 1 "$(cur)"
rel 1 $((50*M)) 93; aged 1 240; echo 429 > "$E/usage/1"; tick; is "3분 넘게 못 보면 원래 상한 위에서는 떠난다" 2 "$(cur)"
u 1 $((49*M)) 93 0 $((72*H)); ( fetch_account_utilization 1 a1@x ) > /dev/null 2>&1; tick; is "그 뒤 다시 보여도 돌아오지 않는다" 2 "$(cur)"
rel 1 $((50*M)) 93; r=$(awk '{print $4}' "$USAGE_CACHE_DIR/account-1"); now3=$(handicap_now 1 10 "$r"); aged 1 240
is "오래된 값으로는 낮추지 않는다" "3 10" "$now3 $(handicap_now 1 10 "$r")"
rel 1 $((50*M)) 80; aged 1 240; echo 429 > "$E/usage/1"; tick; is "원래 상한 아래면 못 봐도 예전처럼 머문다" 1 "$(cur)"
rel 1 $((50*M)) 92; aged 1 60; u 1 $((50*M)) 95 0 $((72*H)); tick; is "1분에 3%p 씩 차면 97% 를 기다리지 않는다" 2 "$(cur)"
HC1=10 setup 1; rm -f "$HANDICAP_RELEASE_DIR"/*; u 1 $((50*M)) 90 0 $((72*H)); u 2 $((6*H)) 5 0 $((72*H)); u 3 $((120*H)) 5 0 $((72*H)); tick; tick
is "설정하지 않은 맥은 예전 그대로다" "2 0" "$(cur) $(grep -c 'Handicap release' "$E/log")"
for x in security curl osascript terminal-notifier claude; do rm -f "$WORK/bin/$x"; done; hash -r; unset CC_E2E
