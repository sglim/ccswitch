# --refresh: 갱신한 순간 옛 refresh token 은 무효다 — 새 토큰을 잃으면 그 계정은 다시 로그인해야 한다.
# 가짜 claude 는 임시 폴더의 토큰을 새것으로 바꾸고, 가짜 security 는 키체인 대신 파일에 둔다.
KC="$WORK/keychain"; mkdir -p "$KC" "$BACKUP_DIR/configs" "$BACKUP_DIR/credentials"
cat > "$WORK/bin/security" <<S
#!/bin/bash
. "$ROOT/tests/fixtures/security-stdin.sh"
cmd=\$1; shift; s="" w="" a=""
while [ \$# -gt 0 ]; do case "\$1" in -s) s=\$2; shift 2;; -a) a=\$2; shift 2;; -w) if [ "\$cmd" = add-generic-password ]; then w=\$2; shift 2; else shift; fi;; *) shift;; esac; done
f="$KC/\$(printf '%s' "\$s" | shasum | cut -c1-20)"
case "\$cmd" in
  add-generic-password) printf '%s' "\$w" > "\$f";;
  find-generic-password) [ -f "\$f" ] && cat "\$f" && echo || exit 44;;
  delete-generic-password) [ -f "\$f" ] && rm -f "\$f" || exit 44;;
esac
S
cat > "$WORK/bin/claude" <<C
#!/bin/bash
# 갱신: 새 access·refresh token 을 같은 자리에 쓴다.
source "$ROOT/ccswitch.sh" >/dev/null 2>&1; set +e
echo "\$1" >> "$WORK/claude-runs"
exp=\$(( (\$(date +%s)+28800)*1000 ))
security add-generic-password -U -s "\$(dir_keychain_service "\$CLAUDE_CONFIG_DIR")" -a "\$USER" -w "{\"claudeAiOauth\":{\"accessToken\":\"NEW-AT\",\"refreshToken\":\"NEW-RT\",\"expiresAt\":\$exp,\"refreshTokenExpiresAt\":\$exp}}"
sleep "\$(cat "$WORK/claude-sleep" 2>/dev/null || echo 0)"   # 진짜도 갱신을 먼저 하고 응답을 몇 초 기다린다
C
cat > "$WORK/bin/curl" <<C
#!/bin/bash
echo x >> "$WORK/profile-calls"; n=\$(grep -c x "$WORK/profile-calls"); cat "$WORK/profile-\$n" 2>/dev/null || cat "$WORK/profile" 2>/dev/null
C
chmod +x "$WORK/bin/security" "$WORK/bin/claude" "$WORK/bin/curl"; hash -r
unset -f read_account_credentials pool_current_account
eval "$(sed -n '/^read_account_credentials() {/,/^}/p; /^pool_current_account() {/,/^}/p' "$ROOT/ccswitch.sh")"
pool_current_account() { echo 9; }
echo '{"accounts":{"2":{"email":"a2@x","uuid":"U2","organizationUuid":"O2"},"9":{"email":"a9@x","uuid":"U9","organizationUuid":"O9"}}}' > "$SEQUENCE_FILE"
echo '{}' > "$BACKUP_DIR/configs/.claude-config-2-a2@x.json"
reset2() { write_account_credentials 2 a2@x '{"claudeAiOauth":{"accessToken":"OLD-AT","refreshToken":"OLD-RT","expiresAt":1000,"refreshTokenExpiresAt":9999999999999}}'; rm -f "$WORK"/profile* "$OWNER_CACHE_FILE" "$WORK/claude-sleep" "$USAGE_CACHE_DIR/account-2"; : > "$WORK/claude-runs"; }
rt() { read_account_credentials 2 a2@x | jq -r '.claudeAiOauth.refreshToken'; }
mine='{"account":{"uuid":"U2"},"organization":{"uuid":"O2"}}'; other='{"account":{"uuid":"U7"},"organization":{"uuid":"O7"}}'

reset2; echo "$mine" > "$WORK/profile"; ( cmd_refresh 2 ) > "$WORK/out" 2>&1
is "주인이 맞으면 새 토큰을 저장한다" NEW-RT "$(rt)"
reset2; ( cmd_refresh 2 ) > "$WORK/out" 2>&1
is "주인 조회가 실패해도(429) 새 토큰을 버리지 않는다" NEW-RT "$(rt)"
reset2; : > "$WORK/profile-1"; echo "$mine" > "$WORK/profile-2"; ( cmd_refresh 2 ) > "$WORK/out" 2>&1
is "한 번 실패하면 다시 묻는다" 2 "$(grep -c x "$WORK/profile-calls")"
reset2; echo "$other" > "$WORK/profile"; ( cmd_refresh 2 ) > "$WORK/out" 2>&1
is "정말 다른 주인의 토큰은 저장하지 않는다" OLD-RT "$(rt)"
yes "그 까닭을 말한다" grep -q '주인이 이 계정이 아님' "$WORK/out"

# 겹쳐 도는 두 갱신: 뒤에 시작한 쪽이 먼저 것의 임시 폴더를 찌꺼기로 보고 지우면 토큰을 잃는다
reset2; echo "$mine" > "$WORK/profile"; echo 2 > "$WORK/claude-sleep"
( cmd_refresh 2 ) > "$WORK/out" 2>&1 & first=$!
sleep 1; ( cmd_refresh 9 ) > "$WORK/out2" 2>&1; wait "$first"
is "다른 갱신이 도는 중에 시작해도 앞의 것을 지우지 않는다" NEW-RT "$(rt)"
mkdir -p "$BACKUP_DIR/refresh.OLD"; touch -t 202001010000 "$BACKUP_DIR/refresh.OLD"
( cmd_refresh 9 ) > /dev/null 2>&1
no "오래된 찌꺼기는 치운다" test -d "$BACKUP_DIR/refresh.OLD"

# 일반 갱신은 모델을 부르지 않는다(claude doctor) — 포화 계정도, 추가 사용이 켜져 있어도 과금 없이 갱신한다
far=$(( $(date +%s) + 86400 ))
reset2; echo "$mine" > "$WORK/profile"; echo "0 100 0 $far true 5 0" > "$USAGE_CACHE_DIR/account-2"; ( cmd_refresh 2 ) > "$WORK/out" 2>&1
is "포화 계정도 갱신한다(12-22 m6 「100?」)" NEW-RT "$(rt)"
is "모델을 부르지 않는 doctor 로" doctor "$(cat "$WORK/claude-runs")"
reset2; echo "$mine" > "$WORK/profile"; echo "0 100 0 $far true 5 0" > "$USAGE_CACHE_DIR/account-2"; ( CCSWITCH_REFRESH_TOUCH=1 cmd_refresh 2 ) > "$WORK/out" 2>&1
is "터칭(claude -p)은 포화 계정을 깨우지 않는다(과금)" "" "$(cat "$WORK/claude-runs")"
reset2; echo "$mine" > "$WORK/profile"; ( CCSWITCH_REFRESH_TOUCH=1 cmd_refresh 2 ) > "$WORK/out" 2>&1
is "터칭은 모델을 부른다" -p "$(cat "$WORK/claude-runs")"

# 자동 갱신 대상: 곧 만료되고, refresh 가 살아 있고, 지금 쓰는 계정이 아닌 것
reset2
is "만료된 2번만" 2 "$(auto_refresh_targets | tr '\n' ' ' | sed 's/ $//')"
write_account_credentials 2 a2@x "{\"claudeAiOauth\":{\"accessToken\":\"A\",\"refreshToken\":\"R\",\"expiresAt\":1000,\"refreshTokenExpiresAt\":2000}}"
is "로그인이 끝난 계정은 뺀다" "" "$(auto_refresh_targets)"
rm -f "$WORK/bin/security" "$WORK/bin/claude" "$WORK/bin/curl"; hash -r
