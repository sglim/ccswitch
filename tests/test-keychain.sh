# keychain_put: 토큰이 명령줄(ps)에 드러나지 않게 표준 입력으로 준다. 가짜 security 는 받은 인자와 표준 입력을 따로 적는다.
KP="$WORK/kp"; mkdir -p "$KP"
cat > "$WORK/bin/security" <<S
#!/bin/bash
printf '%s\n' "\$*" > "$KP/args"; [ "\$1" = -i ] && cat > "$KP/in"
[ ! -f "$KP/locked" ]
S
chmod +x "$WORK/bin/security"
unhex() { printf "$(sed -n 's/.* -X //p' "$KP/in" | sed 's/../\\x&/g')"; }
V='{"claudeAiOauth":{"accessToken":"tok-\"q\" \\ $HOME `x` %s","scopes":["a b"]}}'
keychain_put "Claude Code-credentials" "$V"
is "키체인: 인자에는 -i 만" "-i" "$(cat "$KP/args")"
is "키체인: 한 줄에 이름과 주인" "add-generic-password -U -s \"Claude Code-credentials\" -a \"$USER\" -X" "$(sed 's/ -X .*/ -X/' "$KP/in")"
is "키체인: 값이 그대로 돌아온다" "$V" "$(unhex)"
is "키체인: 한 줄만 준다" "1" "$(grep -c '' "$KP/in")"
L=$(printf 'a%.0s' $(seq 1 1900)); keychain_put s "$L"
is "키체인: 1900자도 표준 입력으로" "-i" "$(cat "$KP/args")"
is "키체인: 1900자가 다 간다" "$L" "$(unhex)"
L=$(printf 'a%.0s' $(seq 1 2100)); keychain_put s "$L" 2> "$KP/err"
is "키체인: 줄이 4096자를 넘을 값은 인자로" "add-generic-password -U -s s -a $USER -w $L" "$(cat "$KP/args")"
is "키체인: 그때는 길이만 알린다(값도 항목 이름도 없이)" "주의: 값이 길어(2100자) 키체인에 인자로 씀" "$(cut -d' ' -f3- "$KP/err")"
keychain_put s "" 2> "$KP/err"
is "키체인: 빈 값은 예전처럼 빈 값으로 덮는다" "add-generic-password -U -s s -a $USER -w " "$(cat "$KP/args")"
is "키체인: 빈 값에는 알림이 없다" "" "$(cat "$KP/err")"
touch "$KP/locked"; no "키체인: 못 쓰면 실패로 돌려준다" keychain_put s v
mv "$KP/locked" "$KP/unlocked"
is "키체인: 다른 자리에서 값을 인자로 주지 않는다" "1" "$(grep -c '^[^#]*security add-generic-password' "$ROOT/ccswitch.sh")"
mv "$WORK/bin/security" "$KP/fake-security"
