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
