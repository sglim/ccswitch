# CLAUDE.md — ccswitch

이 레포에서 `claude` 를 실행하면 Claude Code 의 컨텍스트에 자동 로드되는 파일입니다. README 가 이미 있으니 여기서는 짧게 — 핵심만.

## 레포 정체

ccswitch 는 **macOS 전용** bash 도구. Anthropic 의 `/api/oauth/usage` API 를 활용해 여러 Claude Code 계정 사이를 자동 전환합니다.

- 메인 스크립트: `ccswitch.sh` (약 2250 줄, 단일 파일, bash 3.2+ 호환)
- 메뉴바 위젯: `ccswitch-statusbar` (SwiftBar/xbar 플러그인)
- 인스톨러: `install.sh`

## 자동화 구조 (cmd_tick)

LaunchAgent 는 `StartInterval 60` 으로 매분 `--tick` 을 실행. `cmd_tick` 은:
0. **로그인 만료**: `live_login_expired`(이 풀의 live 저장소 refresh 만료)면 즉시 `cmd_switch_lowest`(hysteresis off). 사용량 조회는 토큰이 죽으면 조용히 실패하므로 따로 본다 — 2026-11-22 m1 의 3번이 05시께 죽은 채 06:45 /login 까지 세션이 멈춰 있었다.
1. **긴급 포화**: 현재 계정만 1개 fetch → 5h 또는 7d 가 99% 이상이면(`is_saturated`, 또는 **handicap 상한** `over_handicap_cap` 에 닿으면) 즉시 `cmd_switch_lowest` (hysteresis 강제 off, `CCSWITCH_HYSTERESIS_DELTA=0`). 전환 뒤에도 그 계정에 머물렀으면(전부 포화) `emergency-hold-<풀>` 에 남겨 `EMERGENCY_HOLD_SECONDS`(600) 동안은 이 경로를 건너뛴다 — 안 그러면 매분 전 계정을 조회한다. 그동안 리셋은 7d fast path 와 정기 sweep 이 잡는다. 조회는 백업 칸 토큰으로 하는데, 지금 계정의 토큰은 Claude Code 가 live 저장소에서만 갱신하므로 조회가 429 아닌 이유로 실패하면 `backup_live_credentials` 뒤 한 번 더 묻고, 그래도 못 보면 `emergency-blind-<풀>` 기준 10분에 한 줄 남긴다(2026-12-11 m6: 7번 토큰 만료로 54분 눈멀어 세션 7개가 주간 한도에 멈춤).
2. **7d 리셋 fast-path**: 각 계정 캐시의 7d_reset epoch(캐시 field 4)를 확인 — now 가 그 epoch 를 방금(120초 window) 지난 비-current 계정이 있으면 `cmd_switch_to` 로 즉시 그 계정으로. **API 호출 0회** (캐시만 읽음). ⚠️ **이 경로는 picker 를 우회하므로 Fable(캐시 field 7)을 직접 확인한다** — Fable 여유가 남은 계정이 하나라도 있으면 Fable 100% 계정으로는 발동하지 않는다. 이 검사가 없어서 "표는 Fable 우선인데 자동 전환만 계속 Fable 소진 계정으로 가는" 버그가 있었다(2026-09). 120초 window 는 재발동 방지 + stale 캐시(만료 계정의 오래된 reset epoch) 무시 역할.
3. **정기**: `date +%M` 이 `sweep_minute()` 와 같으면 (매시 한 번) 일반 `cmd_switch_lowest` (전 계정 sweep). 분은 호스트 이름 해시 % 60 — 모든 PC 가 `:00` 에 같은 공인 IP 로 동시에 조회해 429 가 나던 것을 흩는다. `CCSWITCH_SWEEP_MINUTE` 로 고정 가능. (Linux cron 경로는 여전히 `0 * * * *`.)
4. **한도 창 풀기(unstick, 켠 맥만 — `touch ~/.claude-switch-backup/unstick-on`)**: 풀 tick 뒤에 `cmd_unstick` 이 tmux 칸을 모두 보고, 보이는 화면 맨 아래가 Claude Code 한도 고르기 창(「1. Stop and wait for limit to reset … usage credits … Enter to confirm」)이면 1번만 눌러 닫는다. 누르기 직전에 1번 줄이 Stop 인지 다시 보며 **3번(usage credits)은 절대 고르지 않는다**. 입력창이 비었으면 `UNSTICK_NUDGE` 한 줄을 넣어 이어 가게 하고, 쓰던 글이 있으면 넣지 않는다. 모든 칸을 tmux 한 번으로 받아 awk 로 추린다(`unstick_find`) — 칸마다 프로세스를 띄우지 않는다. 창 마지막 줄은 판마다 대소문자가 달라(2.1.355 부터 소문자) 가리지 않고 찾는다 — **Claude Code 가 올라가면 `/rate-limit-options` 로 창을 띄워 `tests/fixtures/` 와 맞는지 볼 것**. 같은 칸이 5분 안에 또 막히거나 지금 계정을 3분 넘게 못 봤으면(429) 지금 계정이 API 숫자와 달리 막힌 것으로 보고 그 사용률 이상 계정을 빼고(`CCSWITCH_EMERGENCY_*` 를 그 값으로) 기본 풀을 다시 고른다. 기록은 cron.log 의 `Unstick:` 줄. `--unstick` 으로 한 번 돌릴 수 있다(2026-12-11 m6: 계정을 옮겨도 이미 창이 뜬 세션 7개가 사람이 누를 때까지 멈춤).
5. 그 외 분: 무출력 no-op — cron.log 를 조용히 유지하고 분당 API 호출을 active 1개로 제한 (429 회피).

**풀**(`.pools[이름] = {dir, accounts, active}`, 없으면 `default` = `~/.claude` + 모든 계정): 모든 명령은 전역 `POOL`(`--pool`/`CCSWITCH_POOL`) 기준으로 돈다. 풀에 묶이는 곳은 `get_claude_config_path`·`read_live_store`·`write_credentials`(폴더·키체인 이름)뿐이고, 계정 선택은 `pool_eligible`(풀의 계정 + 다른 풀이 안 쓰는 중)과 `filter_pool_rows` 로 거른다. `cmd_tick` 은 풀마다 서브셸로 `cmd_tick_pool` 을 부른다. `perform_switch` 는 새 풀처럼 지금 계정이 없으면 설정 백업을 건너뛴다(남의 칸 덮어쓰기 방지).

**TUI**(`cmd_tui`, 인자 없음/`--tui`): 동작은 전부 기존 명령 함수를 **서브셸로** 부른다 — 그 함수들의 `exit 1` 이 TUI 를 죽이지 않게. 사용량은 `CCSWITCH_TUI_INTERVAL`(기본 60초)마다만 받는다(짧게 잡으면 429). bash 3.2 의 `read -t` 는 정수 초만 받는다.

**백업이 저장 못 한 토큰**: 풀이 오래 쉬어 access token 이 만료되면 프로필 API 로 주인을 못 확인한다. `backup_live_credentials` 는 refresh token 이 백업 칸과 같으면 넘어가고, 아니면 그 풀 설정 파일의 계정 칸에 더 새 토큰일 때만 쓰고, 그래도 못 쓰면 `BACKUP_UNSAVED=1`. `--pool-remove` 는 이때 지우지 않는다.

wrapper 스크립트(`agent-switch-lowest`, 이름은 레거시)는 `exec ... ${CRON_COMMAND}` 로 `--tick` 을 호출. `CRON_COMMAND` 상수만 바꾸면 wrapper·plist 가 `--agent-install` 재실행 시 함께 갱신됨.

## 이 폴더에서 쓸 수 있는 slash 명령

| Slash | 실행 내용 |
|---|---|
| `/usage` | `ccswitch.sh --show-usage` — 계정별 사용량 표 |
| `/switch` | `ccswitch.sh --switch-lowest` — picker 추천 계정으로 전환 |
| `/list` | `ccswitch.sh --list` — 관리 중인 계정 목록 |
| `/add` | `ccswitch.sh --add-account` — 현재 active 계정 등록 |
| `/handicap` | `ccswitch.sh --set-handicap <num> <pct>` — 계정별 handicap 설정 |
| `/fable` | `ccswitch.sh --fable-priority` — Fable 우선 모드 상태/토글 |
| `/agent` | `ccswitch.sh --agent-status` — LaunchAgent 상태 (`launchctl print`) |
| `/help` | `ccswitch.sh --help` — 전체 명령어 reference |

`.claude/commands/*.md` 에 정의되어 있고 이 레포 안에서만 활성화됩니다.

## 스크립트 수정 시 주의

- `set -euo pipefail` 유지. 상단의 `USER=${USER:-$(id -un)}` fallback 은 cron 환경에서 USER 미설정 시 `set -u` 가 죽이는 회귀를 막기 위해 의도적으로 추가한 거 — 대체 없이 제거 금지.
- Bash 3.2 타겟. associative array 사용 금지. macOS 기본 `/bin/bash` 가 3.2.
- 스크립트 내부 TSV 구분자는 `\x1f` (ASCII US), tab 아님 — tab 은 `read -r` 의 기본 IFS 가 collapse 시켜 빈 필드를 날려버림.
- `gather_all_usage` 출력 contract: `num<US>email<US>five<US>seven<US>handicap<US>adjusted<US>status<US>five_rem<US>seven_rem<US>has_extra<US>extra_util`. 변경 금지 — `pick_from_usage_data`, `render_usage_table`, `cmd_show_usage` 모두 이걸 파싱.
- adjusted 공식: `max(5h, 7d) + handicap − urgency_bonus`. `urgency_bonus = max(0, 48 − binding_window_hours)` (handicap == 0 일 때만, 아니면 0). `blocked-handicap` 검사는 urgency 보정 전 raw `max + handicap` 기준.
- **`ccswitch-statusbar` 도 캐시 롤오버 보정을 똑같이 해야 한다** (`apply_rollover()`). 위젯은 캐시만 읽으므로 보정이 없으면 CLI 와 다른 숫자를 보여준다 — 2026-09 에 위젯이 `7d 59% / Fable 100%` 를 띄웠지만 실제 API 는 `0% / 0%` 였다. 표시 로직(Fable handicap `53+100` 등)도 CLI 와 맞출 것.
- 캐시 롤오버 보정(`status=="estimated"` + `seven_reset <= now`)은 `seven` 뿐 아니라 **`fable` 도 0 으로 되돌려야 한다**. API 에서 Fable 은 `kind=weekly_scoped`/`group=weekly` 이고 `resets_at` 이 `seven_day` 와 마이크로초까지 동일 — 7d 가 롤오버했으면 Fable 도 리셋된 상태다. 이 보정이 없으면 캐시에 남은 `Fable=100` 때문에 방금 주간한도가 리셋된 계정이 소진으로 오인돼 최하위로 밀린다(2026-09 실제 버그).
- TSV 는 13컬럼. 13번째 = **fableHandicap** (`sequence.json` 의 `.accounts[N].fableHandicap`). picker 는 `fable_eff = min(100, fable + fableHandicap)` 를 쓰고, 표시는 raw 값 + `53+100` 형태. tick 의 fast-path 는 캐시에 handicap 이 없으므로 `get_account_fable_handicap()` 으로 별도 조회한다.
- 캐시/`gather_all_usage` 필드가 7개(+TSV 12컬럼)로 늘었다. 7번째 = **Fable %** (`limits[]` 의 `weekly_scoped` + `scope.model.display_name=="Fable"`). 한도 없는 계정은 `-1`.
- **Fable 우선 모드는 기본 off**. `fable_priority_enabled()` 가 게이트 — env `CCSWITCH_FABLE_PRIORITY` > `sequence.json` 의 `.settings.fablePriority` > 기본 false 순. off 면 `cold_fable_num`/`fable_num` 수집기가 아예 채워지지 않아 tier 가 예전 구조로 동작하고, tick 의 fast-path 도 `any_fable_left=0` 이라 skip 분기가 죽는다. **Fable 관련 동작을 건드릴 땐 off 경로가 예전과 동일한지 반드시 확인할 것** (다른 사용자 기본값).
- **TUI: 화살표·번호는 선택만 바꾼다** — `tui_build_view`(현재 계정·풀 검사·표·picker, 약 0.3초)를 다시 부르지 말고 `tui_draw` 로 강조만 다시 입힌다(약 7ms). 상태가 바뀌는 키(전환·설정·새로고침)와 5초 무입력 때만 `view_dirty=1`. 화면은 `\e[2J` 로 지우지 말고 `\e[H` 덮어쓰기 + `\e[K`/`\e[J`. 이동 순서는 표와 같은 숫자 순(`pool_accounts | sort -n`) — jq `keys` 는 문자열 순(10,11,…,4,…,9)이다.
- `--refresh [num...]`: 만료된 백업 토큰을 **Claude Code 가 직접 갱신**하게 한다 — 계정마다 임시 `CLAUDE_CONFIG_DIR` 에 백업 토큰을 넣고 `claude -p --model haiku ok` 한 번. ccswitch 는 갱신 규칙을 흉내 내지 않는다. 갱신된 토큰은 `creds_owner`(프로필 API)로 본인·더 새것인지 확인한 뒤에만 백업 칸에 쓰고(🔴 조회가 **실패**(빈 값)하면 한 번 더 묻고 저장한다 — 갱신한 순간 옛 토큰은 무효라, 버리면 로그인이 풀린다. 버리는 것은 **다른** 주인일 때뿐. 시작할 때 치우는 찌꺼기도 10분 넘은 것만 — 겹쳐 도는 갱신의 새 토큰을 지운다), 임시 폴더·키체인 항목은 즉시 삭제(trap + 시작 시 찌꺼기 청소). 지금 쓰는 계정(`pool_current_account <풀>` — 인자로 받는다, 환경변수 아님)은 반드시 제외하고, 못 찾으면 중단. `claude -p` 실패는 `|| rc=$?` 로 받아 `set -e` 에 죽지 않게. `could not be refreshed` 면 refresh 토큰이 이미 죽은 것 → 그 계정으로 /login 후 --add-account. 캐시가 포화(`cache_saturated`)인 계정은 깨우면 추가 사용 과금이라 건너뛰는데, **추가 사용이 꺼진 계정(캐시 5번째 칸 `false`)은 갱신한다** — 건너뛰면 토큰이 내내 만료라 사용량을 다시 못 봐 「100?」 가 며칠 남고, 그사이 생긴 초기화권도 못 본다(2026-12-22 m6: 8개가 묶였고 2번은 실제 1% 였다).
- **만료 전에 죽은 로그인**: `--refresh` 가 `could not be refreshed` 로 실패하면 그 refresh token 의 sha256 을 `refresh-dead/` 에 남긴다(`mark_refresh_dead`). `refresh_expired` 가 이것도 보므로 전환 후보·7d fast path·live 로그인 검사에서 빠지고, 표 Login 칸은 `revoked`, 다음 `--refresh` 는 건너뛴다. 다시 로그인하면 토큰이 바뀌어 저절로 풀린다. 만료 시각만 보던 때는 2026-11-24 9번이 며칠째 갱신 실패였는데도 7d 리셋 즉시 전환이 9번으로 옮겼다.
- 표는 5h 한도가 있는 계정이 하나도 없으면(모든 줄의 5h 가 `-`) `5h%`·`5h-rst` 칸을 뺀다(`usage_table_row`). TUI 는 줄의 첫 칸(번호)만 읽으므로 영향 없다.
- `--relogin <num>`(`cmd_relogin`): **전환하지 않고** 그 계정만 다시 로그인 — `--refresh` 와 같은 임시 `CLAUDE_CONFIG_DIR` 에서 `claude auth login --email` 을 사용자 터미널에 띄우고, 나온 토큰의 주인(`creds_owner`)이 그 계정일 때만 백업 칸에 쓴다. 지금 쓰는 계정은 거절(그 세션에서 /login). 임시 폴더 이름은 `relogin.*` — `refresh.*` 로 두면 30분마다 도는 `--refresh` 가 찌꺼기로 보고 로그인 도중에 지운다.
- **텔레그램으로 다시 로그인**(`--relogin-tg`, hub 맥의 `.settings.telegram`): **hub 하나가 다 한다** — 정기 분에 `relogin_tg_scan` 이 자기와 `.settings.telegram.hub` 의 맥들에 ssh 로 `--relogin-tg-prepare` 를 불러(그 맥이 48시간(`RELOGIN_TG_AHEAD_HOURS`, 표 경고 24시간보다 일찍) 안에 만료되거나 죽은 로그인마다 tmux 세션 `ccswitch-relogin-<번호>` 에 `claude auth login` 을 띄우고 `번호<US>메일<US>조직<US>상태<US>링크` 를 찍는다) 링크를 보내고, 매분 `relogin_tg_poll`(40초 롱폴)로 답장을 읽어 `[이름 · 번호]` 로 그 맥에 `--relogin-tg-code` 를 부른다 — 코드를 FIFO 로 넣고 결과 파일(`relogin-tg.result.<번호>`)이 나올 때까지 최대 90초 기다려 돌려주면 hub 가 답한다. 그래서 다른 맥엔 봇·설정·tick 이 필요 없다(m3 는 11-25 부터 tick 이 꺼져 있고, m6 는 개인 것을 두지 않는 회사 맥이라 이렇게 바꿨다). 저장은 `--relogin` 과 같은 `relogin_store`. 함정: ① claude 는 화면이 있으면 브라우저를 연다 → 가짜 `open` 을 PATH 앞에 둔다(그러면 「브라우저가 안 열렸으면」 링크 = 코드를 보여 주는 쪽을 찍는다. 2.1.283 은 `redirect_uri=…/oauth/code/callback` 긴 링크, 2.1.332 는 `authorize?z-…` 짧은 링크). ② 코드는 FIFO 로 넣는다 — 실행 쪽이 `exec 3<>` 로 읽기·쓰기로 열어 둬야 EOF·막힘이 없다. ③ tmux 세션 안에서 정리할 때 자기 세션을 닫으면 그 자리에서 죽는다(`relogin_tg_cleanup … keep-session`). ④ ssh 로 불렸는데 화면 세션 tmux 서버가 없으면 띄우지 않는다 — 새 서버가 ssh 쪽에서 떠 키체인이 잠긴다. ⑤ 코드를 받은 적 없이 claude 가 끝나면(시간 초과) 조용히 닫는다 — 다음 점검이 다시 보낸다. ⑥ 봇 하나에 getUpdates 는 한 곳만. 토큰은 `curl -K -` 로 넘겨 ps 에 안 보이게, 값은 `~/.envrc` 에서 읽기만 한다. ⑦ 같은 메일이 개인·단체 두 조직에 있을 수 있어 메시지에 조직(`account_org_kind`)을 밝힌다. ⑧ 링크 메시지에 반응(`tg_react`: 👀 받음 → 👍 저장 / 👎 실패) — 답장이 아니면 보낼 때 남긴 번호(`relogin-tg-msg/<맥>-<번호>`)로 찾는다. ⑨ **계정을 다른 도구에 넘기기**(`relogin_elsewhere`, 그 계정이 있는 맥의 `.settings.reloginElsewhere` 메일 꼴): 기본 `--relogin-tg-prepare`·`--relogin-tg-pending`·`--relogin-tg-code`(= hub 가 ssh 로 부르는 것)는 그 계정을 건너뛰고(code 는 끝 3), `--elsewhere` 를 붙이면 그 계정만 본다. 거르는 곳이 계정이 있는 맥이라 hub 판은 상관없다. 설정이 없으면 예전과 같다 — 다른 사용자 기본값이므로 이 경로를 바꿀 땐 설정 없는 경우가 그대로인지 확인할 것(2026-12-10, 회사 계정은 회사 슬랙 봇으로 받고 개인 맥은 텔레그램 그대로). 🔴 2026-11-30 설정을 바꾸다 jq 필터가 셸 따옴표에서 깨져 `write_json` 에 빈 값이 들어가 sequence.json 이 1바이트가 됐다(바로 전 백업으로 되돌림) — 설정을 jq 로 고칠 땐 결과가 비지 않았는지 확인하고 쓴다.
- **live 키체인은 반드시 `-a "$USER"` 로 읽는다.** Claude Code 는 `(서비스명, 계정속성=사용자명)` 쌍으로 읽고 쓰는데, 같은 서비스명 `Claude Code-credentials` 에 `acct="unknown"` 인 옛 항목이 남아 있으면 `-a` 없는 조회가 그 옛 항목을 먼저 집는다. 2026-09 에 이것 때문에 ccswitch 가 이틀간 현재 로그인 토큰을 못 읽어 **모든 계정이 `accessToken expired`** 로 보였고, 전환 때 백업도 죽은 토큰으로 덮여 계정들이 재로그인을 요구했다.
- **실측으로 멀쩡한 현재 계정을 두고 실측 없는 계정(`estimated`·`unavailable`)으로는 넘어가지 않는다** — `cmd_switch_lowest` 와 `--show-usage` 예측 양쪽. 캐시 추정치는 마지막 조회 이후 쓴 양이 빠져 늘 낮게 나오므로 picker 가 '가장 모르는 계정' 을 고르게 된다. 현재 계정이 포화일 때만 넘어간다.
- `read_account_credentials` 는 macOS 에서 `security find-generic-password` 를 호출한다 — **계정당 ~60ms**. `gather_all_usage` 루프에서 두 번 읽으면 9계정 기준 0.5초가 그냥 늘어난다. 자격증명은 루프에서 한 번만 읽고 `fetch_account_utilization <num> <email> <cred>` 의 3번째 인자로 넘겨 재사용할 것.
- **전환 불가 계정은 picker 에서 완전 제외**. `account_has_backup()` 이 config 백업 파일 존재(`-s`) + 자격증명 비어있지 않음을 확인하고, 아니면 `status="nobackup"` → picker 가 `continue`, `--switch` 라운드로빈도 건너뜀, tick fast-path 도 skip. 키체인 항목이 "있지만 빈 값" 인 경우(로그인 만료)가 실제로 있었고, 캐시 추정치 때문에 `5h=0/7d=0` 으로 보여 최우선 선택 → `perform_switch` 에서 죽었다(2026-09).
  🔴 **refresh 가 만료된 계정도 전환 불가다**(`refresh_expired`, 백업 자격증명의 `refreshTokenExpiresAt`). `account_has_backup` 이 걸러 7d 리셋 즉시 전환·`--switch`·풀 만들기에서 빠지고, picker 에서도 `nobackup` 이 된다 — 단 **지금 쓰는 계정은 백업 칸 대신 live 저장소로 본다**(`read_live_credential`·`live_login_expired`, gather 의 `pool_cur`) — 백업 칸은 동기화가 늦을 수 있다. 다른 풀의 지금 계정은 이 풀에서 고르지 않으니 보지 않는다. 🔴 **refresh 만료는 로그인한 때부터 28일 고정이고 갱신(회전)해도 늘지 않는다**(2026-11-22 실측: 새 로그인 672h, 8시간마다 갱신된 6번도 만료 시각 그대로). 그래서 「Claude Code 가 live 에서 갱신하니 지금 계정은 멀쩡하다」는 예전 가정은 틀렸다 — 매분 쓰이던 m1 의 3번이 죽었는데 relogin 안내도 전환도 없었다. 「만료 전에 한 번 써 주기」·「여유를 남겨 두기」로는 못 막는다 — 다시 로그인만 늘린다. `notify_login_expiry` 가 만료 때와 `RELOGIN_WARN_HOURS`(24) 전에 한 번씩 알리고(같은 refresh 해시에 한 번, `expiry-notified/`·`expiry-warned/`), 표의 `Login` 칸은 gather 가 `login-expiry/account-N` 에 남긴 epoch 를 읽는다(사용량 TSV 13칸 계약 밖이라 파일로). 2026-11-02 17:00 7d 리셋 즉시 전환이 refresh 가 이미 만료된 4번으로 옮겨 1분 뒤 세션들이 「Login expired」로 멈췄다 — `--list`·알림은 알고 있었는데 전환 판단만 안 봤다.
  ⚠️ **config 백업(수백 KB)은 어떤 함수에서도 변수로 읽지 말 것** — `account_has_backup()` 과 `cmd_refresh()` 에서 두 번 같은 실수를 했다. 존재 확인은 `-s`, 옮길 땐 `cp`. — 백업 config 는 388KB 이고 `${var//[[:space:]]/}` 치환이 CPU 를 통째로 태워 `--show-usage` 가 무한정 멈춘다. 파일 크기 테스트만 쓴다.
- 한 계정의 429 는 캐시가 있으면 그 계정만 `estimated` 로 대체하고 나머지 조회를 계속한다. 캐시가 없을 때만 `return 2`(전체 중단).
- **표시 경로(`--show-usage`·TUI)는 API 를 아껴 쓴다.** 사용량 캐시 TTL 은 `USAGE_CACHE_TTL`(기본 120초, `CCSWITCH_USAGE_CACHE_TTL` 로 조절, `0` = 강제 조회). 10초였을 때는 `--show-usage` 한 번에 살아 있는 계정 수만큼(9회, 약 8초) 호출했다. tick 이 현재 계정 캐시를 매분 다시 쓰므로 TTL 을 늘려도 늦어지는 건 다른 계정 숫자뿐이다. TUI 의 `r` 은 캐시를 건너뛴다. **판단 경로(`--switch-lowest`)는 캐시를 읽지 않는다** — 이건 바꾸지 말 것.
- `creds_owner()` 는 profile API 결과를 `owner-cache`(토큰 sha256 → uuid, org, 만료시각)에 저장하고 토큰 만료 전까지 재호출하지 않는다. 주인 확인 실패(빈 값)는 캐시하지 않는다. 토큰 원문을 이 파일에 쓰지 말 것.
- `--why` / `CCSWITCH_WHY=1` 은 picker 분류 근거를 **stderr** 로만 낸다(`why` / `why_acct`). stdout 은 `pick_from_usage_data` 의 계약(계정 번호 한 줄)이라 절대 건드리지 않는다. 새 판단을 하지 않고 이미 계산된 값을 찍기만 하므로 결과가 달라지지 않는다 — tier 로직을 바꿀 때 해당 지점의 why 문구도 같이 고칠 것.
- **포화 기준은 `is_saturated()` 하나로 통일한다.** 5h 는 `EMERGENCY_FIVE`(기본 99, `CCSWITCH_EMERGENCY_FIVE`), 7d 는 `EMERGENCY_SEVEN`(기본 99, `CCSWITCH_EMERGENCY_SEVEN`). 둘 다 99 에서 미리 넘기는 이유: 100% 를 기다리면 이미 세션이 멈춘 뒤다. 7d 는 오래 100 이었는데, 2026-11-30 m6 에서 사용량 API 가 아직 100 을 주지 않는 동안 주간 한도에 먼저 막혀 5분 넘게 세션이 멈췄다(17번, 14:25:49 막힘 → tick 14:31:07 전환). 🔴 **긴급 판정(tick)만 99 로 바꾸면 소용없다** — picker 의 비포화 분기가 100 기준이면 99% 인 현재 계정을 expiring·healthy 로 다시 골라 그 자리에 머물고 결국 100% 에서 멈춘다(같은 데이터로 대조: 기준 100 → 현재 계정 재선택 / 99 → 다른 계정). 그래서 tick 긴급 판정·picker·`cmd_switch_lowest`·`predict_next_target` 의 `cur_saturated`·사유 메시지가 모두 이 함수를 쓴다. 예외는 `cache_saturated()` 하나 — MTD 과금 회피용이라 **실제 100%** 기준을 유지한다.
- **cold 는 전환하지 않고 건드리기만 한다** (`warm_cold_targets`). picker 가 cold 계정을 고르면 그리로 옮기지 않고 `CCSWITCH_REFRESH_TOUCH=1 cmd_refresh <번호>` 로 한 번 건드려 5h 클럭만 시작한 뒤 다시 고른다(그 계정의 `five_rem` 을 18000 으로 바꾼 사본으로). 예전엔 cold 계정으로 전환해 앉아 있었는데, 실제로 쓰기 전엔 클럭이 안 돌아 그 계정이 계속 cold 로 재선택됐다(2026-10). 규칙: ① 현재 계정이 포화면 하지 않는다(긴급이면 cold 로 곧장 옮기는 게 맞다) ② 한 번에 최대 2개 ③ 못 건드리면 그 계정을 이번 후보에서 뺀다. `cmd_switch_lowest`(touch)와 `predict_next_target`(simulate)이 같은 함수를 써서 표와 실제가 일치한다. 🔴 결과를 전역(`WARM_DATA`·`WARM_LIST`)으로 돌려주므로 **`<<<"$data"` 로 불러야 한다** — 파이프로 부르면 서브셸이라 전역이 사라진다. 미리보기는 **한 줄**이어야 한다(TUI 가 `${next#Next target: }` 로 통째로 받는다).
- `cmd_refresh` 터칭 모드(`CCSWITCH_REFRESH_TOUCH=1`): 토큰이 유효해도 건드린다, 타임아웃 30초(tick 안에서 돌아 긴급 판정이 밀리므로), 토큰이 안 바뀌어도 `rc==0` 이면 성공(목적이 클럭 시작이라), **성공 여부를 종료 코드로** 돌려준다(`ok > 0`). 토큰이 회전했으면 평소처럼 주인 확인 후 백업에 쓴다 — 회전된 토큰을 안 쓰면 옛 refresh 토큰이 무효가 된다. tick 안에서 부를 땐 `exit`·`trap EXIT` 때문에 반드시 서브셸 `( … )`.
- expiring tier: 주간 한도가 곧 리셋되는데 여유가 남은 계정 — 안 쓰면 그 여유가 버려진다. `is_expiring_candidate()` 하나로 통일한다(picker + 사유 메시지 2곳). 기준은 7d 리셋까지 `EXPIRING_MAX_HOURS`(기본 24, `CCSWITCH_EXPIRING_MAX_HOURS`) 이내 + 7d 사용량 `EXPIRING_MAX_SEVEN`(기본 100, `CCSWITCH_EXPIRING_MAX_SEVEN`) 미만 — 포화 전까지다(이 판정은 picker 의 「포화 아님」 분기 안이라 5h 99%·7d 100% 는 `is_saturated` 가 거른다). 예전 기본 90 은 리셋 8분 전 7d 91%·5h 29% 인 계정을 빼서 남은 9% 를 버렸다(2026-11-03). 정렬은 가장 임박한 순, 동률이면 adjusted 낮은 쪽. **왜 점수가 아니라 tier 인가**: 방금 리셋된 계정은 raw 가 0 이라 adjusted 가 0 이고 adjusted 는 0 아래로 안 내려가므로, `urgency_bonus` 를 아무리 키워도 임박 계정이 못 이긴다(2026-10: 7d 35%·리셋 16시간 남은 계정이 adjusted 2 로 방금 리셋된 0 짜리에게 졌다). cold 보다 아래인 이유는 5h 클럭을 시작해 두는 투자가 한 번은 먼저이기 때문 — 그래서 「방금 리셋된 계정을 한 번 터칭하고, 그 뒤로는 임박 계정」 순서가 나온다.
- cold-warmup 판정은 `is_cold_candidate()` 하나로 통일한다(picker + 사유 메시지 2곳). 7d 상한은 `COLD_MAX_SEVEN`(기본 90, `CCSWITCH_COLD_MAX_SEVEN`). 예전엔 `seven != "100"` 문자열 비교라 **7d=99% 계정이 cold 로 뽑혀** 전환 직후 100% 로 확인됐다(2026-09). cold 는 5h 클럭을 시작해 두는 투자이므로 주간 여유가 실제로 있어야 의미가 있다. **실측(`status==ok`)만 cold 가 된다** — 캐시 추정치는 지난 5h 창이 끝났다는 것만으로 「5h 0」 이 되므로 그 뒤 사용을 모른다(2026-10-14: 추정치 「5h 0·7d 81」 이던 15번(실제 5h 100%)이 cold 로 뽑혀 5h 26%·7d 7% 인 9번을 이겼다).
- **edf tier — 5h 제한이 없는 판은 7d 리셋이 이른 계정부터 쓴다.** `all_no_five_hour_rows`(row 의 5h 가 전부 `-`, nobackup·unavailable 제외)가 참일 때만 켜진다 — 옵션 없음. 후보는 포화도 blocked-handicap 도 아닌 계정, 정렬은 `seven_rem_norm` → adjusted → num. adjusted 최저로 고르면 리셋 1d15h 남은 77% 계정을 두고 5d15h 남은 71% 계정에 머물렀다(2026-11-12). 같은 판단을 세 곳이 쓴다: picker · `cmd_switch_lowest`/`predict_next_target_core` 의 hysteresis 우회(expiring 과 같은 변수) · 사유 메시지. tick 의 7d 리셋 fast-path 는 캐시만 보므로 `all_no_five_hour_accounts`(「제한 없음」 기록이 고를 수 있는 계정 모두에 있나)로 같은 판단을 하고, 이 판에서는 방금 리셋된 계정(이제 리셋이 가장 늦다)으로 옮기지 않는다 — 단 지금 계정이 포화거나 조회 실패면 예전처럼 옮긴다(다 막힌 판의 유일한 출구).
- **handicap 은 상한이다 — `over_handicap_cap()` 하나로 판정한다**(raw = 숫자인 창의 max, raw + handicap >= 100). picker 의 blocked-handicap · tick 의 매분 점검 · `cmd_switch_lowest`/`predict_next_target_core` 의 `cur_saturated`(포화와 같이 다룬다) · 7d 리셋 fast-path 의 「지금 계정이 막혔나」가 모두 쓴다. 매분 점검이 없을 땐 정기 sweep(한 시간)에서만 봐서 상한을 넘겨 썼고(2026-11-14 m1: 77→82%), `cur_saturated` 에 안 넣었을 땐 다른 계정이 추정치뿐이면 「멀쩡한 현재 계정에 머문다」가, 전부 포화면 hysteresis 가 상한 넘은 계정을 붙잡았다. 🔴 **handicap 은 맥마다 `sequence.json` 에 따로 있다** — 2026-11-15 1번(채팅 겸용)이 m1 은 20, m5 는 0 이라 m5 가 100% 까지 썼다. 같은 계정을 쓰는 맥에는 같은 값을 걸 것.
- **blocked-handicap 의 raw 는 숫자인 창만으로 센다.** 예전엔 5h·7d 가 **둘 다** 숫자일 때만 max 를 셌고 아니면 0 이라, 5h 가 `-` 인 계정은 handicap 상한이 걸리지 않았다(2026-11-12, EDF 시험에서 발견 — 7d 77% + handicap 30 이 후보로 남았다).
- **초기화권(Claude Code 의 `cedar_ember`)을 ccswitch 가 쓴다**(2026-12-09). 사용량 조회에 `?cedar_ember=1` 을 붙이면 `cedar_ember.grants[]` 가 온다 — 🔴 **머리글이 Claude Code 와 같아야 한다**(`USAGE_API_UA="claude-cli/… (external, cli)"` + `x-app: cli`). 예전 UA(`claude-code/2.1`)로는 모든 계정이 `eligible:false, ineligible_reason:"surface"` 라 「권이 없다」로 보였다. `save_reset_grant` 가 7d(`clears` 에 `seven_day`)를 지우는 권 중 남은(`resets_left>0`)·쓸 수 있는 것을 `reset-grant/account-N`(「id 끝epoch」)에 남긴다(대상 아님 응답이면 손대지 않음). 쓰기는 `POST /api/organizations/<org>/reset_rate_limits {program:"cedar_ember", grant_id, request_id}` — `request_id` 는 `^[A-Za-z0-9_-]{1,64}$`(재시도 중복 방지 키). 결과 `reset` 이면 7d 가 지워지고 **자연 리셋 시각은 그대로**(`gives_back_weekly:false`). 언제 쓰나(`reset_grant_due`): ① 7d 포화·handicap 상한인데 7d 만 지우면 다시 쓸 수 있을 때 ② 기한(`reset_grant_deadline` — 권 끝, 로그인(`login-expiry/account-N`)이 먼저 끝나면 로그인 끝)이 `RESET_GRANT_LEAD`(30분) 안이고 7d>0. 로그인이 이미 끝났으면 쓰지 않는다(쓸 토큰이 없어 10분마다 실패 기록만 남는다). 2026-12-22 m6 19번은 로그인이 12-24 05:37, 권이 12-25 16:59 에 끝나 권 끝만 보면 권을 버릴 뻔했다. ①의 예외 둘: **자연 리셋이 기한보다 먼저이고 더 가까우면 아낀다**(`RESET_HOLD_AT` — 곧 거저 지워지니 옮겼다가 리셋 뒤에 쓴다. 옮길 계정이 없으면 아끼지 않는다), **7d 가 `RESET_GRANT_MIN_SEVEN`(90) 미만이면 쓰지 않는다**(unstick 이 포화 기준을 낮춰 부르는데 한도 창은 Fable 한도에도 뜬다 — 상한에 닿은 handicap 계정은 예외). 쓰는 곳: tick 긴급 경로(옮기기 전에 지금 계정) · tick 매분 캐시 점검(쉬는 계정 — 이미 자연 리셋된 캐시는 건너뜀) · `cmd_switch_lowest`(`claim_due_reset_grants claim`, 쓴 줄은 7d 0 으로 고쳐 고른다) · 미리보기는 `simulate`(쓰지 않고 쓴 셈만). 실패하면 `.tried` 로 10분 쉰다. picker 는 권이 남은 계정을 **reset-grant** tier 로 먼저 채운다(권 끝 이른 쪽 → 지금 계정 → handicap 작은 쪽 → 7d 리셋 이른 쪽 → 7d 높은 쪽, hysteresis 우회) — 차면 초기화하므로 먼저 써도 버리지 않는다. Claude Code 는 벽에서 묻고 쓰는데 ccswitch 가 99% 에서 옮기니 그 물음이 영영 안 뜬다 — 그래서 직접 쓴다. Fable 권(`seven_day_overage_included` 만 지움)은 다루지 않는다. 기록 `reset-claims.log` 는 hub 가 텔레그램으로 옮긴다(`--reset-claims-new`).
- Picker tier 순서 (중요): stale > **cold-fable** > **fable-first** > **reset-grant** > cold > **edf** > **expiring** > healthy >  ← Fable 잔량이 tier 보다 우선. cold 는 Fable 여유 유무로 둘로 갈라진다(`cold_fable_num` / `cold_num`). 이렇게 안 하면 Fable 100% 계정이 "5h 가 0" 이라는 이유만으로 계속 뽑힌다(2026-08 실제 버그). maxed-extra-alt > maxed-extra > maxed-no-extra > blocked-handicap. healthy 는 handicap 유무로 나누지 않음 — handicap 은 `adjusted` 에만 반영되고, handicap 계정도 adjusted 최저면 healthy tier 에서 선택됨. handicap 의 강한 회피는 blocked-handicap(raw+handicap>=100) 에서만 발동. Tie-break: lowest `adjusted` → smallest `seven_rem` (0 은 `+∞` 로 정규화 — 미상 reset 이 이기지 않게) → lowest `num`.
- **maxed-no-extra(전부 포화)는 가장 빨리 다시 쓸 수 있는 계정을 고른다** — `saturated_back_in` (막힌 창마다 리셋까지 남은 시간, 둘 다 막혔으면 늦은 쪽, 모르면 맨 뒤). 예전엔 adjusted → 7d 리셋 순이라 5h 만 막힌 계정의 5h 리셋을 보지 못했다.
- **사용량 API 의 `"five_hour": null` 은 정상 응답이다** — 5h 창이 열려 있지 않은 계정(5h 0). 예전엔 `.five_hour.utilization` 이 없으면 「unexpected usage API response」 로 버려, 실제 7d 100% 인 8번이 이틀 전 캐시(48%)로 남아 picker 가 꽉 찬 계정으로 옮겼다(2026-10-31). `five_hour` 키가 아예 없을 때만 오류.
- **5h 제한이 없는 계정(Ultra, 2026-11~ 단계적)도 `"five_hour": null` 이다** — 창이 안 열린 계정과 모양이 같아 cold 로 뽑혀 정기 조회마다 건드려졌다(2026-11-01: 12번 하루 10번). 등급(`rateLimitTier`)은 전부 `default_claude_max_20x` 라 못 가른다. `cmd_refresh` 가 claude 를 돌리면(rc 0) `five-hour/touched-<번호>-<메일>` 에 시각을 남기고, gather 가 건드린 지 1분~5시간 안인데 실측 5h 가 null 이면 `five-hour/none-…` 을 만든다. 창이 열린 응답(5h 리셋 시각 있음)을 보면 지운다. 기록이 있으면 row 의 5h 를 `-` 로 둬 포화·cold 판정에서 저절로 빠진다(숫자 검사를 하는 함수들이라). 5h 포화 판정은 언제나 실측을 따른다 — 기록은 null 인 row 에만 쓰인다.
- **「제한 없음」은 쓰이는 모습으로도 판정한다**(`note_used_without_five_hour`, `fetch_account_utilization` 이 캐시를 덮기 직전). 직전 조회에도 지금도 5h 창이 없는데 그 사이 7d 가 올랐으면 `none-…` 을 만든다 — 5h 제한이 있으면 쓰는 순간 창이 열려 5시간 남는다. 직전 조회가 1분~5시간 안일 때만 본다. 🔴 위 touched 판정은 `--refresh` 로 건드린 계정에만 생기는데 **지금 쓰는 계정은 건드리지 않아 끝내 판별되지 않았다** — 2026-11-02 현재 계정 2번이 5h 창 없이 7d 3→18→30→42% 로 쓰이는 동안 cold 로 남아, 23시간 뒤 리셋되는 7d 6% 계정(expiring)을 이겼다. 같은 날 7번은 쓰자 5h 창이 열렸다 — 계정마다 다르니 일괄 옵션이 아니라 계정별로 본다.
- adjusted 의 `urgency_bonus` 는 `raw_max < 100` 일 때만 적용. 포화 계정에 보너스를 주면 7d=100 인 죽은 계정이 adjusted 66 으로 보여 hysteresis 가 전환을 막는다(2026-09 실제 버그).
- Hysteresis 는 **현재 계정이 포화(`is_saturated`, 5h/7d ≥ 99)면 우회**. `cmd_switch_lowest` 와 `cmd_show_usage` 양쪽에 같은 검사가 있어야 표의 "Next target" 과 실제 동작이 일치한다.
- Hysteresis (`HYSTERESIS_DELTA`, 기본 10%p) 는 current+target 둘 다 `status=="ok"` 일 때만 switch 차단. `stale`/`cold`/`estimated`/`blocked-handicap` 은 우회.

- **자격증명 저장소는 둘이다**(키체인 `Claude Code-credentials` / 키체인이 잠긴 ssh 세션용 `~/.claude/.credentials.json`). 서로 다른 계정일 수 있다. 백업은 `backup_live_credentials` 로 **토큰 주인(프로필 API `/api/oauth/profile`)의 칸에만** 쓴다. `.claude.json` 의 `oauthAccount` 를 믿고 쓰면 남의 토큰이 들어간다(2026-09: 1·2번 칸이 같은 토큰 → 폐기). 주인 확인 실패·더 오래된 토큰이면 쓰지 않는다.
- **키체인 맥에 `<풀>/.credentials.json` 이 남아 있으면 전환이 떠 있는 세션에 안 닿는다**(파일의 내용이 아니라 존재가 문제 — Claude Code 가 변경 감지를 이 파일의 mtime 으로 한다. 2026-08 m1, 10-29 m5). tick 이 cron.log 에, `--show-usage` 가 표 아래에 알린다(`leftover_credentials_file`). 키체인이 잠긴 세션이 쓰는 중일 수 있어 지우지 않는다.
- live 에 쓸 때(`write_credentials`)는 Claude Code 와 같은 규칙: 키체인이 되면 키체인만, 잠겼으면 파일. 같은 토큰을 두 저장소에 넣지 말 것 — 한쪽이 갱신(회전)하면 다른 쪽이 무효가 된다.
- 풀 폴더 키체인 이름: 기본 폴더는 `Claude Code-credentials`, 그 밖은 `Claude Code-credentials-<sha256(폴더 절대경로) 앞 8자>`. default 풀은 `CLAUDE_CONFIG_DIR` 를 **비운 채** 띄운다(명시하면 접미사 이름을 찾는다). **같은 토큰을 두 저장소·두 풀에 두지 말 것** — 한쪽이 갱신(회전)하면 다른 쪽이 무효가 된다(2026-09-26 실제로 로그인이 풀림). 풀 전환은 백업 칸 ↔ 풀 저장소로 옮기는 것이고, 배타 규칙이 동시 사용을 막는다.

## 테스트

- `bash -n ccswitch.sh` — syntax 체크
- **`bash tests/run.sh [묶음]`** — 자동 시험(몇 초). HOME 을 임시 폴더로 바꾸고 curl·tmux 를 가짜로 끼워 실제 계정·세션·API 에 닿지 않는다. picker·초기화권·unstick 을 고치면 반드시 돌리고, 버그를 고칠 땐 그 경우를 `tests/test-*.sh` 에 더한다.
- `--show-usage` — 가장 가벼운 end-to-end smoke test (캐시 활용)
- cron 환경 재현 (역사적으로 `USER` 회귀가 발생했던 환경):
  ```bash
  env -i HOME="$HOME" PATH="/usr/bin:/bin:/usr/sbin:/sbin" \
    /opt/homebrew/bin/bash ./ccswitch.sh --switch-lowest
  ```
- Picker 단위 테스트 (수작업 TSV 입력). zsh 는 `status` 가 readonly 라 반드시 `bash` 사용:
  ```bash
  bash -c 'source ./ccswitch.sh
  printf "3\x1fa@x\x1f0\x1f55\x1f0\x1f55\x1fok\x1f0\x1f120000\x1ffalse\x1f0\n" | pick_from_usage_data ""'
  ```

## 커밋 시

- 커밋 메시지는 한글로.
- push 전 sanity 체크: `grep -nE "sglim|/Users/" ccswitch.sh ccswitch-statusbar` — 개인 경로 누출 없어야 함.
