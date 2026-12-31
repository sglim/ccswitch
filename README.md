# ccswitch

**[Claude Code](https://docs.claude.com/en/docs/claude-code) 다계정 자동 전환기 — macOS 전용.**

여러 Claude 계정을 자동으로 돌려가며 사용해서, 한 계정의 5시간/주간 한도가 차도 작업이 막히지 않게 합니다. ccswitch 는 지금 시점에 가장 여유가 많은 계정을 골라 Claude Code 에 넘기고, LaunchAgent 가 1분마다 현재 계정을 검사해 100% 포화 시 즉시 전환하며 매시 정각에 정기 재평가합니다.

> macOS 전용입니다. 로그인 키체인 (`/usr/bin/security`), `launchd`, `osascript` 알림과의 통합이 핵심이라서 그렇습니다. 스크립트 안에 best-effort 수준의 Linux/WSL 분기가 일부 있지만 공식 지원 계획은 없습니다.
>
> **Windows (Git Bash)** 에서도 돕니다 — 아래 「Windows」 절.

---

## 주요 기능

- **다계정 관리** — 각 계정의 OAuth credential + config 를 `~/.claude-switch-backup` 에 안정된 계정 번호로 백업
- **최저 사용량 계정으로 전환** — 관리 중인 모든 계정에 대해 (실제 switch 없이) Anthropic `/api/oauth/usage` 를 호출하고 tier 기반 알고리즘으로 최적 후보 선택
- **계정별 handicap** — 덜 쓰고 싶은 계정 (예: 개인 계정) 에 가중치를 줘서 picker 가 일부러 회피하도록 설정
- **LaunchAgent 자동 전환 (매분 tick)** — 1분마다 현재 계정만 가볍게 검사해서 **100% 포화 시 즉시 전환**, 그 외엔 **매시 한 번 정기 전환**(PC 마다 다른 분 — 조회가 한꺼번에 몰리지 않게). Aqua GUI 세션 안에서 돌기 때문에 키체인 접근과 macOS 알림이 정상 동작 (cron 도 지원되지만 키체인 접근 불가)
- **메뉴바 위젯 (SwiftBar/xbar)** — 캐시 전용 readout 으로 현재 active 계정 + 계정별 5h/7d/extra-usage 표시, 클릭 한 번으로 "최저 계정 전환"
- **새 데몬 없음** — bash 스크립트 하나 + 선택적 plist. 나머지는 시스템의 `launchd` + `security` + `curl` + `jq`

---

## 요구 사항

| | |
|---|---|
| OS | macOS (Darwin) |
| Shell | `/opt/homebrew/bin/bash` 또는 bash 3.2+ |
| 도구 | `jq`, `curl` — `brew install jq curl` |
| Claude Code | 설치되어 있고 최소 1개 계정 로그인 상태 |
| 선택 | 메뉴바 위젯용 [SwiftBar](https://swiftbar.app) |

---

## 설치

```bash
git clone git@github.com:sglim/ccswitch.git ~/repos/ccswitch
cd ~/repos/ccswitch
./install.sh              # ~/.local/bin 에 심볼릭 링크만
./install.sh --agent      # + 자동 전환 LaunchAgent 활성화 (매분 tick)
./install.sh --statusbar  # + SwiftBar 플러그인 (10초 refresh)
./install.sh --all        # 전부 다
./install.sh --uninstall  # 링크 제거 (~/.claude-switch-backup 데이터는 보존)
```

`~/.local/bin` 이 PATH 에 없다면 추가:

```bash
export PATH="$HOME/.local/bin:$PATH"   # ~/.zshrc 또는 ~/.bashrc 에
```

---

## 빠른 시작

```bash
# 1) 현재 로그인된 Claude Code 계정을 등록:
ccswitch.sh --add-account

# 2) `claude /logout`, 다른 계정으로 로그인 후 등록:
ccswitch.sh --add-account

# 3) 관리하고 싶은 모든 계정에 대해 반복.
ccswitch.sh --list

# 4) 전체 사용량 표 (switch 없이 조회):
ccswitch.sh --show-usage

# 5) 지금 가장 여유 있는 계정으로 전환:
ccswitch.sh --switch-lowest

# 6) 자동 전환 활성화 (포화 시 즉시 + 매시 정기):
ccswitch.sh --agent-install
```

Picker 출력 예시:

```
    #  Email                              5h%  5h-rst   7d%  7d-rst  Handicap  Adjusted  Ext
    1  alice@example.com                   0       -    48   4d10h         0        48  69%
*   2  alice-personal@example.com         20     37m    10   4d18h        30        50  22%
    3  alice-work@example.com              0       -    64    3h7m         0        19    -
Next target: Account-3 (cold-warmup — 5h window untouched)
```

값 옆 `?` 표시는 API 호출 실패 시 (예: 토큰 만료) 로컬 캐시에서 가져온 추정치라는 의미입니다.

---

## 명령어

| 명령 | 설명 |
|---|---|
| `--add-account` | 현재 active 인 Claude Code 계정을 관리 대상으로 등록 |
| `--remove-account <num>` | 관리 대상에서 제거 (백업 데이터는 보존) |
| `--list` | 관리 중인 계정 목록, `*` 는 active 표시. 계정마다 `[access 남은 시간 · refresh 남은 시간]` (API 호출 없음) |
| `--switch` | `sequence.json` 순서대로 다음 계정 round-robin |
| `--switch-to <num\|email\|"email (org)">` | 특정 계정으로 전환 |
| `--switch-lowest` | picker 가 추천하는 계정으로 전환 |
| `--show-usage` | 사용량 표 출력 (switch 안 함, 2분 API 캐시 활용 — `CCSWITCH_USAGE_CACHE_TTL=0` 으로 강제 조회) |
| `--set-handicap <num> <pct>` | 계정별 handicap 설정 (0–100); 클수록 picker 가 회피 |
| `--why <명령>` | picker 판단 근거를 stderr 로 출력 (예: `--why --show-usage`). **LLM·API 호출 없음** — 이미 계산된 값을 찍기만 하므로 결과가 달라지지 않고 비용·지연도 0 |
| `--fable-priority [on\|off]` | **Fable 우선 모드** 토글 (기본 off). 인자 없이 실행하면 현재 상태 표시 |
| `--set-fable-handicap <num> <pct>` | 계정별 **Fable handicap** (0–100). 100 = 그 계정 Fable 을 가장 마지막에 사용 |
| `--refresh [num...]` | 만료된 백업 토큰을 `claude doctor` 로 갱신해 사용량을 다시 볼 수 있게 한다. 지금 쓰는 계정은 제외. 모델을 부르지 않아 5h 창·과금 없음. 이미 죽은 토큰은 재로그인 안내. `--tick` 이 매시 sweep 1분 전에 자동으로도 돌린다 |
| `--relogin <num>` | **전환하지 않고** 그 계정만 다시 로그인한다 — refresh 가 만료된 계정(`--list` 의 `refresh 만료`)용. 임시 설정 폴더에서 `claude auth login` 을 띄우고(브라우저가 안 열리면 주소를 열어 받은 코드를 붙여 넣는다 — ssh 로 들어와도 된다), 로그인한 계정이 그 번호의 계정일 때만 백업 칸에 저장. 지금 세션들의 로그인은 그대로다 |
| `--relogin-tg <num> [맥]` | (hub 맥에서) 그 맥·계정 로그인 링크를 **텔레그램으로** 보낸다. 폰에서 로그인하고 나온 코드를 답장하면 그 맥이 저장하고 hub 가 「✅」로 답한다. hub 는 매시 모든 맥의 만료 임박 로그인을 스스로 보낸다(아래 「텔레그램으로 다시 로그인」) |
| `--add-login <email>` | **지금 계정은 그대로 두고** 새 계정을 로그인해 추가한다. `--relogin` 과 같은 임시 설정 폴더에서 `claude auth login` 을 띄운다. 지금 세션에서 `/login` 으로 바꾼 뒤 `--add-account` 하면 그 `/login` 이 원래 계정의 refresh token 을 폐기해 백업 칸에 죽은 토큰이 남는다 — 새 계정은 이걸로 넣는다 |
| `--sync-current` | 현재 계정 백업을 live 키체인/config 로 새로고침 |
| `--agent-install` | macOS LaunchAgent 설치 (매분 `--tick`) |
| `--tick` | LaunchAgent 용 1분 tick: ①현재 계정 100% 포화 시 즉시 전환 ②다른 계정의 7d 주간한도가 방금 리셋되면 그 계정으로 즉시 전환 ③매시 sweep 1분 전에 만료된 백업 토큰 자동 갱신(`--refresh`, 긴급 판정 뒤에 최대 `CCSWITCH_AUTO_REFRESH_BUDGET`초(기본 25), `CCSWITCH_AUTO_REFRESH=0` 이면 끔) ④매시 한 번 정기 switch-lowest (분은 호스트 이름 해시로 PC 마다 다름, `CCSWITCH_SWEEP_MINUTE=0..59` 로 고정). 그 외엔 no-op |
| `--unstick` | tmux 칸에 뜬 Claude Code 한도 고르기 창을 1번(Stop)으로만 닫고, 입력창이 비었으면 「이어 가기」 한 줄을 넣는다(3번 usage credits 는 절대 고르지 않음). `~/.claude-switch-backup/unstick-on` 이 있는 맥에서는 `--tick` 이 매분 한다. 같은 칸이 5분 안에 또 막히면 지금 계정을 막힌 것으로 보고 다시 고른다. 창 없이 입력창 아래에 한도 띠(`Usage limit reached · … resets …`)만 뜬 채 멈춘 칸에는, 지금 계정에 여유가 있으면 「이어 가기」 한 줄만 넣는다. ssh 칸과 이름·폴더에 `private` 이 든 칸은 보지 않는다 |
| `--agent-status` | `launchctl print` 으로 agent 상태 |
| `--agent-kick` | agent 즉시 트리거 (`launchctl kickstart`) |
| `--agent-remove` | LaunchAgent 제거 (`~/.claude-switch-backup` 보존) |
| `--cron-install` | 레거시: cron 항목 설치 (macOS 에선 키체인 접근 불가 — agent 권장) |
| `--cron-status` / `--cron-log [N]` / `--cron-remove` | 레거시 cron 제어 |
| (인자 없음) / `--tui` | **계정 관리판(TUI)**: 풀별 사용량 표(60초마다 갱신, `CCSWITCH_TUI_INTERVAL`), `↑↓`/번호 선택 · `Enter` 전환 · `c` claude 띄우기(tmux 안이면 새 창) · `p` 다음 풀 · `r` 새로고침 · `h` handicap · `f` Fable 우선 · `a` 자동 전환 켜기/끄기 · `q` 끝. 터미널이 아니면 도움말 |
| `--pool <name> <명령>` | 그 **풀**에 명령 적용(기본 `default` = `~/.claude`, `CCSWITCH_POOL` 도 됨). 모든 명령 앞에 붙일 수 있다 |
| `claude [claude 인자]` | 풀 폴더로 claude 실행(default 풀은 `CLAUDE_CONFIG_DIR` 없이). 셸의 `claude` 를 이걸로 감싸도 된다 |
| `--pool-list` | 풀 목록 — 폴더·계정·지금 계정 |
| `--pool-add <name> <dir> <num…>` | 풀 추가. 공유 항목(settings·skills·plugins·projects…)은 `~/.claude` 로 링크, 쓸 수 있는 첫 계정으로 전환 |
| `--pool-set <name> <num…>` | 풀의 계정 목록 변경(default 도) |
| `--pool-remove <name>` | 풀 삭제. 폴더의 로그인 정보는 백업 칸으로 되돌리고 지운다 |
| `--help` | 도움말 |

**풀**: 설정 폴더 하나 + 그 폴더가 돌려 쓰는 계정 목록. 풀 안에서는 토큰을 갈아 끼워 그 폴더의 세션 전부가 함께 바뀐다(예전 방식 그대로). `.pools` 가 없으면 모든 계정이 든 `default` 풀 하나다. **한 계정은 동시에 한 풀에서만** 쓴다 — 다른 풀이 쓰는 계정은 전환·picker·tick 에서 빠진다. `--tick` 은 모든 풀을 차례로 돈다.

`--switch-to` 는 계정 번호, 이메일, 또는 같은 이메일이 여러 org 에 속할 경우 `"email (org)"` 형식으로 지정 가능.

---

## Picker 알고리즘

각 계정에 **adjusted 점수**를 부여하고 tier 기반 우선순위로 선택. 낮을수록 좋음.

```
adjusted = max(5h%, 7d%) + handicap − urgency_bonus
urgency_bonus = max(0, 48 − binding_window_hours_until_reset)   # 48h 램프
```

- `binding_window` = 5h/7d 중 사용률이 더 높은 쪽 (먼저 rate-limit 걸리는 윈도우).
- `urgency_bonus` 는 **이미 포화(raw_max ≥ 100)된 계정에는 적용되지 않음** — "곧 리셋되니 지금 써라" 는 전제가 쓸 게 남아 있을 때만 성립한다. 이 예외가 없으면 7d=100 인 계정이 `adjusted 66` 처럼 보여 hysteresis 가 전환을 막는다.
- `urgency_bonus` 는 **handicap > 0 일 때는 적용되지 않음** — "덜 써라" 와 "임박했으니 써라" 가 서로 상쇄되는 걸 막기 위함.
- **Fable** 은 `adjusted` 에 섞지 않는다. Anthropic API 의 `limits[]` 안에 `kind:"weekly_scoped"`, `scope.model.display_name:"Fable"` 로 별도 주간 한도가 오며, picker 는 이를 **tier 우선순위**로만 쓴다. Fable 한도가 없는 계정은 `-1`(미지원)로 저장해 `0%`(여유 만땅)와 구분한다.
- `blocked-handicap` 판정은 **raw** `max + handicap >= 100` 기준 (urgency 보정 전). 임박 reset 보너스로 차단을 우회하는 것 방지.
- **handicap 은 상한으로 지킨다** — tick 이 매분 현재 계정을 보고 `raw + handicap >= 100` 이면 바로 다른 계정으로 옮긴다(handicap 20 = 80% 에서 멈춤). 다른 계정이 전부 포화여도 상한 넘은 계정에 머물지 않는다 — 그 몫은 남겨 둔다(같이 쓰는 Claude 채팅 등). 단, 맥 바깥에서 쓴 양(채팅 자체)은 막을 수 없다.
- handicap 은 **맥마다** `sequence.json` 에 저장된다. 같은 계정을 여러 맥에서 쓰면 맥마다 같은 값을 걸어야 한다.

### Fable 우선 모드 (선택, 기본 off)

Fable 은 5h/7d 와 **별개의 주간 한도**로 걸립니다. Fable 을 주력으로 쓰면 "전체 사용량은 여유로운데 Fable 만 다 떨어진" 계정이 생기는데, 기본 picker 는 `adjusted` 만 보므로 그런 계정을 계속 고릅니다.

```bash
ccswitch.sh --fable-priority on     # Fable 잔량을 tier 보다 우선
ccswitch.sh --fable-priority off    # 기본 — adjusted 만 사용
ccswitch.sh --fable-priority        # 현재 상태 확인
```

| 모드 | 동작 |
|---|---|
| **off** (기본) | `adjusted = max(5h,7d)+handicap` 만 보고 선택. Fable 사용량은 표·위젯에 계속 표시되지만 **선택에는 영향 없음** |
| **on** | Fable 잔량이 tier 보다 우선. Fable 여유(0~99%)가 남은 계정을 먼저 쓰고, **전부 소진되면** 일반 사용량 기준으로 넘어감 |

설정은 `sequence.json` 의 `.settings.fablePriority` 에 저장됩니다. 일회성으로 바꾸려면 환경변수가 우선합니다:

```bash
CCSWITCH_FABLE_PRIORITY=on ccswitch.sh --switch-lowest
```

#### 특정 계정의 Fable 을 마지막에 쓰기

"이 계정 Fable 은 아껴두고 싶다" 는 경우 계정별 Fable handicap 을 겁니다. 일반 `handicap` 과 별개이며, **유효 Fable = 실제 사용률 + handicap** 으로 평가합니다.

```bash
ccswitch.sh --set-fable-handicap 4 100   # Account-4 Fable 을 가장 마지막에
ccswitch.sh --set-fable-handicap 4 30    # 30%p 만큼 후순위로
ccswitch.sh --set-fable-handicap 4 0     # 해제
```

`100` 을 주면 유효값이 항상 100 이상이 되어 Fable 여유 그룹에서 빠지고, **다른 계정 Fable 이 전부 소진된 뒤에야** 쓰입니다. 표에서는 `Fable` 컬럼이 `53+100` 처럼 표시돼 왜 안 뽑히는지 바로 보입니다.

설정은 `sequence.json` 의 `.accounts[num].fableHandicap` 에 저장되고, Fable 우선 모드가 **off 면 무시**됩니다.

on 일 때는 `--tick` 의 7d 리셋 fast-path 도 같은 규칙을 따릅니다 — Fable 여유 계정이 있으면 Fable 소진 계정으로는 점프하지 않습니다.

### Tier (높은 우선순위부터)

> 아래 **cold(Fable 여유)** / **fable-first** tier 는 Fable 우선 모드가 **on 일 때만** 활성화됩니다. off 면 그 둘은 비어 있고 tier 가 예전 구조(stale > cold > healthy > …)로 동작합니다.

| # | Tier | 진입 조건 |
|---|---|---|
| 1 | **stale** | `status=="unavailable"` — 토큰 만료, switch 로 refresh 유도 |
| 2 | **cold (Fable 여유)** | `5h=0` + `5h_reset` 없음 + **`7d < 90`**(`CCSWITCH_COLD_MAX_SEVEN`) **이면서 Fable 잔량 있음**(0~99%) — 5h 클럭 시작 목적 · 5h 제한이 없는 계정(Ultra — 건드린 뒤에도 5h 가 안 열린 계정, 표에 5h `-`)은 제외 |
| 3 | **fable-first** | healthy 계정 중 **Fable 주간 한도에 여유가 남은**(0~99%) 계정. Fable 사용률이 낮은(=많이 남은) 순. Fable 은 별도 주간 한도라 남아 있으면 먼저 쓰는 게 이득 |
| 3½ | **reset-grant** | 7d 를 지우는 **초기화권이 남은** 계정(표의 `Reset` 칸). 권이 먼저 끝나는 쪽 → 지금 계정 → 하루 안에 저절로 리셋되는 쪽 → 저절로 리셋된 뒤 권을 채울 시간이 없는 쪽 → handicap 이 작은 쪽 → 7d 리셋이 이른 쪽. 차면 옮기지 않고 초기화하고 계속 쓴다(아래 「초기화권」) |
| 4 | **cold (Fable 소진)** | cold 조건은 맞지만 Fable 이 100%(또는 미지원)인 계정. Fable 잔량이 tier 보다 우선하므로 여기로 밀린다 |
| 5 | **healthy** | 두 윈도우 모두 100% 미만. handicap 유무 무관 — handicap 은 `adjusted` 점수에만 반영되고 tier 를 나누지 않음. 따라서 handicap 계정이라도 adjusted 가 최저면 이 tier 에서 선택됨 |
| 6 | **maxed-with-extra (alt)** | 한 윈도우 100% 이지만 `hasExtraUsageEnabled` 이고 **현재 active 가 아닌** 계정 — 동등 후보 간 round-robin |
| 7 | **maxed-with-extra** | 4번과 동일하나 `current` 가 유일 후보일 때 |
| 8 | **maxed-no-extra** | 한 윈도우 100%, extra-usage 없음. 이 tier 안에서는 **가장 빨리 다시 쓸 수 있는 계정**(막힌 창이 모두 풀리는 시각이 가장 이른 것)을 고른다 — 풀리는 순간 전환·재시작 없이 바로 쓰게 |
| 9 | **blocked-handicap** | `handicap > 0 && raw_max + handicap >= 100` — handicap 포함 사용률이 100% 이상인 계정은 실사용에 여유가 있어도 최후의 fallback 으로만 선택 (handicap 의 "이 계정 아끼기" 의도를 지키는 안전장치) |

### 5h 제한이 없는 판 — 7d 리셋이 이른 계정부터 (EDF)

고를 수 있는 계정이 **모두** 5h 제한이 없으면(표의 5h 가 전부 `-`), healthy 의 adjusted 비교 대신 **7d 리셋이 가장 이른 계정**을 씁니다. 리셋되면 남은 주간 여유가 그냥 사라지므로, 마감이 이른 순서대로 소진해야 버리는 양이 가장 적습니다. 옵션 없이 자동으로 켜지고, 5h 가 숫자인 계정이 하나라도 있으면 예전 tier 그대로입니다.

- handicap 은 **상한**으로 작동합니다 — `7d + handicap >= 100` 이 되면 후보에서 빠집니다(handicap 20 = 7d 80% 까지만).
- 포화(7d 100%)된 계정·handicap 상한에 닿은 계정은 건너뛰고 다음으로 이른 계정을 씁니다.
- 방금 리셋된 계정은 리셋이 가장 늦은 계정이 되므로, tick 의 「7d 리셋 즉시 전환」도 이 판에서는 발동하지 않습니다(지금 계정이 포화면 예전처럼 옮깁니다).

### 초기화권 — 남은 계정을 먼저 채우고, 차면 초기화

Claude Code 계정에는 가끔 **한도 초기화권**이 들어온다(예: 「One full limit reset (November 2026)」 — 한 번 쓰면 7d 사용량을 0 으로 지운다. 자연 리셋 시각은 그대로, 정해진 날까지만 쓸 수 있다). Claude Code 는 한도 벽에 닿았을 때 「초기화할까요」 하고 묻는데, ccswitch 는 5h 90%, 7d 99% 에서 미리 다른 계정으로 옮기므로 그 물음이 뜨지 않는다. 그래서 ccswitch 가 직접 쓴다.

- 사용량 조회 때 같이 받는다(`/api/oauth/usage?cedar_ember=1`). 표의 `Reset` 칸이 남은 권이 끝나는 때다(`-` = 없음).
- 권이 남은 계정을 먼저 쓴다(tier **reset-grant**, hysteresis 우회).
- 그 계정이 7d 포화(99%)나 handicap 상한에 닿으면 **옮기지 않고 초기화**하고 계속 쓴다. 5h 가 막힌 거면(7d 를 지워도 못 쓰면) 쓰지 않고 평소처럼 옮긴다.
- 권이 끝나기 30분 전에는 7d 가 조금이라도 있으면 쓴다(`RESET_GRANT_LEAD`) — 버리느니 쓴다. 쉬는 계정이 찬 경우도 매분 캐시로 보고 쓴다. 로그인이 권보다 먼저 끝나면 로그인이 끝나기 30분 전에 쓴다 — 그 뒤엔 권을 쓸 토큰이 없다.
- 쓴 기록은 `~/.claude-switch-backup/reset-claims.log`. 텔레그램 hub 가 있으면 알린다(자기 맥은 매분, 다른 맥은 매시).
- 다루는 것은 7d 를 지우는 권뿐이다. Fable 권(Fable 몫만 지움)은 쓰지 않는다.

### Tie-break

각 tier 내부 순서:
1. 가장 낮은 `adjusted`
2. 그 다음 가장 짧은 `seven_rem` (7d 윈도우 reset 임박 계정 우선 — 어차피 곧 cap 갱신될 거니 먼저 소비)
3. 그 다음 가장 낮은 계정 번호 (결정적 fallback)

예외: **maxed-no-extra** 는 다시 쓸 수 있을 때까지 남은 시간(막힌 창이 모두 풀리는 시각)이 짧은 순, 동률이면 낮은 `adjusted`.

### Hysteresis

`--switch-lowest` 는 추천 target 이 current 계정 대비 미세하게만 좋을 때 switch 를 생략합니다 (기본 10%p 임계값). 호출별 override:

```bash
CCSWITCH_HYSTERESIS_DELTA=5 ccswitch.sh --switch-lowest
```

**현재 계정이 포화(5h 또는 7d ≥ 100)면 hysteresis 를 적용하지 않습니다** — 붙잡아 둬도 어차피 작업이 안 되므로 세션 유지의 의미가 없습니다.

`stale`, `cold`, `blocked-handicap` 결정도 **hysteresis 무시** — 계정 자체 이슈를 즉시 해소해야 하기 때문.

5h 제한이 없는 판(EDF)도 hysteresis 를 무시합니다 — 근거가 adjusted 차이가 아니라 리셋 순서이고, 리셋된 계정은 맨 뒤로 가므로 순서가 바뀌지 않아 세션이 오가지 않습니다.

---

### 사용량 조회가 막힐 때 (선택)

사용량 API 는 세션이 많으면 몇 분에서 몇십 분까지 429 를 준다. 상태줄 스크립트(`~/.claude/settings.json` 의 `statusLine`)가 받은 값을
파일로 남기면, 매분 점검이 그동안 그 값으로 한도를 본다. 스크립트에 이 한 줄을 더하면 된다(`$input` 은 받은 stdin JSON).

```bash
d=~/.claude-switch-backup/live-usage; [ -d "$d" ] && jq -r '.rate_limits | select(.seven_day.resets_at) | "\(.seven_day.resets_at|floor) \(.five_hour.used_percentage // "-") \(.seven_day.used_percentage|floor)"' <<<"$input" | while read -r r u; do echo "$u" > "$d/$r"; done
```

## LaunchAgent vs cron

| | LaunchAgent (`--agent-install`) | cron (`--cron-install`) |
|---|---|---|
| Aqua 세션 내 실행 | ✓ | ✗ |
| 로그인 키체인 읽기 | ✓ | 키체인 unlock 상태일 때만 |
| macOS 알림 표시 | ✓ | ✗ |
| 재부팅 후 생존 | ✓ | ✓ |
| 스케줄 | 매분 `--tick` (`StartInterval 60`): 포화 시 즉시 전환 + 매시 한 번 정기(PC 별 분) | `0 * * * *` |

**macOS 에서는 무조건 LaunchAgent 쓰세요.** cron 경로는 parity 와 edge case 용으로만 남겨둔 거고, macOS cron 은 키체인 접근이 안 돼서 `security find-generic-password` 가 빈 값을 반환하고 모든 fetch 가 실패합니다.

---

## SwiftBar 위젯

선택사항. SwiftBar 를 설치 (`brew install --cask swiftbar`) 한 다음:

```bash
./install.sh --statusbar
```

SwiftBar 를 아직 한 번도 띄우지 않았어도 됩니다 — 플러그인 폴더가 없으면 기본
자리(`~/Library/Application Support/SwiftBar/Plugins`)를 만들어 쓰고, SwiftBar 가
이미 다른 폴더를 쓰고 있으면(`com.ameba.SwiftBar` 의 `PluginDirectory`) 그쪽에 겁니다.

또는 수동 — 폴더는 SwiftBar 가 실제로 쓰는 곳으로:

```bash
SB=$(defaults read com.ameba.SwiftBar PluginDirectory \
     || echo "$HOME/Library/Application Support/SwiftBar/Plugins")
ln -s "$HOME/.local/bin/ccswitch-statusbar" "$SB/ccswitch.10s.sh"
```

파일명의 `10s` 접미사가 refresh 간격입니다 — `60s`, `5m` 등으로 변경 가능. 위젯은 `~/.claude-switch-backup/usage-cache/` 만 읽으므로 빈도가 높아도 API 호출 비용 0.

드롭다운에서 두 액션 제공:
- **Show usage (live, hits API)** — 터미널에서 `ccswitch.sh --show-usage`
- **Switch lowest** — `ccswitch.sh --switch-lowest`

---

## 파일 구조

```
~/.claude-switch-backup/
├── sequence.json                          # 계정 레지스트리 (정본)
├── configs/.claude-config-<N>-<email>.json
├── credentials/.claude-credentials-<N>-<email>.json
├── usage-cache/account-<N>                # 120초 TTL(CCSWITCH_USAGE_CACHE_TTL), fetch 성공 시마다 갱신
├── owner-cache                            # 토큰 sha256 → 주인(uuid, org). 토큰 만료까지 profile API 재호출 생략
└── cron.log                               # LaunchAgent / cron 출력 sink

~/Library/LaunchAgents/com.ccswitch.auto-switch.plist
```

LaunchAgent 제거 + 심볼릭 링크 uninstall 해도 `~/.claude-switch-backup` 은 **건드리지 않음**. 완전 초기화:

```bash
ccswitch.sh --agent-remove
rm -rf ~/.claude-switch-backup
```

---

## 시험

```bash
bash tests/run.sh            # 전부 (묶음을 나란히, 20초 안쪽)
bash tests/run.sh picker     # 한 묶음만
```

임시 `HOME` 에서 가짜 `curl`·`security`·`tmux`·`claude` 로 돌아 실제 계정·키체인·세션·API 에 닿지 않습니다. macOS 기본 bash 3.2 로 돕니다.

## 문제 해결

**"accessToken expired; skipping"** — 해당 계정의 OAuth 토큰 만료. 쉬는 계정은 약 8시간이면 이 상태가 된다. LaunchAgent 가 켜져 있으면 매시 sweep 1분 전에 `--refresh` 가 자동으로 갱신하고, 바로 보려면 `ccswitch.sh --refresh <num>`. ccswitch 는 토큰 refresh 를 직접 수행하지 않고 Claude Code(`claude doctor`)에게 맡긴다. 갱신이 「refresh 토큰이 이미 죽음」 으로 실패하면 macOS 알림이 한 번 뜬다 — 그 계정으로 `/login` 후 `--add-account`.

**텔레그램으로 다시 로그인** — 맥 앞에 앉아 `--relogin` 을 치는 대신 폰으로 끝낸다. 봇은 한 맥(**hub**)에만 둔다.
1. hub 는 정기 분(매시 한 번)에 자기와 등록된 맥들에 ssh 로 들어가, 48시간 안에 만료되거나 이미 죽은 로그인(지금 쓰는 계정 제외)마다 그 맥에서 `claude auth login` 을 tmux 안에 띄워 두게 하고, 받은 링크를 보낸다(`🔑 [맥 · 번호] 메일` · 조직 「개인/단체 — 이름」).
2. 폰에서 링크를 열어 그 계정·그 조직으로 로그인하고, 나온 코드를 그 메시지에 **답장**한다(기다리는 로그인이 하나뿐이면 그냥 보내도 된다).
3. hub 가 매분(40초 롱폴) 답장을 읽어 ssh 로 그 맥의 로그인에 코드를 넣고, 그 맥이 토큰 주인을 확인해 저장하면 결과를 답한다. 링크 메시지에는 받자마자 👀, 저장되면 👍, 안 되면 👎 반응을 단다. 로그인이 이미 닫혔으면 새 링크를 보낸다. 답이 없으면 12시간 뒤 다시 보낸다.

다른 맥에는 봇·설정·자동 전환이 없어도 된다 — 최신 ccswitch(`~/.local/bin/ccswitch.sh`)와 tmux, 그리고 hub 에서 비밀번호 없는 ssh 만 있으면 된다. 로그인은 키체인을 쓸 수 있는 화면 세션의 tmux 서버 안에서 띄우므로, 그 맥에 tmux 서버가 떠 있지 않으면 건너뛴다. 코드는 그 로그인(PKCE)에만 맞고 한 번 쓰면 끝이라 텔레그램에 남아도 다른 곳에서 못 쓴다. 봇은 설정한 채팅에서 온 글만 받는다. hub 의 설정(`sequence.json`):
```json
"settings": { "telegram": { "name": "m1", "hub": { "m3": "sglim@m3", "m5": "sglim@m5" },
                            "tokenVar": "MY_BOT_TOKEN", "chatVar": "MY_CHAT_ID" } }
```
- `name`: hub 자신의 이름, `hub`: 다른 맥 이름 → ssh 주소(메시지의 `[m5 · 4]`).
- 봇 토큰·채팅 ID 는 환경변수에서 읽는다(기본 이름 `CCSWITCH_TELEGRAM_BOT_TOKEN`·`CCSWITCH_TELEGRAM_CHAT_ID`, `tokenVar`·`chatVar` 로 바꿀 수 있음). LaunchAgent 는 셸 환경이 없어서 `~/.envrc` 의 `export` 줄을 읽는다. 값을 다른 파일에 옮겨 적지 않는다.
- 손으로: hub 에서 `ccswitch.sh --relogin-tg <번호> [맥 이름]`.
- **일부 계정은 다른 도구로 받기**: 그 계정이 있는 맥의 `sequence.json` 에 `"settings": { "reloginElsewhere": ["*@example.com"] }` 처럼 메일 꼴(glob)을 적으면, hub 는 그 맥의 그 계정을 건너뛴다(링크도, 답장 없는 코드의 행선지도). 다른 도구(슬랙 봇 등)는 그 맥에서 `ccswitch.sh --relogin-tg-prepare --elsewhere` 로 그 계정의 링크만 받아 보내고, 받은 코드는 `ccswitch.sh --relogin-tg-code <번호> --elsewhere` 의 표준입력으로 넣는다(텔레그램에 남은 옛 링크에 답한 코드는 그 계정에 넣지 않는다). 한 계정이 두 길로 가지 않는다. 맥마다 따로 정하므로, 설정이 없는 맥은 예전처럼 모두 텔레그램으로 간다.
- **자동으로 다시 로그인하는 계정**: hub 의 `sequence.json` 에 `"settings": { "telegram": { …, "autoRelogin": ["me@example.com"] } }` 처럼 메일 꼴(glob)을 적으면, 그 계정은 링크 대신 「자동으로 다시 로그인하겠습니다」 한 줄만 보낸다. 로그인은 hub 가 평소처럼 띄우고(`relogin-tg.<번호>/out` 에 링크), 다른 도구가 그 링크로 로그인을 끝내 `ccswitch.sh --relogin-tg-code <번호>` 에 코드를 넣은 뒤 그 글에 결과를 답글로 단다. 실패하면 그 도구가 답글에 링크를 붙이고, 그 답글에 코드로 답장하면 평소처럼 들어간다. 설정이 없으면 예전과 같다.

**로그인 만료 (refresh token)** — refresh token 은 **로그인한 때부터 28일로 고정**이고, 갱신(회전)하거나 그 계정을 써도 늘지 않는다. 늘리는 방법은 다시 로그인하는 것뿐이다. 표의 `Login` 칸이 만료까지 남은 시간이다(지금 쓰는 계정은 live 로그인 기준).
- **만료 24시간 전**: 「Claude Code 로그인 곧 만료」 알림을 한 번 보내고, `--show-usage` 에도 한 줄 남긴다. 다른 계정은 `ccswitch.sh --relogin <번호>`(전환하지 않음), 지금 쓰는 계정은 세션에서 `/login`.
- **만료됨(다른 계정)**: 「Claude Code 로그인 만료」 알림, 전환 후보에서 빠진다. `--relogin <번호>` 로 되살린다.
- **만료됨(지금 쓰는 계정)**: tick 이 매분 이 풀의 live 로그인을 보고, 죽었으면 바로 다른 계정으로 옮긴 뒤 알린다. 옮긴 뒤 `--relogin <번호>`, 옮길 계정이 없으면 세션에서 `/login`.
- 같은 토큰에는 한 번만 알린다. 만료 시각 전에 무효가 된 토큰(다른 곳에서 회전·로그아웃)은 알 수 없다. 알림 권한이 없으면 표시되지 않는다.

**`/status` 는 새 계정인데 quota 는 옛 계정에서 줄어듦 / 두 칸의 사용량이 똑같음** — macOS 에는 자격증명 저장소가 둘 있다(키체인, 그리고 키체인이 잠긴 ssh 세션이 쓰는 `~/.claude/.credentials.json`). 둘이 서로 다른 계정이 될 수 있어서, ccswitch 는 두 저장소의 토큰 주인을 프로필 API 로 확인해 **주인의 칸에만** 백업한다. 예전 버전은 `.claude.json` 이 말하는 계정 칸에 키체인 값을 무조건 써서 남의 토큰이 들어갔다. 이미 섞인 칸은 그 계정으로 다시 로그인한 뒤 `--sync-current`.

**「지금 로그인된 계정이 ccswitch 에 없어 전환하지 않는다」** — 등록하지 않은 계정으로 `/login` 해 둔 상태다. 전환하면 그 로그인이 지워지므로 자동 전환도 멈춘다. 계속 쓸 계정이면 `ccswitch.sh --add-account`, 버려도 되면 Claude Code 에서 `/logout` 한 뒤 다시 전환한다.

**LaunchAgent 가 발동 안 함** — `~/.claude-switch-backup/cron.log` 에서 에러 확인. `ccswitch.sh --agent-status` 로 `launchctl print` 결과 확인, `--agent-kick` 로 수동 트리거.

**`Adjusted` 가 `2` 같이 작게 나옴** — `urgency_bonus` 효과. reset 임박한 계정은 큰 보너스가 차감됨. `handicap > 0` 이면 보너스 자동 억제.

**알림이 안 옴** — "시스템 설정 > 알림 > Script Editor" (osascript 가 Script Editor 로 알림 전송) 가 허용되어 있는지 확인.

**잘 되다가 cron 설치 후 망가짐** — macOS cron 은 `USER` 환경변수 + 키체인 접근이 없음. LaunchAgent 로 재설치: `--cron-remove` 후 `--agent-install`.

---

## Windows (Git Bash)

[Git for Windows](https://gitforwindows.org/) 의 Git Bash 에서 그대로 돕니다(`jq` 필요). Claude Code 가 Windows 에서는 `~/.claude/.credentials.json` 을 쓰므로 linux 경로를 탑니다.

- `--agent-install` / `--agent-status` / `--agent-kick` / `--agent-remove` 는 LaunchAgent 대신 **작업 스케줄러**(`ccswitch-tick`, 매분 창 없이 `--tick`)를 다룹니다.
- tick 이 매분 지금 계정 토큰을 백업 칸에 옮기고, 30분마다 `--refresh` 로 쉬는 계정의 만료된 토큰을 갱신합니다(정기 분에서 15분 비켜서).
- 전환 직전에 대상 계정 access token 이 만료돼 있으면 먼저 갱신해 보고, 안 되면 옮기지 않습니다 — 폐기된 토큰을 live 에 쓰면 떠 있는 세션이 모두 「Login expired」로 멈춥니다.
- 계정 추가는 `--add-login <email>` 을 씁니다.

## License

MIT. `LICENSE` 파일 참조.

[claude-hud](https://github.com/Piebald-AI/claude-hud) 와 동일한 usage API 를 사용하며, 영감도 거기서 받았습니다.
