# 로그인을 잃지 않는다 — 갱신한 순간 옛 refresh token 은 죽고, 다시 로그인해야만 되살아난다(2026-12-22 sglim.github.io 세션이 찾은 길들).
# 가짜 security 는 경우마다 새 폴더에 두고, 그 폴더에 locked 가 있으면 잠긴 키체인처럼 모두 실패한다(live-ro 면 live 항목 쓰기만 실패).
# 가짜 claude 는 임시 폴더의 토큰을 R<번호> → R<번호>x 로 회전시킨다.
mkdir -p "$BACKUP_DIR/configs" "$BACKUP_DIR/credentials" "$HOME/.claude"
cat > "$WORK/bin/security" <<S
#!/bin/bash
. "$ROOT/tests/fixtures/security-stdin.sh"
K=\$(cat "$WORK/case")
[ -f "\$K/locked" ] && exit 36
cmd=\$1; shift; s="" w=""
while [ \$# -gt 0 ]; do case "\$1" in -s) s=\$2; shift 2;; -a) shift 2;; -w) if [ "\$cmd" = add-generic-password ]; then w=\$2; shift 2; else shift; fi;; *) shift;; esac; done
[ "\$cmd\$s" = "add-generic-passwordClaude Code-credentials" ] && [ -f "\$K/live-ro" ] && exit 36
f="\$K/kc-\$(printf '%s' "\$s" | shasum | cut -c1-20)"
[ "\$cmd\$s" = "add-generic-passwordClaude Code-credentials" ] && [ -f "\$K/live-hook" ] && { mv "\$K/live-hook" "\$K/live-hook.done"; printf '%s' "\$w" > "\$f"; bash "\$K/live-hook.done" & command sleep 1; exit 0; }
case "\$cmd" in add-generic-password) printf '%s' "\$w" > "\$f";; find-generic-password) [ -f "\$f" ] && cat "\$f" && echo || exit 44;; delete-generic-password) /bin/rm -f "\$f";; esac
S
cat > "$WORK/bin/claude" <<C
#!/bin/bash
source "$ROOT/ccswitch.sh" >/dev/null 2>&1; set +e
K=\$(cat "$WORK/case")
[ -f "\$K/before" ] && K="\$K" bash "\$K/before"
if [ "\$1" = auth ]; then new='LOGIN'; else new=\$(read_temp_credential "\$CLAUDE_CONFIG_DIR" | jq -r .claudeAiOauth.refreshToken)x; fi
j="{\"claudeAiOauth\":{\"accessToken\":\"A\$new\",\"refreshToken\":\"\$new\",\"expiresAt\":\$(( (\$(date +%s)+28800)*1000 )),\"refreshTokenExpiresAt\":9999999999999}}"
security add-generic-password -U -s "\$(dir_keychain_service "\$CLAUDE_CONFIG_DIR")" -a "\$USER" -w "\$j" || printf '%s' "\$j" > "\$CLAUDE_CONFIG_DIR/.credentials.json"
[ -f "\$K/hook" ] && K="\$K" bash "\$K/hook" "\$new"
exit 0
C
printf '#!/bin/sh\ncat "$(cat "%s/case")/profile" 2>/dev/null\n' "$WORK" > "$WORK/bin/curl"
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/osascript"; cp "$WORK/bin/osascript" "$WORK/bin/terminal-notifier"
chmod +x "$WORK"/bin/*; hash -r
sleep() { command sleep "$(awk -v s="$1" 'BEGIN{print s/50}')"; }   # 다시 묻는 사이의 쉼을 줄인다

tk() { echo "{\"claudeAiOauth\":{\"accessToken\":\"A$1\",\"refreshToken\":\"$1\",\"expiresAt\":${2:-1000},\"refreshTokenExpiresAt\":9999999999999}}"; }
conf() { echo "{\"oauthAccount\":{\"emailAddress\":\"a$1@x\",\"accountUuid\":\"U$1\",\"organizationUuid\":\"${2:-O$1}\",\"organizationName\":\"o$1\"}}"; }
LIVE="Claude Code-credentials"; far=$(( ($(date +%s)+20000)*1000 )); case_no=0
kset() { "$WORK/bin/security" add-generic-password -s "$1" -a "$USER" -w "$2"; }
kget() { "$WORK/bin/security" find-generic-password -s "$1" -a "$USER" -w 2>/dev/null; }
rt() { jq -r .claudeAiOauth.refreshToken; }
slot() { read_account_credentials "$1" "a$1@x" | rt; }
count() { /usr/bin/find "$BACKUP_DIR" -maxdepth 1 -name "$1" | wc -l | tr -d ' '; }   # BACKUP_DIR 에 남은 임시 폴더·잠금 수
begin() { # 지금 1번, 쉬는 2·3번(access 만료). 키체인·칸은 경우마다 새것이고, 앞 경우의 임시 폴더는 옆으로 치운다
    case_no=$((case_no+1)); K="$WORK/case-$case_no"; mkdir -p "$K/old"; echo "$K" > "$WORK/case"; export K
    /usr/bin/find "$BACKUP_DIR" -maxdepth 1 \( -name 'refresh*' -o -name 'relogin.*' -o -name 'lock.*' -o -name 'owner-cache*' \) -exec /bin/mv {} "$K/old/" \;
    /usr/bin/find "$BACKUP_DIR/credentials" -type f -exec /bin/mv {} "$K/old/" \;
    local n; for n in 1 2 3; do write_account_credentials $n a$n@x "$(tk R$n)"; conf $n > "$BACKUP_DIR/configs/.claude-config-$n-a$n@x.json"; done
    echo '{"accounts":{"1":{"email":"a1@x","uuid":"U1","organizationUuid":"O1"},"2":{"email":"a2@x","uuid":"U2","organizationUuid":"O2"},"3":{"email":"a3@x","uuid":"U3","organizationUuid":"O3"}},"sequence":[1,2,3],"activeAccountNumber":1}' > "$SEQUENCE_FILE"
    conf 1 > "$HOME/.claude.json"; kset "$LIVE" "$(tk R1 $far)"
}
cc() { /bin/bash "$ROOT/ccswitch.sh" "$@"; }   # 다른 프로세스로 — 잠금은 프로세스끼리 거는 것이라
until_file() { local i; for i in $(seq 1 200); do [ -f "$1" ] && return; command sleep 0.05; done; }
owner2='{"account":{"uuid":"U2"},"organization":{"uuid":"O2"}}'

# 키체인이 잠긴 세션(ssh)
begin; touch "$K/locked"; cc --refresh 2 > "$K/out" 2>&1; rc=$?
is "키체인이 잠겨도 갱신한 토큰을 파일에 담는다" "0 R2x" "$rc $(slot 2)"
/bin/rm "$K/locked"
is "키체인이 열리면 더 새 파일을 읽고 키체인에 옮긴다(옛 키체인 값으로 덮지 않는다)" "R2x R2x" "$(slot 2) $(kget 'Claude Code-Account-2-a2@x' | rt)"
begin; echo "$owner2" > "$K/profile"; touch "$K/locked"; cc --relogin 2 > "$K/out" 2>&1; /bin/rm "$K/locked"
is "ssh 에서 다시 로그인한 것이 키체인이 열린 뒤에도 남는다" "LOGIN 1" "$(slot 2) $(grep -c '✅ Account-2' "$K/out")"
begin; : > "$BACKUP_DIR/credentials/.claude-credentials-2-a2@x.json"
is "파일이 비어 있으면 키체인이 이긴다" R2 "$(slot 2)"

# 갱신이 끊길 때
for sig in TERM INT; do
    begin; echo 'touch "$K/rotated"; exec sleep 3' > "$K/hook"
    # INT 는 배경 작업에서 무시되므로 perl 로 되살려 띄운다
    perl -e '$SIG{INT}="DEFAULT"; exec @ARGV' /bin/bash "$ROOT/ccswitch.sh" --refresh 2 > "$K/out" 2>&1 & p=$!
    until_file "$K/rotated"; kill -$sig $p; wait $p 2>/dev/null
    is "갱신 도중 $sig 로 끊겨도 새 토큰을 칸에 담고 임시 폴더를 지운다" "R2x 0" "$(slot 2) $(count 'refresh.*')"
done
begin; D="$BACKUP_DIR/refresh.KILLED"; mkdir "$D"; echo "2 a2@x" > "$D/account"; tk R2x $far > "$D/.credentials.json"; touch -t 202001010000 "$D"; cc --refresh 1 > /dev/null 2>&1
is "강제로 죽은(KILL) 갱신이 남긴 새 토큰도 다음 갱신이 담는다" "R2x 0" "$(slot 2) $(count 'refresh.*')"
begin; touch "$K/locked"; chmod 500 "$BACKUP_DIR/credentials"; cc --refresh 2 > "$K/out" 2>&1; chmod 700 "$BACKUP_DIR/credentials"; /bin/rm "$K/locked"
is "칸에 못 쓰면 임시 폴더를 남기고 그렇게 말한다" "1 1" "$(count 'refresh.*') $(grep -c '저장하지 못함' "$K/out")"
touch -t 202001010000 "$BACKUP_DIR"/refresh.*; cc --refresh 1 > /dev/null 2>&1
is "다음 갱신이 그것을 담는다" R2x "$(slot 2)"

# 갱신과 전환이 겹칠 때
begin; echo "[ \"\$1\" = R2x ] && /bin/bash '$ROOT/ccswitch.sh' --switch-to 3 > \"\$K/sw\" 2>&1; true" > "$K/hook"; cc --refresh > "$K/out" 2>&1
is "2번을 갱신하는 사이 3번으로 옮기면 3번은 갱신하지 않는다 — live 와 칸이 같다" "R3 R3 R2x" "$(kget "$LIVE" | rt) $(slot 3) $(slot 2)"
begin; echo "( /bin/bash '$ROOT/ccswitch.sh' --switch-to 2; touch \"\$K/sw-done\" ) > \"\$K/sw\" 2>&1 & exec sleep 2" > "$K/hook"; cc --refresh 2 > "$K/out" 2>&1; until_file "$K/sw-done"
is "갱신 중인 계정으로 옮기면 끝나기를 기다려 새 토큰을 쓴다" "R2x R2x" "$(kget "$LIVE" | rt) $(slot 2)"
is "잠금을 남기지 않는다" 0 "$(count 'lock.*')"
begin; mkdir "$BACKUP_DIR/lock.account-2"; echo 999999 > "$BACKUP_DIR/lock.account-2/pid"; cc --refresh 2 > "$K/out" 2>&1
is "주인이 죽은 잠금은 치운다" R2x "$(slot 2)"
begin; mkdir "$BACKUP_DIR/lock.account-2"; echo $$ > "$BACKUP_DIR/lock.account-2/pid"; cc --refresh 2 > "$K/out" 2>&1
is "남이 쓰는 중이면 갱신을 건너뛴다" "R2 1" "$(slot 2) $(grep -c '쓰는 중 — 건너뜀' "$K/out")"

begin; echo 'kill -TERM "$(cat "$K/cc-pid")"; exec sleep 1' > "$K/before"
perl -e 'open F,">$ENV{K}/cc-pid"; print F $$; close F; exec @ARGV' /bin/bash "$ROOT/ccswitch.sh" --refresh 2 > "$K/out" 2>&1
is "갱신 요청이 가는 중(회전 전)에 TERM 이 와도 끝난 뒤에 담는다" "R2x 0" "$(slot 2) $(count 'refresh.*')"
begin; mkdir "$BACKUP_DIR/lock.account-2"; echo 999999 > "$BACKUP_DIR/lock.account-2/pid"; : > "$K/in"
for i in 1 2 3 4 5 6; do /bin/bash -c "source '$ROOT/ccswitch.sh'; set +e; while [ ! -f '$K/go' ]; do :; done; acct_lock 2 0 && { echo x >> '$K/in'; command sleep 1; }" 2>/dev/null & done; command sleep 0.6; touch "$K/go"; wait
is "죽은 잠금을 여럿이 함께 치워도 하나만 들어간다" 1 "$(grep -c x "$K/in")"
begin; ( tui() { ( perform_switch 2 ) > "$K/out" 2>&1; }; echo '{}' > "$BACKUP_DIR/configs/.claude-config-2-a2@x.json"; tui )
is "오래 떠 있는 프로세스(TUI)에서 전환이 실패해도 잠금을 남기지 않는다" "0 1" "$(count 'lock.*') $(grep -c '^Error' "$K/out")"
begin; cat > "$K/live-hook" <<H
/bin/bash '$ROOT/ccswitch.sh' --switch-to 3 > "$K/sw" 2>&1; touch "$K/sw-done"
H
cc --switch-to 2 > "$K/out" 2>&1; until_file "$K/sw-done"
who3() { jq -r .oauthAccount.emailAddress "$HOME/.claude.json"; }
is "전환 둘이 겹치면 차례로 한다 — 로그인과 설정이 같은 계정이다" "R3 a3@x 1" "$(kget "$LIVE" | rt) $(who3) $(grep -c '^Switched' "$K/sw")"
begin; chmod 500 "$BACKUP_DIR"; ( perform_switch 2 ) > "$K/out" 2>&1; chmod 700 "$BACKUP_DIR"
is "잠금을 만들 수 없으면(디스크) «갱신 중» 이라 하지 않는다" "1 R1" "$(grep -c '디스크 여유' "$K/out") $(kget "$LIVE" | rt)"

# 반쪽 전환 — tick 처럼 set -e 가 꺼진 자리에서도
who() { jq -r .oauthAccount.emailAddress "$HOME/.claude.json"; }
half() { ( cmd_switch_to 2 ) > "$K/out" 2>&1 || true; echo "$(kget "$LIVE" | rt) $(who) $(grep -c '^Switched' "$K/out")"; }
begin; touch "$K/live-ro"
is "로그인을 못 바꾸면 설정도 그대로고 «옮겼다»고 하지 않는다" "R1 a1@x 0" "$(half)"
begin; echo '{}' > "$BACKUP_DIR/configs/.claude-config-2-a2@x.json"
is "옮길 계정의 설정 백업이 깨졌으면 로그인을 건드리지 않는다" "R1 a1@x 0" "$(half)"
begin; chmod 500 "$HOME"; got=$(half); chmod 700 "$HOME"
is "설정 파일을 못 쓰면 로그인을 되돌린다" "R1 a1@x 0" "$got"
begin
is "멀쩡하면 둘 다 바뀐다" "R2 a2@x 1" "$(half)"
begin; kset "$LIVE" "$(tk '' $far)"; half > /dev/null
is "Claude Code 가 비워 둔 로그인이 칸의 멀쩡한 토큰을 덮지 않는다" "R1 R2" "$(slot 1) $(kget "$LIVE" | rt)"

# 같은 조직의 다른 사람
begin; conf 9 O1 > "$HOME/.claude.json"; kset "$LIVE" "$(tk R9 $far)"
is "등록 안 된 9번이 1번과 같은 조직이고 주인 조회도 안 되면 옮기지 않는다" "R9 a9@x 0" "$(half)"
is "1번 칸도 그대로다" R1 "$(slot 1)"

# 파일 쓰기
begin; write_json "$SEQUENCE_FILE" "" > /dev/null
is "빈 내용으로 설정을 덮지 않는다(2026-11-30)" 3 "$(jq '.accounts|length' "$SEQUENCE_FILE")"

# 두 프로세스가 함께 고쳐도 한쪽 것이 사라지지 않는다(잠금은 프로세스마다라 따로 띄운다)
begin; "$BASH" -c 'source "$1"; set +e; eval "$(declare -f write_json | sed "1s/write_json/really_write/")"
    write_json() { sleep 2; really_write "$@"; }; seq_update ".settings.slow = \"느린 쪽\""' _ "$ROOT/ccswitch.sh" & slow=$!
/bin/sleep 1; cc --set-handicap 1 7 > /dev/null 2>&1; wait "$slow"
is "읽고 쓰는 사이에 남이 쓴 것을 덮지 않는다" "느린 쪽 7" "$(jq -r '"\(.settings.slow) \(.accounts["1"].handicap)"' "$SEQUENCE_FILE")"
is "잠금을 남기지 않는다" 0 "$(count 'lock.*')"
( acct_lock() { return 1; }; seq_update '.settings.x = 1' ); is "잠금을 못 잡아도 쓴다(전환이 멈추지 않는다)" 1 "$(jq .settings.x "$SEQUENCE_FILE")"
no "필터가 틀리면 실패다" eval "seq_update '.accounts[' 2>/dev/null"
is "틀린 필터가 파일을 건드리지 않는다" 1 "$(jq .settings.x "$SEQUENCE_FILE")"

# 다시 로그인
begin; ( relogin_store 2 a2@x U2 O2 "$(tk NEW $far)" 0 ) > "$K/out" 2>&1
is "주인 조회가 안 되면 «다른 계정»이라 하지 않는다" "R2 1" "$(slot 2) $(grep -c '프로필 조회 실패' "$K/out")"
begin; mkdir "$BACKUP_DIR/relogin.WAITING"; echo "$owner2" > "$K/profile"; cc --relogin 2 > "$K/out" 2>&1
yes "기다리는 다른 로그인의 폴더를 지우지 않는다" test -d "$BACKUP_DIR/relogin.WAITING"
is "내 임시 폴더는 지운다" 1 "$(count 'relogin.*')"

# 지운 계정의 토큰이 파일에 남지 않는다
begin; echo y | cc --remove-account 2 > "$K/out" 2>&1
is "계정을 지우면 키체인을 비춘 파일도 지운다" 0 "$(/usr/bin/find "$BACKUP_DIR/credentials" -name '*-2-a2@x.json' | wc -l | tr -d ' ')"

# hub: 다른 맥이 붙은 뒤 멈춰도 이 맥의 tick 은 넘어간다 · 텔레그램이 거절하면 보낸 것이 아니다
begin; printf '#!/bin/sh\nexec sleep 30\n' > "$WORK/bin/ssh"; chmod +x "$WORK/bin/ssh"; hash -r; t0=$SECONDS
( CCSWITCH_SSH_LIMIT=1 relogin_tg_on x@y --relogin-tg-prepare ) > /dev/null 2>&1; rc=$?
yes "멈춘 ssh 를 끊는다" test $(( SECONDS - t0 )) -lt 8 -a "$rc" -ne 0
/bin/rm "$WORK/bin/ssh"; hash -r
tg_load() { TG_CHAT=1; }; tg_api() { cat "$K/tg"; }
echo '{"ok":false,"error_code":429}' > "$K/tg"; out=$(tg_send 글); is "텔레그램이 거절하면 실패다" "1:" "$?:$out"
echo '{"ok":true,"result":{"message_id":77}}' > "$K/tg"; out=$(tg_send 글); is "보내지면 글 번호를 준다" "0:77" "$?:$out"
# 물어 둔 것이 있을 때만 답을 원문 그대로 남긴다
tg_is_hub() { return 0; }; tg_api() { echo "$*" >> "$K/api"; [[ "$1" == getUpdates ]] && cat "$K/tg"; return 0; }; A="$BACKUP_DIR/tg-ask"; mkdir -p "$A"
jq -cn '{ok:true,result:[{update_id:5,message:{message_id:11,date:100,chat:{id:1},text:"1 제출해\n고마워"}},{update_id:6,message:{message_id:12,date:101,chat:{id:2},text:"남의 방"}},{update_id:7,message:{message_id:13,date:102,chat:{id:1},text:"abcdefghij0123456789KLMN#xyz"}}]}' > "$K/tg"
relogin_tg_poll 0 >/dev/null 2>&1; is "묻지 않았으면 아무 글도 남기지 않는다" 0 "$(cat "$A/replies.jsonl" 2>/dev/null | wc -l | tr -d ' ')"
: > "$A/open"; : > "$K/api"; relogin_tg_poll 0 >/dev/null 2>&1
is "물었으면 그 대화의 글만 줄바꿈까지 그대로 남기고, 로그인 코드는 남기지 않는다" '11|1 제출해\n고마워' "$(jq -r '"\(.id)|\(.text|tojson[1:-1])"' "$A/replies.jsonl")"
is "읽었다는 표시를 그 글에만 단다 · 파일은 나만 읽는다" "1 600" "$(grep -c 'setMessageReaction.*message_id=11 ' "$K/api") $(stat -f %Lp "$A/replies.jsonl")"
echo '{"ok":true,"result":[]}' > "$K/tg"; asked() { : > "$K/api"; relogin_tg_poll 0 >/dev/null 2>&1; grep -oE 'offset=[0-9]+' "$K/api"; }
echo 97836946 > "$BACKUP_DIR/telegram-offset"; a=$(asked); touch -t "$(date -v-7d +%Y%m%d%H%M)" "$BACKUP_DIR/telegram-offset"
is "한 주 가까이 받은 글이 없으면 읽은 자리를 버리고 처음부터 묻는다" "offset=97836947 offset=1" "$a $(asked)"
eval "$(sed -n '/^tg_load() {/,/^}/p; /^tg_api() {/,/^}/p; /^tg_is_hub() {/,/^}/p' "$ROOT/ccswitch.sh")"

unset -f sleep cc; for x in security claude curl osascript terminal-notifier; do /bin/rm -f "$WORK/bin/$x"; done; hash -r
