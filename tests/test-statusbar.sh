# 메뉴바 위젯의 펼친 표 — 5h 칸은 제한이 있는 계정이 있을 때만, Reset 칸은 남은 초기화권만.
now=$(date +%s); mkdir -p "$BACKUP_DIR/five-hour" "$BACKUP_DIR/reset-grant" "$USAGE_CACHE_DIR"
echo '{"accounts":{"1":{"email":"a1@x"},"2":{"email":"a2@x"},"3":{"email":"a3@x"}},"sequence":[1,2,3]}' > "$SEQUENCE_FILE"
echo "0 41 0 $((now+90000)) false 0 7" > "$USAGE_CACHE_DIR/account-1"; echo "12 5 $((now+7200)) $((now+90000)) false 0 -1" > "$USAGE_CACHE_DIR/account-2"
echo "g $((now+86400))" > "$BACKUP_DIR/reset-grant/account-1"; echo "g $((now-60))" > "$BACKUP_DIR/reset-grant/account-2"
table() { "$BASH" "$ROOT/ccswitch-statusbar" 2>&1 | grep 'font=Menlo' | sed 's/ | .*//'; }
: > "$BACKUP_DIR/five-hour/none-1-a1@x"; t=$(table)
is "5h 제한이 있는 계정이 하나라도 있으면 5h 칸이 있다" "1 1" "$(grep -c '5h%' <<<"$t") $(grep -cE 'a2@x +12% +(2h0m|1h59m) +5%' <<<"$t")"
is "초기화권이 남은 계정만 끝나는 때를 보인다" "$(date -r $((now+86400)) '+~%m-%d %H:%M')|—|1" "$(grep a1@x <<<"$t" | grep -oE '~.*$')|$(grep a2@x <<<"$t" | awk '{print $NF}')|$(grep -c '~' <<<"$t")"
: > "$BACKUP_DIR/five-hour/none-2-a2@x"; t=$(table)
is "모두 제한이 없으면 5h 두 칸을 뺀다" "0 1" "$(grep -c '5h' <<<"$t") $(grep -cE 'a1@x +41% +1d' <<<"$t")"
is "조회한 적 없는 계정은 그대로 알린다" 1 "$(grep -c 'a3@x.*no cache yet' <<<"$t")"
is "권 기록이 없는 계정이 있어도 오류를 내지 않는다" "" "$("$BASH" "$ROOT/ccswitch-statusbar" 2>&1 >/dev/null)"
