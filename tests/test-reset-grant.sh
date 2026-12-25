# 초기화권: 언제 쓰나(reset_grant_due) · 누구를 먼저 채우나(picker) · 쓰기(claim_reset_grant, 가짜 API).
now=$(date +%s); H=3600
mkdir -p "$RESET_GRANT_DIR"
grant() { echo "full-test $2" > "$RESET_GRANT_DIR/account-$1"; }            # 번호 끝epoch
cache() { echo "0 $2 0 $3 false 0 0" > "$USAGE_CACHE_DIR/account-$1"; }      # 번호 7d 리셋epoch
row() { printf '%s\x1fa%s@x\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f0\x1f%s\x1ffalse\x1f0\x1f0\x1f0\n' "$1" "$1" "$2" "$3" "$4" "$5" "${7:-ok}" "$6"; } # 번호 5h 7d handicap adjusted 7d남은초 상태

grant 3 $((now+72*H)); cache 3 99 $((now+100*H))
yes "7d 가 차면 쓴다" reset_grant_due 3 - 99 0
no  "7d 50% 면 안 쓴다" reset_grant_due 3 - 50 0
no  "5h 가 막힌 것이면 안 쓴다" reset_grant_due 3 99 99 0
yes "handicap 상한에 닿으면 쓴다(30+70)" reset_grant_due 3 - 70 30
no  "상한 바로 아래(30+69)는 안 쓴다" reset_grant_due 3 - 69 30
no  "권이 없는 계정은 안 쓴다" reset_grant_due 4 - 99 0
grant 5 $((now+20*60)); cache 5 12 $((now+100*H))
yes "권이 30분 안에 끝나면 12% 라도 쓴다" reset_grant_due 5 - 12 0
no  "0% 면 곧 끝나도 안 쓴다" reset_grant_due 5 - 0 0
grant 5 $((now-60))
no  "끝난 권은 안 쓴다" reset_grant_due 5 - 99 0
rm -f "$RESET_GRANT_DIR/account-5"
is "포화 기준을 낮춰도(unstick) 7d 40% 에는 안 쓴다" no "$(CCSWITCH_EMERGENCY_SEVEN=40 /bin/bash -c 'source "$0/ccswitch.sh"; set +e; reset_grant_due 3 - 40 0 && echo yes || echo no' "$ROOT")"
is "포화 기준을 낮췄을 때 95% 는 쓴다" yes "$(CCSWITCH_EMERGENCY_SEVEN=95 /bin/bash -c 'source "$0/ccswitch.sh"; set +e; reset_grant_due 3 - 95 0 && echo yes || echo no' "$ROOT")"

# 자연 리셋이 권 마감보다 먼저이고 더 가까우면 아낀다
cache 3 99 $((now+19*H))
no  "19시간 뒤 저절로 리셋 · 권은 72시간 뒤 끝 → 아낀다" reset_grant_due 3 - 99 0
is  "아낀 까닭(리셋 시각)을 남긴다" $((now+19*H)) "$RESET_HOLD_AT"
yes "옮길 곳이 없으면 아끼지 않는다" reset_grant_due 3 - 99 0 0
cache 3 99 $((now+70*H))
yes "70시간 뒤 리셋이면(마감 2시간 전) 지금 쓴다" reset_grant_due 3 - 99 0

# 표 전체에서: 옮길 곳이 있으면 아끼고, 없으면 쓴다
cache 3 99 $((now+19*H))
claim_due_reset_grants simulate <<<"$(row 3 - 99 0 99 $((19*H)); row 5 - 8 0 8 $((90*H)))"
is "옮길 곳이 있으면 3번 줄은 그대로" 99 "$(awk -F$'\x1f' '$1==3{print $4}' <<<"$RESET_DATA")"
is "그래서 5번으로 간다" 5 "$(pick_from_usage_data 3 <<<"$RESET_DATA")"
claim_due_reset_grants simulate <<<"$(row 3 - 99 0 99 $((19*H)); row 5 - 100 0 100 $((90*H)))"
is "다 찼으면 3번 권을 쓴 셈 친다" 0 "$(awk -F$'\x1f' '$1==3{print $4}' <<<"$RESET_DATA")"

# 누구를 먼저 채우나
for n in 1 2 3 6 7; do grant $n $((now+72*H)); done
d=$(row 1 - 9 20 29 $((70*H)); row 2 - 1 10 11 $((127*H)); row 3 - 8 0 8 $((19*H)); row 5 - 0 0 0 $((132*H)); row 6 - 2 0 2 $((91*H)); row 7 - 5 0 5 $((154*H)))
is "지금 계정에 권이 있으면 머문다" 7 "$(pick_from_usage_data 7 <<<"$d")"
is "권이 없는 계정에 있으면: handicap 없고 리셋이 이른 3번" 3 "$(pick_from_usage_data 5 <<<"$d")"
is "3번이 빠지면 1번(리셋되고 2시간 뒤 권이 끝난다 — handicap 20 이어도)" 1 "$(pick_from_usage_data 5 <<<"$(grep -v '^3' <<<"$d")")"
is "1·3번이 빠지면 6번(2번은 handicap 이 있어 뒤)" 6 "$(pick_from_usage_data 5 <<<"$(grep -vE '^(1|3)' <<<"$d")")"
d3=$(row 3 - 12 10 22 $((18*H)); row 5 - 0 0 0 $((132*H)); row 6 - 2 0 2 $((91*H)))
is "18시간 뒤 리셋될 3번은 handicap 10 이어도 6번보다 먼저(남은 88% 가 거저 사라진다)" 3 "$(pick_from_usage_data 5 <<<"$d3")"
d3=$(row 3 - 12 10 22 $((40*H)); row 5 - 0 0 0 $((132*H)); row 6 - 2 0 2 $((91*H)))
is "리셋이 40시간 뒤면 handicap 이 없는 6번이 먼저" 6 "$(pick_from_usage_data 5 <<<"$d3")"
grant 7 $((now+10*H))
is "권이 먼저 끝나는 계정이 먼저" 7 "$(pick_from_usage_data 5 <<<"$d")"

# 쓰기 — 가짜 API. 토큰은 가짜 값이다.
read_account_credentials() { echo "{\"claudeAiOauth\":{\"accessToken\":\"FAKE\",\"expiresAt\":$(( ($(date +%s)+7200)*1000 ))}}"; }
pool_current_account() { echo 99; }
echo '{"accounts":{"3":{"email":"a3@x","organizationUuid":"org-3"}}}' > "$SEQUENCE_FILE"
cat > "$WORK/bin/curl" <<C
#!/bin/sh
cat > "$WORK/curl-in"; echo "\$@" > "$WORK/curl-args"; cat "$WORK/reply"
C
chmod +x "$WORK/bin/curl"; hash -r
grant 3 $((now+72*H)); cache 3 99 $((now+100*H)); echo '{"result":"reset","resets_left":0}' > "$WORK/reply"
yes "쓰기 성공" claim_reset_grant 3 "시험이라"
is  "캐시의 7d 를 0 으로" 0 "$(awk '{print $2}' "$USAGE_CACHE_DIR/account-3")"
no  "권 기록을 지운다" test -f "$RESET_GRANT_DIR/account-3"
yes "맞는 조직·권으로 부른다" grep -q '"grant_id":"full-test"' "$WORK/curl-args"
yes "주소에 그 계정의 조직" grep -q 'organizations/org-3/reset_rate_limits' "$WORK/curl-in"
no  "토큰이 인자(ps 에 보임)에 없다" grep -q FAKE "$WORK/curl-args"
grant 3 $((now+72*H)); cache 3 99 $((now+100*H)); echo '{"result":"already_used"}' > "$WORK/reply"
sleep() { :; }; no  "이미 쓴 권이면 실패" claim_reset_grant 3 "시험이라"; unset -f sleep
no  "이미 쓴 권은 기록에서 지운다" test -f "$RESET_GRANT_DIR/account-3"
is  "못 썼으면 캐시는 그대로" 99 "$(awk '{print $2}' "$USAGE_CACHE_DIR/account-3")"
grant 3 $((now+72*H)); echo '{"result":"reset"}' > "$WORK/reply"
no  "방금 실패했으면 10분은 다시 묻지 않는다" claim_reset_grant 3 "시험이라"

# 응답에서 권 고르기
save_reset_grant 8 '{"cedar_ember":{"eligible":true,"grants":[{"id":"fable","resets_left":1,"usable_now":true,"ends_at":"2030-01-01T00:00:00+00:00","clears":["seven_day_overage_included"]},{"id":"late","resets_left":1,"usable_now":true,"ends_at":"2030-02-01T00:00:00+00:00","clears":["seven_day"]},{"id":"soon","resets_left":1,"usable_now":true,"ends_at":"2030-01-02T00:00:00+00:00","clears":["seven_day"]},{"id":"used","resets_left":0,"usable_now":false,"ends_at":"2029-01-01T00:00:00+00:00","clears":["seven_day"]}]}}'
is "7d 를 지우고 남은 권 중 먼저 끝나는 것" "soon" "$(cut -d' ' -f1 "$RESET_GRANT_DIR/account-8")"
save_reset_grant 8 '{"cedar_ember":{"eligible":false,"ineligible_reason":"surface","grants":[]}}'
is "대상이 아니라는 응답에는 손대지 않는다" "soon" "$(cut -d' ' -f1 "$RESET_GRANT_DIR/account-8")"
save_reset_grant 8 '{"cedar_ember":{"eligible":true,"grants":[]}}'
no "권이 없다는 응답이면 지운다" test -f "$RESET_GRANT_DIR/account-8"
rm -f "$WORK/bin/curl"; hash -r

# 로그인이 권보다 먼저 끝나면 로그인 끝이 기한이다
mkdir -p "$LOGIN_EXPIRY_DIR"
grant 6 $((now+72*H)); cache 6 20 $((now+100*H)); echo $((now+20*60)) > "$LOGIN_EXPIRY_DIR/account-6"
yes "로그인이 20분 뒤 끝나면 권을 지금 쓴다" reset_grant_due 6 - 20 0
echo $((now-60)) > "$LOGIN_EXPIRY_DIR/account-6"
no  "로그인이 이미 끝났으면 쓰지 않는다" reset_grant_due 6 - 20 0
cache 6 99 $((now+19*H)); echo $((now+30*H)) > "$LOGIN_EXPIRY_DIR/account-6"
yes "리셋(19h) 뒤 로그인 끝(30h)까지가 더 짧으면 아끼지 않는다" reset_grant_due 6 - 99 0
rm -f "$LOGIN_EXPIRY_DIR/account-6" "$RESET_GRANT_DIR/account-6"

# 채우는 차례: 저절로 리셋된 뒤 권 끝까지 하루가 안 남는 계정을 앞당긴다(2026-12-22 의 실제 숫자)
/usr/bin/find "$RESET_GRANT_DIR" -type f -delete
for n in 1 2 5 6 7; do grant $n $((now+66*H)); done
R1="$(row 1 - 9 20 29 $((65*H)))"; R2="$(row 2 - 2 10 12 $((122*H)))"; R5="$(row 5 - 0 0 0 $((127*H)))"; R6="$(row 6 - 2 0 2 $((86*H)))"
is "권 끝보다 먼저 저절로 리셋되는 계정은 handicap 이 있어도 먼저 채운다" 1 "$(pick_from_usage_data 9 <<<"$R1"$'\n'"$R2"$'\n'"$R5"$'\n'"$R6")"
is "채우던 계정은 다 채울 때까지 떠나지 않는다" 7 "$(pick_from_usage_data 7 <<<"$R1"$'\n'"$R6"$'\n'"$(row 7 - 55 0 55 $((149*H)))")"
is "handicap 상한(20 + 80)에 닿으면 고르지 않는다" 6 "$(pick_from_usage_data 9 <<<"$(row 1 - 80 20 100 $((65*H)))"$'\n'"$R2"$'\n'"$R6")"
is "모두 권 끝 뒤에 리셋되면 예전처럼 handicap 이 작고 리셋이 이른 쪽" 6 "$(pick_from_usage_data 9 <<<"$R2"$'\n'"$R5"$'\n'"$R6")"
is "하루 안에 저절로 리셋될 3번은 그보다도 먼저" 3 "$(grant 3 $((now+66*H)); pick_from_usage_data 9 <<<"$R1"$'\n'"$(row 3 - 24 10 34 $((14*H)))"$'\n'"$R6")"
is "리셋 시각을 모르면 앞당기지 않는다" 6 "$(pick_from_usage_data 9 <<<"$(row 1 - 9 20 29 0)"$'\n'"$R6")"

# 맨 앞 계정이 로그인 만료면 권을 볼 것도 없이 지나간다 — 예전엔 set -u 로 정기 전환이 통째로 죽었다(sglim.github.io 세션이 찾음)
/usr/bin/find "$RESET_GRANT_DIR" -type f -delete
for mode in claim simulate; do
    is "맨 앞 계정이 nobackup 이어도 끝까지 간다($mode)" "0 2" "$( ( unset RESET_HOLD_AT RESET_DUE_WHY; claim_due_reset_grants $mode <<<"$(row 1 - 5 0 5 $((65*H)) nobackup)"$'\n'"$(row 2 - 60 0 60 $((90*H)))"; echo "$? $(wc -l <<<"$RESET_DATA" | tr -d ' ')" ) 2>&1 )"
done

# 로그인이 끝난 계정은 꽉 찼어도 요청하지 않는다(10분마다 실패 글이 텔레그램으로 갔다)
mkdir -p "$LOGIN_EXPIRY_DIR"; grant 2 $((now+60*H)); cache 2 99 $((now+110*H))
echo $((now-3600)) > "$LOGIN_EXPIRY_DIR/account-2"; no "로그인이 끝났으면 99% 여도 안 쓴다" reset_grant_due 2 - 99 0
echo revoked > "$LOGIN_EXPIRY_DIR/account-2"; no "로그인이 죽었으면(revoked) 안 쓴다" reset_grant_due 2 - 99 0
echo $((now+50*H)) > "$LOGIN_EXPIRY_DIR/account-2"; yes "로그인이 살아 있으면 쓴다" reset_grant_due 2 - 99 0
/bin/rm "$LOGIN_EXPIRY_DIR/account-2"; yes "만료 시각을 모르면 쓴다" reset_grant_due 2 - 99 0
