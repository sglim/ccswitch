#!/usr/bin/env bash

# Multi-Account Switcher for Claude Code
# Simple tool to manage and switch between multiple Claude Code accounts

set -euo pipefail

# launchd/cron invoke us with a minimal PATH (`/usr/bin:/bin:/usr/sbin:/sbin`),
# which does not include Homebrew. Without this line `jq`, `curl`,
# modern `bash`, etc. are not found.
export PATH="/opt/homebrew/bin:/usr/local/bin:${PATH:-/usr/bin:/bin:/usr/sbin:/sbin}"

# cron's environment lacks USER/LOGNAME on macOS. `security add-generic-password
# -a "$USER"` then aborts under `set -u`, killing perform_switch before any
# keychain write — the agent looks like it ran (cron fired, decision logged)
# but no actual switch happens. Backfill from `id -un` so the keychain
# account-attribute matches what an interactive session would write.
export USER="${USER:-$(id -un 2>/dev/null)}"
export LOGNAME="${LOGNAME:-$USER}"

# Windows(Git Bash) 의 jq 는 줄 끝에 CR 을 붙여 숫자 검사·read 가 깨진다. -b 로 끈다.
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) jq() { command jq -b "$@"; } ;; esac
# 작업 스케줄러로 뜬 Git Bash 에는 shasum(perl)이 PATH 에 없다. 인자(-a 256)는 무시하고 sha256sum 으로.
command -v shasum >/dev/null 2>&1 || shasum() { sha256sum; }

# Configuration
readonly BACKUP_DIR="$HOME/.claude-switch-backup"
readonly SEQUENCE_FILE="$BACKUP_DIR/sequence.json"
readonly CRON_LOG="$BACKUP_DIR/cron.log"

# LaunchAgent integration (macOS). User LaunchAgents run inside the Aqua
# GUI session, so `security` can read the login keychain and `osascript`
# can post notifications — neither works from a plain cron invocation.
readonly AGENT_LABEL="com.ccswitch.auto-switch"
readonly AGENT_PLIST="$HOME/Library/LaunchAgents/${AGENT_LABEL}.plist"

# Cron integration (Linux / legacy macOS). Kept for parity but on macOS
# prefer --agent-install which avoids the keychain/notification issues.
readonly CRON_MARKER="# ccswitch-auto-switch"
readonly CRON_SCHEDULE="0 * * * *"
readonly CRON_COMMAND="--tick"

# Anthropic OAuth usage API constants (see claude-hud usage-api.js)
readonly USAGE_API_URL="https://api.anthropic.com/api/oauth/usage"
readonly USAGE_API_BETA="oauth-2025-04-20"
# Claude Code 와 같은 머리글이어야 초기화권(cedar_ember)이 온다 — 아니면 「surface」로 대상에서 빠진다.
readonly USAGE_API_UA="claude-cli/2.1.283 (external, cli)"
readonly USAGE_API_TIMEOUT=5

# Per-account usage cache. Only display paths (--show-usage, TUI) read it;
# --switch-lowest (the LaunchAgent path) deliberately bypasses the cache by
# never setting CCSWITCH_USE_CACHE=1, so its decision always reflects current
# API state. The TTL used to be 10s, which meant nearly every manual
# --show-usage re-queried every account (9 calls, ~8s) and risked 429s.
# The tick rewrites the current account's cache every minute anyway, so a
# longer TTL only delays the *other* accounts' numbers.
# Force a live fetch: CCSWITCH_USAGE_CACHE_TTL=0 ccswitch.sh --show-usage
readonly USAGE_CACHE_DIR="$BACKUP_DIR/usage-cache"
# 상태줄 스크립트가 적는 사용량(live_usage). 폴더가 있을 때만 적게 해 두면 ccswitch 없는 맥에서는 아무 일도 없다.
readonly LIVE_USAGE_DIR="$BACKUP_DIR/live-usage"
readonly USAGE_CACHE_TTL="${CCSWITCH_USAGE_CACHE_TTL:-120}"
# 토큰 해시 → 주인(accountUuid, organizationUuid). creds_owner 참고.
readonly OWNER_CACHE_FILE="$BACKUP_DIR/owner-cache"
# tick 의 자동 갱신에 쓰는 시간 상한(초). 넘기면 남은 계정은 다음 시간으로.
# LaunchAgent 는 이전 tick 이 안 끝나면 그 분을 건너뛰므로 60초보다 한참 짧아야 함.
# doctor 타임아웃은 남은 시간으로 줄이지만 그 뒤 주인 확인(curl 10초 ×2)만큼은 넘칠 수 있음.
readonly AUTO_REFRESH_BUDGET="${CCSWITCH_AUTO_REFRESH_BUDGET:-25}"

# Switch hysteresis. If the picker's target is on a different account
# but its adjusted utilization is only this many percentage points
# lower than the current account, stay put. Avoids thrashing between
# near-equal accounts, which kills active Claude Code sessions on
# every cron tick. Override per-invocation with the env var.
readonly HYSTERESIS_DELTA="${CCSWITCH_HYSTERESIS_DELTA:-10}"

# cold-warmup tier 에 들어갈 수 있는 7d 사용률 상한.
# cold 의 목적은 "5h 창을 건드려 클럭을 시작해 두는 것" 인데, 주간 한도가
# 거의 찬 계정은 어차피 쓸 게 없어 그 투자가 의미 없다. 예전엔 조건이
# `seven != "100"` 이라는 문자열 비교였고, 7d=99% 인 계정이 cold 로 뽑혀
# 전환 직후 100% 로 확인되는 일이 있었다(2026-09 실제 사례).
readonly COLD_MAX_SEVEN="${CCSWITCH_COLD_MAX_SEVEN:-90}"

# --why / CCSWITCH_WHY=1 일 때 picker 의 분류 근거를 stderr 로 남긴다.
# LLM 을 쓰지 않는다 — 이미 계산해 놓고 버리던 값을 그대로 찍는 것뿐이라
# 결정 결과에 영향이 없고 비용·지연도 0 이다.
# stdout 은 pick_from_usage_data 의 계약(계정 번호 한 줄)이라 건드리지 않는다.
why() {
    [[ "${CCSWITCH_WHY:-0}" == "1" ]] || return 0
    printf '  %s\n' "$*" >&2
}

# 계정 번호를 폭 맞춰 찍는 why. 첫 인자가 번호, 나머지가 본문.
why_acct() {
    [[ "${CCSWITCH_WHY:-0}" == "1" ]] || return 0
    local n="$1"; shift
    printf '  %-3s %s\n' "$n" "$*" >&2
}

# cold-warmup 후보인가: 실측(status=ok) + 5h 미사용 + 5h 리셋 시각 미상 + 7d 에 실질 여유.
# picker 와 두 곳의 사유 메시지가 반드시 같은 판정을 써야 표와 실제가 어긋나지 않는다.
# 캐시 추정치는 cold 로 치지 않는다: 지난 5h 창이 끝났다는 것만으로 0 이 되므로 그 뒤에
# 누가 썼는지 모른다(2026-10-14: 토큰 만료로 추정치 「5h 0」 이던 15번(실제 5h 100%)이
# cold 로 뽑혀 5h 26%·7d 7% 인 9번을 이겼다).
# 「사실상 포화」 기준. 5h 는 90%, 7d 는 99% 에서 미리 넘어가 세션이 막히기 전에 옮긴다 —
# 100% 를 기다리면 이미 멈춘 뒤라 매분 tick 이라도 한동안 막혀 있다(5h 2026-10).
# 7d 도 같다: 사용량 API 가 99 를 주는 동안 주간 한도에 먼저 막혀 5분 넘게 멈췄다
# (2026-11-30 m6: 17번이 14:25:49 부터 막혔는데 tick 은 14:31:07 에야 100 을 봤다). 버리는 건 계정당 1% 안쪽이다.
# 5h 는 90 이다: 여러 세션이 한꺼번에 쓰면 1분에 2%p 넘게 오르고 조회가 몇 분 막히기도 해서, 99 를 보았을 때는
# 이미 멈춘 뒤다(2026-12-31: 62% 에서 20분 만에 100%). 5h 창은 곧 다시 열리니 남긴 몫은 그때 쓴다.
# 이 값은 긴급 전환·picker·hysteresis 관문·사유 메시지가 모두 같이 써야 한다 —
# 한쪽만 낮으면 문턱을 넘은 현재 계정을 picker 가 다시 골라 그 자리에 머문다.
# (cache_saturated 는 MTD 과금 회피용이라 실제 100% 기준을 그대로 쓴다.)
readonly EMERGENCY_FIVE="${CCSWITCH_EMERGENCY_FIVE:-90}"
EMERGENCY_SEVEN="${CCSWITCH_EMERGENCY_SEVEN:-99}"   # tick 이 빠르게 차는 계정에서 낮춘다(그 tick 안에서만)
# 전부 포화라 긴급 전환이 지금 계정에 머물렀으면, 이만큼은 매분 전 계정 조회를 다시 하지 않는다.
readonly EMERGENCY_HOLD_SECONDS=600

is_saturated() {
    local five="$1" seven="$2"
    [[ "$five" =~ ^[0-9]+$ ]] && (( five >= EMERGENCY_FIVE )) && return 0
    [[ "$seven" =~ ^[0-9]+$ ]] && (( seven >= EMERGENCY_SEVEN )) && return 0
    return 1
}

# 5h 창이 찼고 아직 풀리지 않았나. 풀릴 때가 지난 값은 옛 창의 것이라 보지 않는다.
five_hour_full() { # <5h%> <5h 풀리는 epoch> <지금 epoch>
    [[ "$1" =~ ^[0-9]+$ && "$2" =~ ^[0-9]+$ ]] || return 1
    (( $1 >= EMERGENCY_FIVE && $2 > $3 ))
}

# handicap 상한: handicap 이 있는 계정은 raw(숫자인 창의 max) + handicap >= 100 이면
# 더 쓰지 않는다 — 그 계정에 남겨 둘 몫이다(같이 쓰는 Claude 채팅 등). picker 의
# blocked-handicap·tick 의 매분 점검·hysteresis 우회가 모두 이 함수를 쓴다.
# 정기 sweep(한 시간에 한 번)에서만 보던 때는 상한을 넘겨 썼다(2026-11-14 m1: 77→82%).
over_handicap_cap() {
    local five="$1" seven="$2" handicap="$3" raw=0
    [[ "$handicap" =~ ^[0-9]+$ ]] && (( handicap > 0 )) || return 1
    [[ "$five" =~ ^[0-9]+$ ]] && raw=$five
    [[ "$seven" =~ ^[0-9]+$ ]] && (( seven > raw )) && raw=$seven
    (( raw + handicap >= 100 ))
}

# 포화 계정을 다시 쓸 수 있을 때까지 남은 초. is_saturated 와 같은 기준으로 막힌
# 창마다 리셋까지 남은 시간을 보고, 둘 다 막혔으면 늦은 쪽. 리셋 시각을 모르면
# (rem 0·빈 값) 999999999 — 아는 계정에 항상 진다.
saturated_back_in() {
    local five="$1" five_rem="$2" seven="$3" seven_rem="$4" back=0 r
    if [[ "$five" =~ ^[0-9]+$ ]] && (( five >= EMERGENCY_FIVE )); then
        r="$five_rem"; [[ "$r" =~ ^[0-9]+$ ]] && (( r > 0 )) || r=999999999
        (( r > back )) && back=$r
    fi
    if [[ "$seven" =~ ^[0-9]+$ ]] && (( seven >= EMERGENCY_SEVEN )); then
        r="$seven_rem"; [[ "$r" =~ ^[0-9]+$ ]] && (( r > 0 )) || r=999999999
        (( r > back )) && back=$r
    fi
    echo "$back"
}

# saturated_back_in 의 초 → "1d4h" / "3h12m" / "25m" / "?"(모름).
format_back_in() {
    local s="$1"
    if (( s >= 999999999 )); then echo "?"
    elif (( s >= 86400 )); then echo "$(( s / 86400 ))d$(( s % 86400 / 3600 ))h"
    elif (( s >= 3600 )); then echo "$(( s / 3600 ))h$(( s % 3600 / 60 ))m"
    else echo "$(( s / 60 ))m"
    fi
}

is_cold_candidate() {
    local five="$1" five_rem="$2" seven="$3" status="$4"
    [[ "$status" == "ok" ]] || return 1
    [[ "$five" == "0" ]] || return 1
    [[ -z "$five_rem" || "$five_rem" == "0" ]] || return 1
    [[ "$seven" =~ ^[0-9]+$ ]] || return 1
    (( seven < COLD_MAX_SEVEN ))
}

# 5h 제한이 없는 계정. Max 20x 가 Ultra 로 바뀌며 5h 한도가 계정마다 단계적으로
# 없어진다(2026-11). 그런 계정도 API 는 "five_hour": null 을 줘서 5h 창이 아직 안
# 열린 계정과 모양이 같고, 그대로 두면 cold 로 뽑혀 정기 조회마다 건드려진다
# (2026-11-01: 12번이 하루 10번). 등급(rateLimitTier)으로는 못 가른다 — 같은
# max_20x 라도 아직 5h 가 있는 계정이 있다. 그래서 claude 를 실제로 돌린 뒤에도
# 창이 안 열렸으면 「제한 없음」으로 남기고, 창이 열린 응답을 보면 지운다.
# 표·row 에서는 5h 를 「-」로 둔다 — 숫자가 아니라 포화·cold 판정에서 저절로 빠진다.
readonly FIVE_HOUR_STATE_DIR="$BACKUP_DIR/five-hour"

# 터칭(claude -p)이 모델을 한 번 불렀다 — 5h 제한이 있으면 지금 창이 열렸어야 한다.
mark_five_hour_touched() {
    /bin/mkdir -p "$FIVE_HOUR_STATE_DIR" 2>/dev/null || return 0
    date +%s > "$FIVE_HOUR_STATE_DIR/touched-$1-$2" 2>/dev/null || true
}

# 실측 응답으로 「제한 없음」 기록을 고친다. $3 = 5h 리셋 epoch(0 = five_hour null).
# 건드린 지 1분~4시간 반 안이면 판단한다: 1분은 사용량 반영 지연. 창이 닫히는 시각은 5시간보다 몇 분
# 앞으로 맞춰져(06:38 에 열린 창이 11:30 에 닫힘) 5시간 가까이까지 보면 닫힌 창을 「제한 없음」으로 잘못 적는다.
readonly FIVE_HOUR_JUDGE_SECONDS=16200
update_no_five_hour() {
    local none="$FIVE_HOUR_STATE_DIR/none-$1-$2" touched="$FIVE_HOUR_STATE_DIR/touched-$1-$2" at age
    if (( $3 > 0 )); then
        /bin/rm -f "$none"
        return 0
    fi
    [[ -f "$touched" ]] && read -r at < "$touched" && [[ "$at" =~ ^[0-9]+$ ]] || return 0
    age=$(( $(date +%s) - at ))
    if (( age >= 60 && age < FIVE_HOUR_JUDGE_SECONDS )); then
        : > "$none"
    fi
    return 0
}

has_no_five_hour() { [[ -f "$FIVE_HOUR_STATE_DIR/none-$1-$2" ]]; }

# 5h 창 없이 쓰인 것을 보았다 — 직전 조회에도 지금도 5h 창이 없는데 그 사이 7d 가
# 올랐다. 5h 제한이 있는 계정이면 쓰는 순간 창이 열려 5시간 동안 남는다.
# 위 touched 판정은 --refresh 로 건드린 계정에만 생기는데, 지금 쓰는 계정은 건드리지
# 않아서 끝내 판별되지 않았다(2026-11-02: 현재 계정 2번이 5h 창 없이 7d 3→18→30→42%
# 로 쓰이는 동안 cold 로 남아, 23시간 뒤 리셋되는 7d 6% 계정을 이겼다).
# $3·$4 = 직전·지금 7d, $5 = 직전 조회 뒤 지난 초. 1분~4시간 반 안일 때만 본다
# (1분 = 사용량 반영 지연, 그 뒤 = 그사이 창이 열렸다 닫혔을 수 있음).
note_used_without_five_hour() {
    [[ "$3" =~ ^[0-9]+$ && "$4" =~ ^[0-9]+$ && "$5" =~ ^[0-9]+$ ]] || return 0
    (( $4 > $3 && $5 >= 60 && $5 < FIVE_HOUR_JUDGE_SECONDS )) || return 0
    /bin/mkdir -p "$FIVE_HOUR_STATE_DIR" 2>/dev/null || return 0
    : > "$FIVE_HOUR_STATE_DIR/none-$1-$2" 2>/dev/null || true
}

# 주간 한도가 곧 리셋되는데 아직 여유가 남은 계정 — 안 쓰면 그 여유가 그대로
# 버려진다. urgency_bonus 만으로는 이걸 못 살린다: 방금 리셋된 계정은 raw 가 0
# 이라 adjusted 가 0 이고, adjusted 는 0 아래로 안 내려가므로 임박 계정이
# 아무리 급해도 못 이긴다(2026-10: 7d 35%·리셋 16시간 남은 계정이 adjusted 2 로
# 방금 리셋된 0 짜리에게 졌다). 그래서 점수가 아니라 tier 로 올린다.
# cold 보다 아래에 두는 이유: 5h 클럭을 시작해 두는 투자가 한 번은 먼저다.
# 7d 상한은 100(= 포화 전까지) — 이 판정은 picker 의 「포화 아님」 분기 안에서만
# 돌므로 5h·7d 99% 는 is_saturated 가 따로 거른다. 예전 기본 90 은 리셋 8분
# 전 7d 91%·5h 29% 인 계정을 빼서, 남은 9% 를 버리고 다른 계정에 머물렀다(2026-11-03).
readonly EXPIRING_MAX_HOURS="${CCSWITCH_EXPIRING_MAX_HOURS:-24}"
readonly EXPIRING_MAX_SEVEN="${CCSWITCH_EXPIRING_MAX_SEVEN:-100}"

is_expiring_candidate() {
    local seven="$1" seven_rem="$2"
    [[ "$seven" =~ ^[0-9]+$ ]] || return 1
    (( seven < EXPIRING_MAX_SEVEN )) || return 1
    [[ "$seven_rem" =~ ^[0-9]+$ ]] || return 1
    (( seven_rem > 0 )) || return 1
    (( seven_rem <= EXPIRING_MAX_HOURS * 3600 ))
}

# 5h 제한이 있는 계정이 하나도 없는 판(stdin = gather_all_usage 의 row 들). 이때는
# 7d 리셋이 가장 이른 계정부터 쓴다(EDF) — 리셋되면 남은 주간 여유가 그냥 사라지므로,
# 마감이 이른 순서대로 소진해야 버리는 양이 가장 적다. adjusted 최저(healthy)로 고르면
# 리셋까지 1d15h 남은 77% 계정을 두고 5d15h 남은 71% 계정에 머문다(2026-11-12).
# 전환 불가(nobackup)·조회 실패(unavailable) row 는 판단에서 뺀다.
all_no_five_hour_rows() {
    /usr/bin/awk -F$'\x1f' '$1 != "" && $7 != "nobackup" && $7 != "unavailable" {
        n++; if ($3 ~ /^[0-9]+$/) limited = 1
    } END { exit !(n > 0 && !limited) }'
}

# 같은 판단을 캐시만으로(tick 의 7d fast-path 용, API 0회): 이 풀이 고를 수 있는
# 계정 모두에 「5h 제한 없음」 기록이 있다. $1 = 지금 계정(늘 포함).
all_no_five_hour_accounts() {
    local n e any=0
    while read -r n e; do
        [[ "$n" == "$1" ]] || pool_eligible "$n" || continue
        has_no_five_hour "$n" "$e" || return 1
        any=1
    done < <(jq -r '.accounts | to_entries[] | "\(.key) \(.value.email // "")"' "$SEQUENCE_FILE" 2>/dev/null)
    (( any ))
}

# Fable 우선 모드. 기본은 꺼짐 — 켜지 않으면 ccswitch 는 예전처럼
# adjusted(전체 사용량)만 보고 고른다. Fable 을 주력으로 쓰는 사람만
# 켜면 되고, 그 외 사용자의 동작은 이 플래그가 꺼져 있는 한 바뀌지 않는다.
#
# 우선순위: 환경변수 > sequence.json 의 .settings.fablePriority > 기본(off)
# 결과를 캐시해 두 번째 호출부터는 jq 를 돌리지 않는다.
_FABLE_PRIORITY_CACHED=""
fable_priority_enabled() {
    if [[ -n "$_FABLE_PRIORITY_CACHED" ]]; then
        [[ "$_FABLE_PRIORITY_CACHED" == "1" ]] && return 0 || return 1
    fi
    local v=""
    if [[ -n "${CCSWITCH_FABLE_PRIORITY:-}" ]]; then
        v="$CCSWITCH_FABLE_PRIORITY"
    elif [[ -f "$SEQUENCE_FILE" ]]; then
        v=$(jq -r '.settings.fablePriority // false' "$SEQUENCE_FILE" 2>/dev/null)
    fi
    case "$(printf '%s' "$v" | tr '[:upper:]' '[:lower:]')" in
        1|true|on|yes) _FABLE_PRIORITY_CACHED=1 ;;
        *)             _FABLE_PRIORITY_CACHED=0 ;;
    esac
    [[ "$_FABLE_PRIORITY_CACHED" == "1" ]]
}

# Container detection
is_running_in_container() {
    # Check for Docker environment file
    if [[ -f /.dockerenv ]]; then
        return 0
    fi
    
    # Check cgroup for container indicators
    if [[ -f /proc/1/cgroup ]] && grep -q 'docker\|lxc\|containerd\|kubepods' /proc/1/cgroup 2>/dev/null; then
        return 0
    fi
    
    # Check mount info for container filesystems
    if [[ -f /proc/self/mountinfo ]] && grep -q 'docker\|overlay' /proc/self/mountinfo 2>/dev/null; then
        return 0
    fi
    
    # Check for common container environment variables
    if [[ -n "${CONTAINER:-}" ]] || [[ -n "${container:-}" ]]; then
        return 0
    fi
    
    return 1
}

# epoch 초 → 날짜 문자열. macOS(BSD) 는 date -r, GNU(리눅스·Git Bash) 는 date -d @.
fmt_epoch() {
    if [[ "$(uname -s)" == Darwin ]]; then date -r "$1" "$2"; else date -d "@$1" "$2"; fi
}

# Platform detection
detect_platform() {
    case "$(uname -s)" in
        Darwin) echo "macos" ;;
        # Windows Git Bash — Claude Code 가 ~/.claude/.credentials.json 을 쓰므로 linux 경로를 탄다
        MINGW*|MSYS*|CYGWIN*) echo "linux" ;;
        Linux) 
            if [[ -n "${WSL_DISTRO_NAME:-}" ]]; then
                echo "wsl"
            else
                echo "linux"
            fi
            ;;
        *) echo "unknown" ;;
    esac
}

# Get Claude configuration file path with fallback
get_claude_config_path() {
    # default 가 아닌 풀은 그 폴더의 .claude.json (CLAUDE_CONFIG_DIR 규칙).
    if [[ "${POOL:-default}" != "default" ]]; then
        echo "$(pool_dir)/.claude.json"
        return
    fi
    local primary_config="$HOME/.claude/.claude.json"
    local fallback_config="$HOME/.claude.json"
    
    # Check primary location first
    if [[ -f "$primary_config" ]]; then
        # Verify it has valid oauthAccount structure
        if jq -e '.oauthAccount' "$primary_config" >/dev/null 2>&1; then
            echo "$primary_config"
            return
        fi
    fi
    
    # Fallback to standard location
    echo "$fallback_config"
}

# Basic validation that JSON is valid
validate_json() {
    local file="$1"
    if ! jq . "$file" >/dev/null 2>&1; then
        echo "Error: Invalid JSON in $file"
        return 1
    fi
}

# Email validation function
validate_email() {
    local email="$1"
    # Use robust regex for email validation
    if [[ "$email" =~ ^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]]; then
        return 0
    else
        return 1
    fi
}

# Send a macOS notification about an account switch.
# No-op on non-macOS; non-fatal if notification tooling is unavailable or
# blocked by permissions (does not fail the switch).
notify_switch_macos() {
    local from_label="$1"
    local to_label="$2"

    [[ "$(detect_platform)" == "macos" ]] || return 0

    local title="Claude Code 계정 전환"
    local msg="${from_label} → ${to_label}"

    if command -v terminal-notifier >/dev/null 2>&1; then
        terminal-notifier -title "$title" -message "$msg" -sound default \
            >/dev/null 2>&1 || true
    else
        osascript \
            -e "display notification \"$msg\" with title \"$title\" sound name \"default\"" \
            >/dev/null 2>&1 || true
    fi
}

# 로그인(refresh token) 만료를 알린다 — 만료됐을 때 한 번, 만료 RELOGIN_WARN_HOURS 전에 한 번
# (macOS 알림, 같은 refresh token 에는 한 번만). 곧 만료면 stderr 에도 매번 한 줄 남긴다.
# refresh 만료는 로그인한 때부터 28일로 고정이고 갱신(회전)해도 늘지 않는다 — 그 계정을 써도
# 소용없고 다시 로그인해야만 늘어난다(2026-11-22 실측: 8시간마다 갱신된 6번도 만료 시각이
# 그대로였고, 매분 쓰이던 m1 의 3번이 로그인 만료로 멈췄다).
# access token 만료는 알리지 않음 — 쉬는 계정은 약 8시간이면 늘 만료 상태이고
# --refresh 나 전환으로 되살아남. 만료 전 무효화(다른 곳에서 회전·로그아웃)는 만료 시각만으로는 알 수 없음.
# $4 = 1 이면 이 풀이 지금 쓰는 계정 — $3 은 live 자격증명이다. --relogin 은 지금 계정을
# 거절하므로 안내가 다르다(만료면 다른 계정으로 옮긴 뒤 --relogin, 곧 만료면 세션에서 /login).
readonly RELOGIN_WARN_HOURS=24
# 표의 Login 칸(로그인 만료까지 남은 시간). 사용량 TSV(13칸) 계약 밖이라 gather 가 계정마다 epoch 를 남긴다.
readonly LOGIN_EXPIRY_DIR="$BACKUP_DIR/login-expiry"
# 만료 전에 죽은 refresh token 의 sha256 목록(refresh_revoked).
readonly REFRESH_DEAD_DIR="$BACKUP_DIR/refresh-dead"
notify_login_expiry() {
    local num="$1" email="$2" cred="$3" current="${4:-0}"
    local refresh_ms left when marker title msg label org_name org_uuid hash
    refresh_ms=$(jq -r '.claudeAiOauth.refreshTokenExpiresAt // 0' <<<"$cred" 2>/dev/null || echo 0)
    [[ "$refresh_ms" =~ ^[0-9]+$ ]] && (( refresh_ms > 0 )) || return 0
    left=$(( refresh_ms / 1000 - $(date +%s) ))
    (( left <= RELOGIN_WARN_HOURS * 3600 )) || return 0
    when=$(fmt_epoch "$(( refresh_ms / 1000 ))" '+%m-%d %H:%M' 2>/dev/null || echo "?")
    if (( left > 0 )); then
        if (( current )); then
            echo "  [Account-$num $email] login expires $when (in $(format_back_in "$left")) — /login in a session ahead (using it does not extend)" >&2
        else
            echo "  [Account-$num $email] login expires $when (in $(format_back_in "$left")) — run --relogin $num ahead (using it does not extend)" >&2
        fi
    fi
    command -v terminal-notifier >/dev/null 2>&1 || command -v osascript >/dev/null 2>&1 || return 0

    org_name=$(jq -r --arg n "$num" '.accounts[$n].organizationName // ""' "$SEQUENCE_FILE" 2>/dev/null) || org_name=""
    org_uuid=$(jq -r --arg n "$num" '.accounts[$n].organizationUuid // ""' "$SEQUENCE_FILE" 2>/dev/null) || org_uuid=""
    label="Account-$num $email"
    if [[ -n "$org_name$org_uuid" ]]; then
        label+=" ($(format_org_label "$org_name" "$org_uuid" "$email"))"
    fi
    if (( left <= 0 )); then
        marker="$BACKUP_DIR/expiry-notified/account-$num"
        title="Claude Code 로그인 만료"
        if (( current )); then
            msg="지금 쓰는 $label 의 로그인(refresh token)이 만료되어 다른 계정으로 옮깁니다. 옮긴 뒤 ccswitch.sh --relogin $num 으로, 옮길 계정이 없으면 세션에서 /login 으로 다시 로그인해 주세요."
        else
            msg="$label 의 로그인(refresh token)이 만료되었습니다. ccswitch.sh --relogin $num 으로 다시 로그인해 주세요(전환하지 않습니다)."
        fi
    else
        marker="$BACKUP_DIR/expiry-warned/account-$num"
        title="Claude Code 로그인 곧 만료"
        if (( current )); then
            msg="지금 쓰는 $label 의 로그인이 $when 에 만료됩니다. 써도 늘지 않으니 세션에서 /login 으로 미리 다시 로그인해 주세요."
        else
            msg="$label 의 로그인이 $when 에 만료됩니다. 써도 늘지 않으니 ccswitch.sh --relogin $num 으로 미리 다시 로그인해 주세요(전환하지 않습니다)."
        fi
    fi

    # 같은 refresh token 은 한 번만 — 재로그인으로 토큰이 바뀌면 다시 알림 대상.
    # 전송이 실패해도 기록은 남김: LaunchAgent 처럼 알림 권한이 없는 곳에서 매분 재시도하지 않게.
    # 원문 토큰은 저장하지 않음.
    hash=$(jq -r '.claudeAiOauth.refreshToken // ""' <<<"$cred" 2>/dev/null | shasum -a 256 | cut -c1-64) || return 0
    [[ -f "$marker" && "$(cat "$marker" 2>/dev/null)" == "$hash" ]] && return 0
    mkdir -p "$(dirname "$marker")" && printf '%s\n' "$hash" > "$marker" || return 0

    if command -v terminal-notifier >/dev/null 2>&1; then
        terminal-notifier -title "$title" -message "$msg" -sound default >/dev/null 2>&1 || true
    else
        osascript - "$msg" "$title" >/dev/null 2>&1 <<'APPLESCRIPT' || true
on run argv
    display notification (item 1 of argv) with title (item 2 of argv) sound name "default"
end run
APPLESCRIPT
    fi
    return 0
}

# Format a short organization label.
# Strategy: strip trailing "'s Organization"; if result is empty or collides
# with the account email, fall back to the first 8 chars of organizationUuid.
# Args: org_name org_uuid email
format_org_label() {
    local org_name="$1"
    local org_uuid="$2"
    local email="$3"

    local label="${org_name%\'s Organization}"

    if [[ -z "$label" || "$label" == "$email" ]]; then
        if [[ -n "$org_uuid" && "$org_uuid" != "null" ]]; then
            label="${org_uuid:0:8}"
        else
            label="unknown"
        fi
    fi

    echo "$label"
}

# Read current account info from .claude.json as TSV:
# email<TAB>accountUuid<TAB>organizationUuid<TAB>organizationName
get_current_account_full() {
    local config
    config=$(get_claude_config_path)

    if [[ ! -f "$config" ]] || ! jq . "$config" >/dev/null 2>&1; then
        printf '\t\t\t\n'
        return
    fi

    jq -r '[
        .oauthAccount.emailAddress // "",
        .oauthAccount.accountUuid // "",
        .oauthAccount.organizationUuid // "",
        .oauthAccount.organizationName // ""
    ] | @tsv' "$config" 2>/dev/null || printf '\t\t\t\n'
}

# Backfill organizationUuid/organizationName for an existing account by
# reading its backup config. No-op when the fields already exist or the
# backup cannot be read.
ensure_org_info() {
    local account_num="$1"

    [[ -f "$SEQUENCE_FILE" ]] || return

    local has_org
    has_org=$(jq -r --arg num "$account_num" '.accounts[$num].organizationUuid // ""' "$SEQUENCE_FILE")
    if [[ -n "$has_org" && "$has_org" != "null" ]]; then
        return
    fi

    local email
    email=$(jq -r --arg num "$account_num" '.accounts[$num].email // ""' "$SEQUENCE_FILE")
    [[ -n "$email" ]] || return

    local cfg
    cfg=$(read_account_config "$account_num" "$email")
    [[ -n "$cfg" ]] || return

    local org_uuid org_name
    org_uuid=$(echo "$cfg" | jq -r '.oauthAccount.organizationUuid // ""')
    org_name=$(echo "$cfg" | jq -r '.oauthAccount.organizationName // ""')
    [[ -n "$org_uuid" ]] || return

    seq_update --arg num "$account_num" --arg ou "$org_uuid" --arg on "$org_name" '
        .accounts[$num].organizationUuid = $ou |
        .accounts[$num].organizationName = $on
    '
}

# Resolve identifier to account number.
# Accepts: "<num>" | "<email>" | "<email> (<org_label>)"
# Returns: account number on stdout, empty string when not found or ambiguous.
# On ambiguous email (multiple matches), prints candidate list to stderr.
resolve_account_identifier() {
    local identifier="$1"

    # Numeric: trust as-is (existence check happens at caller).
    if [[ "$identifier" =~ ^[0-9]+$ ]]; then
        echo "$identifier"
        return
    fi

    [[ -f "$SEQUENCE_FILE" ]] || { echo ""; return; }

    # Parse "email (label)" form.
    local wanted_email="" wanted_label=""
    if [[ "$identifier" =~ ^(.+[^[:space:]])[[:space:]]+\((.+)\)$ ]]; then
        wanted_email="${BASH_REMATCH[1]}"
        wanted_label="${BASH_REMATCH[2]}"
    else
        wanted_email="$identifier"
    fi

    # Sanity: the email part must look like an email.
    if ! validate_email "$wanted_email"; then
        echo ""
        return
    fi

    local candidates
    candidates=$(jq -r --arg email "$wanted_email" '
        .accounts | to_entries[] | select(.value.email == $email) | .key
    ' "$SEQUENCE_FILE" 2>/dev/null)

    if [[ -z "$candidates" ]]; then
        echo ""
        return
    fi

    # Lazy-migrate org info so label comparison is meaningful.
    while read -r c; do
        [[ -n "$c" ]] && ensure_org_info "$c"
    done <<< "$candidates"

    if [[ -n "$wanted_label" ]]; then
        local match=""
        while read -r c; do
            [[ -z "$c" ]] && continue
            local entry e_email e_org_uuid e_org_name e_label
            entry=$(jq -r --arg num "$c" '.accounts[$num]' "$SEQUENCE_FILE")
            e_email=$(echo "$entry" | jq -r '.email // ""')
            e_org_uuid=$(echo "$entry" | jq -r '.organizationUuid // ""')
            e_org_name=$(echo "$entry" | jq -r '.organizationName // ""')
            e_label=$(format_org_label "$e_org_name" "$e_org_uuid" "$e_email")
            if [[ "$e_label" == "$wanted_label" ]]; then
                match="$c"
                break
            fi
        done <<< "$candidates"
        echo "$match"
        return
    fi

    local count
    count=$(echo "$candidates" | grep -c '.')
    if [[ "$count" == "1" ]]; then
        echo "$candidates" | head -n1
        return
    fi

    # Ambiguous: report candidates and return empty.
    {
        echo "Error: Multiple accounts match email '$wanted_email'. Disambiguate with org label:"
        while read -r c; do
            [[ -z "$c" ]] && continue
            local entry e_email e_org_uuid e_org_name e_label
            entry=$(jq -r --arg num "$c" '.accounts[$num]' "$SEQUENCE_FILE")
            e_email=$(echo "$entry" | jq -r '.email // ""')
            e_org_uuid=$(echo "$entry" | jq -r '.organizationUuid // ""')
            e_org_name=$(echo "$entry" | jq -r '.organizationName // ""')
            e_label=$(format_org_label "$e_org_name" "$e_org_uuid" "$e_email")
            echo "  $c: $e_email ($e_label)"
        done <<< "$candidates"
        echo ""
        echo "Use: --switch-to \"<email> (<label>)\"   or   --switch-to <number>"
    } >&2
    echo ""
}

# Safe JSON write with validation
# 빈 내용도 거른다(jq . 는 빈 입력을 통과시킨다 — 2026-11-30 에 sequence.json 이 1바이트가 됐다). tick 은 ( … ) || true 안이라
# set -e 가 꺼져 있으므로 단계마다 실패를 본다.
write_json() {
    local file="$1"
    local content="$2"
    local temp_file
    temp_file=$(mktemp "${file}.XXXXXX") || return 1

    if ! echo "$content" > "$temp_file" || ! jq -e . "$temp_file" >/dev/null 2>&1; then
        rm -f "$temp_file"
        echo "Error: Generated invalid JSON"
        return 1
    fi

    chmod 600 "$temp_file" && mv -f "$temp_file" "$file" || { rm -f "$temp_file"; return 1; }
}

# sequence.json 을 고친다: seq_update [jq 인자…] '<필터>'. 읽고 고쳐 쓰는 사이에 남이 쓴 것을 덮지 않게 잠근다 — 잠그지 않으면 전환이
# 쓰는 사이 --add-login 이 더한 계정이 사라진다. 10초 안에 못 잡으면 잠그지 않고 쓴다(전환이 멈추는 것보다 낫다).
seq_update() {
    local updated locked=0 rc=0
    acct_lock sequence 10 && locked=1
    updated=$(jq "$@" "$SEQUENCE_FILE") && write_json "$SEQUENCE_FILE" "$updated" || rc=1
    (( locked == 0 )) || acct_unlock sequence
    return "$rc"
}

# 비밀이 든 파일을 통째로 바꿔 쓴다 — 쓰다 끊기거나 디스크가 차도 옛것이 남는다.
write_private_file() {
    local t
    t=$(mktemp "$1.XXXXXX") || return 1
    chmod 600 "$t" && printf '%s\n' "$2" > "$t" && mv -f "$t" "$1" && return 0
    rm -f "$t"
    return 1
}

# Check Bash version (3.2+ required — macOS 기본 /bin/bash 가 3.2)
check_bash_version() {
    # PATH 의 bash 가 아니라 지금 이 스크립트를 돌리는 bash 를 본다 — LaunchAgent 는 PATH 에 옛 /bin/bash(3.2)만
    # 있어도 새 bash 의 절대경로로 실행되므로, PATH 를 보면 멀쩡한데도 멈춘다(brew bash 가 없는 맥에서).
    # 기준이 3.2 인 이유: 이 스크립트는 애초에 3.2 타겟이고(CLAUDE.md), 4.x 전용 문법을 쓰지 않는다.
    # 4.4 를 요구하던 시절엔 PATH 가 좁은 호출자(SwiftBar: /usr/bin:/bin 뿐)가 `env bash` 로 3.2 를 골라
    # 멀쩡한 코드가 게이트에서 죽었다 — 위젯 표시는 되는데 전환만 조용히 실패했다(2026-10 실제 버그).
    local version="${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]}"
    if ! awk -v ver="$version" 'BEGIN { exit (ver >= 3.2 ? 0 : 1) }'; then
        echo "Error: Bash 3.2+ required (found $version)"
        exit 1
    fi
}

# Check dependencies
check_dependencies() {
    for cmd in jq curl; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            echo "Error: Required command '$cmd' not found"
            echo "Install with: apt install $cmd (Linux) or brew install $cmd (macOS)"
            exit 1
        fi
    done
}

# Setup backup directories
setup_directories() {
    mkdir -p "$BACKUP_DIR"/{configs,credentials}
    chmod 700 "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"/{configs,credentials}
}

# Claude Code process detection (Node.js app)
is_claude_running() {
    ps -eo pid,comm,args | awk '$2 == "claude" || $3 == "claude" {exit 0} END {exit 1}'
}

# Wait for Claude Code to close (no timeout - user controlled)
wait_for_claude_close() {
    if ! is_claude_running; then
        return 0
    fi
    
    echo "Claude Code is running. Please close it first."
    echo "Waiting for Claude Code to close..."
    
    while is_claude_running; do
        sleep 1
    done
    
    echo "Claude Code closed. Continuing..."
}

# Get current account info from .claude.json
get_current_account() {
    if [[ ! -f "$(get_claude_config_path)" ]]; then
        echo "none"
        return
    fi
    
    if ! validate_json "$(get_claude_config_path)"; then
        echo "none"
        return
    fi
    
    local email
    email=$(jq -r '.oauthAccount.emailAddress // empty' "$(get_claude_config_path)" 2>/dev/null)
    echo "${email:-none}"
}

# 살아 있는 자격증명 저장소. macOS 에는 둘이 있다:
#   keychain — 키체인을 열 수 있는 세션(GUI·잠금 푼 터미널)의 Claude Code 가 쓴다
#   file     — 키체인이 잠긴 세션(ssh)의 Claude Code 가 쓰는 <풀 폴더>/.credentials.json
# 둘은 서로 다른 계정일 수 있다(실측: 키체인=3번, 파일=1번). 그래서 .claude.json 이
# 말하는 계정을 믿지 않고, 토큰의 실제 주인을 프로필 API 로 확인해 다룬다.
live_credential_sources() {
    [[ "$(detect_platform)" == "macos" ]] && echo keychain
    echo file
}

read_live_store() {
    case "$1" in
        # -a "$USER" 필수. Claude Code 는 (서비스명, 계정속성=사용자명) 쌍으로 읽고 쓴다.
        # 같은 서비스명에 다른 계정속성(예: "unknown")의 옛 항목이 남아 있으면, -a 없이
        # 조회할 때 그 옛 항목이 먼저 걸려 현재 로그인 토큰을 못 읽는다(2026-09 실제 사례:
        # 모든 계정이 "accessToken expired" 로 보이고 전부 오래된 캐시로 판단했다).
        keychain) security find-generic-password -s "$(dir_keychain_service "$(pool_dir)")" -a "$USER" -w 2>/dev/null || true ;;
        file)     [[ -f "$(pool_dir)/.credentials.json" ]] && cat "$(pool_dir)/.credentials.json" || true ;;
    esac
}

# 이 풀에서 Claude Code 가 지금 쓰는 자격증명 — 키체인이 되면 키체인, 아니면 파일(Claude Code 와 같은 순서).
read_live_credential() {
    local src creds
    for src in $(live_credential_sources); do
        creds=$(read_live_store "$src")
        [[ -n "${creds//[[:space:]]/}" ]] && { echo "$creds"; return 0; }
    done
    return 1
}

# 이 풀의 로그인(refresh token)이 만료됐다 — 이 풀의 세션은 전부 「Login expired」로 멈춰 있다.
live_login_expired() {
    local creds
    creds=$(read_live_credential) || return 1
    refresh_expired "$creds"
}

# 앞의 것이 뒤의 것보다 새 토큰인가. Claude Code 가 비운 자격증명(refresh token 이 빈 값)은 새것으로 치지 않는다.
creds_newer() {
    [[ -n "$(jq -r '.claudeAiOauth.refreshToken // ""' <<<"$1" 2>/dev/null)" ]] && (( $(creds_expires_at "$1") > $(creds_expires_at "$2") ))
}

creds_expires_at() {
    local e
    e=$(jq -r '.claudeAiOauth.expiresAt // 0' <<<"$1" 2>/dev/null || echo 0)
    [[ "$e" =~ ^[0-9]+$ ]] && echo "$e" || echo 0
}

# 필드가 없는 옛 자격증명은 0.
creds_refresh_expires_at() {
    local e
    e=$(jq -r '.claudeAiOauth.refreshTokenExpiresAt // 0' <<<"$1" 2>/dev/null || echo 0)
    [[ "$e" =~ ^[0-9]+$ ]] && echo "$e" || echo 0
}

# 남은 시간(초) → "7h" / "27d" / "<1h". 음수면 "만료(12h 전)".
format_token_remaining() {
    local s="$1" a
    a=$(( s < 0 ? -s : s ))
    local d
    if (( a >= 172800 )); then d="$(( a / 86400 ))d"
    elif (( a >= 3600 )); then d="$(( a / 3600 ))h"
    else d="<1h"
    fi
    (( s < 0 )) && echo "만료(${d} 전)" || echo "$d"
}

# --list 의 토큰 열. API 호출 없이 자격증명의 만료 시각만 읽음.
# access 만료는 흔한 상태(쉬는 계정은 약 8시간이면 만료) — --refresh 나 전환으로 되살아남.
# refresh 만료는 /login 후 --add-account 말고는 복구 불가.
token_status_label() {
    local cred="$1" now access_ms refresh_ms refresh_part
    now=$(date +%s)
    access_ms=$(creds_expires_at "$cred")
    refresh_ms=$(creds_refresh_expires_at "$cred")
    if refresh_revoked "$cred"; then
        refresh_part="refresh 죽음(만료 전, 갱신 실패) — --relogin 으로 다시 로그인"
    elif (( refresh_ms == 0 )); then
        refresh_part="refresh ?"
    elif (( refresh_ms / 1000 <= now )); then
        refresh_part="refresh 만료 — --relogin 으로 다시 로그인"
    else
        refresh_part="refresh $(format_token_remaining $(( refresh_ms / 1000 - now )))"
    fi
    if (( access_ms == 0 )); then
        echo "access ? · $refresh_part"
    else
        echo "access $(format_token_remaining $(( access_ms / 1000 - now ))) · $refresh_part"
    fi
}

# 토큰의 실제 주인 → "accountUuid<TAB>organizationUuid". 만료·폐기·네트워크 실패면 빈 값.
# access token 의 주인은 바뀌지 않으므로, 한 번 확인한 토큰은 만료 시각까지 다시 묻지 않는다.
# (예전엔 --show-usage·--switch-lowest 를 부를 때마다 profile API 를 불렀다.)
# 캐시 파일에는 토큰 자체가 아니라 sha256 만 둔다.
creds_owner() {
    local token hash exp now_ms hit owner tmp
    token=$(jq -r '.claudeAiOauth.accessToken // empty' <<<"$1" 2>/dev/null || true)
    [[ -n "$token" ]] || return 0
    hash=$(printf '%s' "$token" | shasum -a 256 | cut -c1-64)
    exp=$(creds_expires_at "$1")
    now_ms=$(( $(date +%s) * 1000 ))
    if [[ -f "$OWNER_CACHE_FILE" ]]; then
        hit=$(awk -F'\t' -v h="$hash" -v now="$now_ms" \
            '$1 == h && $4 + 0 > now + 0 { print $2 "\t" $3; exit }' "$OWNER_CACHE_FILE" 2>/dev/null || true)
        if [[ -n "$hit" ]]; then
            echo "$hit"
            return 0
        fi
    fi
    # 토큰은 ps 에 안 보이게 -K - 로 넘긴다.
    owner=$(curl -s -m 10 -K - "https://api.anthropic.com/api/oauth/profile" \
        -H "anthropic-beta: oauth-2025-04-20" 2>/dev/null < <(printf 'header = "Authorization: Bearer %s"\n' "$token") \
        | jq -r 'select(.account.uuid and .organization.uuid) | [.account.uuid, .organization.uuid] | @tsv' 2>/dev/null || true)
    [[ -n "$owner" ]] || return 0
    if (( exp > now_ms )); then
        tmp="$OWNER_CACHE_FILE.$$"
        {
            # 만료된 줄과 같은 토큰의 옛 줄은 버린다 — 파일이 계속 자라지 않게.
            if [[ -f "$OWNER_CACHE_FILE" ]]; then
                awk -F'\t' -v h="$hash" -v now="$now_ms" '$1 != h && $4 + 0 > now + 0' "$OWNER_CACHE_FILE" 2>/dev/null || true
            fi
            printf '%s\t%s\t%s\n' "$hash" "$owner" "$exp"
        } > "$tmp" 2>/dev/null && /bin/mv -f "$tmp" "$OWNER_CACHE_FILE" 2>/dev/null || true
    fi
    echo "$owner"
}

# 살아 있는 저장소 중 주인이 (accountUuid, organizationUuid) 인 것. 없으면 빈 값.
read_live_credentials_of() {
    local uuid="$1" org="$2" src creds
    for src in $(live_credential_sources); do
        creds=$(read_live_store "$src")
        [[ -n "${creds//[[:space:]]/}" ]] || continue
        if [[ "$(creds_owner "$creds")" == "$uuid"$'\t'"$org" ]]; then
            echo "$creds"
            return
        fi
    done
}

# 살아 있는 저장소를 각각 «토큰 주인»의 칸에 백업한다.
# 예전엔 .claude.json 이 말하는 계정 칸에 키체인 값을 무조건 썼다. 두 저장소가 어긋나면
# 남의 토큰이 들어가, 1·2번 칸이 같은 토큰(나중에 폐기됨)을 갖게 됐다(2026-09-26 실측).
# 백업보다 오래된 토큰이면 쓰지 않는다.
# 주인 확인이 안 되면(access token 만료 — 풀이 8시간 넘게 쉬면 흔하다):
#   refresh token 이 어느 백업 칸과 같으면 이미 저장된 것이라 넘어가고,
#   아니면 그 풀 설정 파일이 가리키는 계정 칸에, 그 칸보다 새 토큰일 때만 쓴다.
#   주인을 알아냈는데 등록된 계정이 아니면 쓰지 않는다 — 설정 파일이 가리키는 남의 칸을 덮어 그 계정 로그인까지 잃는다.
#   그래도 못 쓰면 BACKUP_UNSAVED 에 남긴다. 1 = 그 칸에 더 새 토큰이 있다(옛것으로 보인다). 2 = 맡을 칸이 없는데 전환이
#   덮어쓸 저장소에 살아 있다 — 덮으면 그 로그인을 잃는다. 3 = 칸은 알지만 쓰지 못했다(디스크·키체인). perform_switch 는 2·3 에서, --pool-remove 는 모두에서 멈춘다.
BACKUP_UNSAVED=0
backup_live_credentials() {
    local src creds uuid org slot email old rt n
    BACKUP_UNSAVED=0
    for src in $(live_credential_sources); do
        creds=$(read_live_store "$src")
        # refresh 가 거절되면 Claude Code 가 토큰을 빈 값으로 비워 둔다. 그것으로 칸의 멀쩡한 토큰을 덮지 않는다.
        [[ -n "$(jq -r '.claudeAiOauth.refreshToken // ""' <<<"$creds" 2>/dev/null)" ]] || continue
        IFS=$'\t' read -r uuid org < <(creds_owner "$creds"; echo) || true
        slot=""
        if [[ -n "$uuid" ]]; then
            slot=$(jq -r --arg u "$uuid" --arg o "$org" \
                '.accounts | to_entries[] | select(.value.uuid == $u and (.value.organizationUuid // "") == $o) | .key' \
                "$SEQUENCE_FILE" 2>/dev/null | head -n1)
        fi
        if [[ -z "$slot" ]]; then
            rt=$(jq -r '.claudeAiOauth.refreshToken // ""' <<<"$creds" 2>/dev/null || true)
            for n in $(jq -r '.accounts | keys[]' "$SEQUENCE_FILE"); do
                if [[ -n "$rt" && "$(jq -r '.claudeAiOauth.refreshToken // ""' <<<"$(read_account_credentials "$n" "$(jq -r --arg n "$n" '.accounts[$n].email' "$SEQUENCE_FILE")")" 2>/dev/null)" == "$rt" ]]; then
                    slot="same"
                    break
                fi
            done
            [[ "$slot" == "same" ]] && continue
            slot=$(identify_current_account)
            # uuid 를 적지 않던 때의 옛 칸이면 주인을 알아도 견줄 수 없으니 예전처럼 설정 파일을 믿는다.
            if [[ -n "$slot" && -n "$uuid" && -n "$(jq -r --arg n "$slot" '.accounts[$n].uuid // ""' "$SEQUENCE_FILE")" ]]; then
                slot=""
            fi
            if [[ -n "$slot" ]]; then
                email=$(jq -r --arg n "$slot" '.accounts[$n].email' "$SEQUENCE_FILE")
                old=$(read_account_credentials "$slot" "$email")
                if (( $(creds_expires_at "$creds") > $(creds_expires_at "$old") )); then
                    echo "  [$src] 토큰 주인 확인 불가(만료) — 설정 파일 기준 Account-$slot 칸에 백업" >&2
                    write_account_credentials "$slot" "$email" "$creds" || BACKUP_UNSAVED=3
                    continue
                fi
            fi
            echo "  [$src] 토큰 주인을 확인 못 했고 저장된 적도 없는 토큰 — 백업하지 못함" >&2
            if [[ -z "$slot" && "$src" == "$(live_credential_sources | head -n1)" ]] && ! refresh_expired "$creds"; then
                BACKUP_UNSAVED=2
            elif (( BACKUP_UNSAVED == 0 )); then
                BACKUP_UNSAVED=1
            fi
            continue
        fi
        email=$(jq -r --arg n "$slot" '.accounts[$n].email' "$SEQUENCE_FILE")
        old=$(read_account_credentials "$slot" "$email")
        if (( $(creds_expires_at "$creds") < $(creds_expires_at "$old") )); then
            continue
        fi
        write_account_credentials "$slot" "$email" "$creds" || BACKUP_UNSAVED=3
    done
}

# Write credentials based on platform
write_credentials() {
    local credentials="$1"
    local platform
    platform=$(detect_platform)

    case "$platform" in
        macos)
            # macOS 에서는 키체인에만 쓴다. 키체인이 잠겨 있으면(ssh·Aqua 밖) 파일로 폴백하지 않고
            # 실패로 끝낸다 — 예전엔 <풀>/.credentials.json 에 평문으로 썼는데, 그 파일이 남으면
            # 이후 전환이 먹지 않았다(2026-11-13 사용자 지시).
            # 호출한 쪽은 set -e 로 여기서 멈추므로 .claude.json 만 바뀌는 반쪽 전환도 생기지 않는다.
            local dir
            dir=$(pool_dir)
            if ! keychain_put "$(dir_keychain_service "$dir")" "$credentials"; then
                echo "$(date '+%F %T') 오류: 키체인에 쓰지 못해 전환을 멈춤($dir) — 파일에는 쓰지 않는다. 키체인이 잠긴 세션(ssh 등)에서 돌았는지 확인" >&2
                return 1
            fi
            ;;
        linux|wsl)
            mkdir -p "$(pool_dir)"
            printf '%s' "$credentials" > "$(pool_dir)/.credentials.json"
            chmod 600 "$(pool_dir)/.credentials.json"
            ;;
    esac
}

# ── 풀(pool) ────────────────────────────────────────────────────────────────
# 풀 = Claude 설정 폴더 하나 + 그 폴더가 돌려 쓰는 계정 목록. 풀 안에서는 예전처럼
# 토큰을 갈아 끼워, 그 폴더로 떠 있는 세션 전부가 함께 바뀐다.
#   sequence.json 의 .pools 가 없으면 → 모든 계정이 든 "default" 풀(~/.claude) 하나.
#   .pools[이름] = {dir, accounts:[번호…]} 로 풀을 더한다(--pool-add).
# 명령은 `--pool <이름>`(또는 CCSWITCH_POOL) 이 가리키는 풀에 적용된다. 기본 "default".
# 한 계정은 동시에 한 풀에서만 쓴다 — 같은 토큰을 두 폴더가 번갈아 갱신하면 한쪽이
# 무효가 되므로, 다른 풀이 쓰는 중인 계정은 전환 대상에서 뺀다.
#
# Claude Code 의 키체인 항목 이름(공식 문서 + 실측):
#   기본 ~/.claude → "Claude Code-credentials"
#   그 밖의 폴더    → "Claude Code-credentials-<sha256(폴더 경로) 앞 8자>"
# 기본 폴더를 CLAUDE_CONFIG_DIR 로 명시하면 접미사 붙은 이름을 찾아 로그인이 깨진다
# → 기본 폴더 풀은 변수를 비운 채 띄운다.
POOL="${CCSWITCH_POOL:-default}"

pool_names() {
    echo default
    jq -r '.pools // {} | keys[] | select(. != "default")' "$SEQUENCE_FILE" 2>/dev/null || true
}

pool_exists() {
    [[ "$1" == "default" ]] || jq -e --arg p "$1" '.pools[$p]' "$SEQUENCE_FILE" >/dev/null 2>&1
}

# 풀의 설정 폴더(절대 경로). default 는 늘 ~/.claude.
pool_dir() {
    local p="${1:-$POOL}" d
    if [[ "$p" == "default" ]]; then
        echo "$HOME/.claude"
        return
    fi
    d=$(jq -r --arg p "$p" '.pools[$p].dir // ""' "$SEQUENCE_FILE" 2>/dev/null)
    d="${d/#\~/$HOME}"
    echo "${d%/}"
}

is_default_dir() {
    [[ "${1%/}" == "$HOME/.claude" ]]
}

dir_keychain_service() {
    if is_default_dir "$1"; then
        echo "Claude Code-credentials"
    else
        echo "Claude Code-credentials-$(printf '%s' "${1%/}" | shasum -a 256 | cut -c1-8)"
    fi
}

# 키체인의 항목 하나를 쓴다(있으면 덮는다). $1=service $2=값
# 값을 인자로 주면 그 순간 같은 맥의 ps 에 보인다. 그래서 명령째 표준 입력으로 준다(security -i).
# 값은 16진수로 적는다(-X) — 따옴표나 역슬래시를 풀어 쓸 일이 없다. security -i 는 한 줄을 4096자에서 끊어
# 그보다 긴 값은 못 쓴다. 그때만 예전처럼 인자로 준다 — 전환이나 저장을 못 해 로그인을 잃는 것보다 낫다.
keychain_put() {
    local hex line
    hex=$(printf '%s' "$2" | od -An -v -tx1 | tr -d ' \n')
    line="add-generic-password -U -s \"$1\" -a \"$USER\" -X $hex"
    if [[ -n "$hex" ]] && (( ${#line} < 4000 )); then
        printf '%s\n' "$line" | security -i >/dev/null 2>&1
    else   # 빈 값은 -X 로 못 쓴다(가릴 것도 없다)
        [[ -z "$hex" ]] || echo "$(date '+%F %T') 주의: 값이 길어(${#2}자) 키체인에 인자로 씀" >&2
        security add-generic-password -U -s "$1" -a "$USER" -w "$2" 2>/dev/null
    fi
}

# 풀의 계정 번호들. default 풀은 .pools.default.accounts 가 없으면 등록된 전부.
pool_accounts() {
    local p="${1:-$POOL}"
    jq -r --arg p "$p" '
        if (.pools[$p].accounts // null) != null then .pools[$p].accounts[] | tostring
        else .accounts | keys[] end' "$SEQUENCE_FILE" 2>/dev/null
}

# 풀이 지금 쓰는 계정 번호(그 풀 설정 파일의 oauthAccount 기준). 없으면 빈 값.
pool_current_account() {
    ( POOL="$1"; identify_current_account )
}

# 모든 풀이 지금 쓰는 계정 번호를 공백으로 감싼 목록(" 3 7 ")으로. 하나도 없으면 " ".
# 포함 여부는 [[ "$active" == *" $n "* ]].
pool_active_accounts() {
    local p n out=" "
    for p in $(pool_names); do
        n=$(pool_current_account "$p" 2>/dev/null || true)
        [[ -n "$n" ]] && out+="$n "
    done
    echo "$out"
}

# 지금 풀(POOL)에서 계정 N 으로 전환할 수 있나: 풀의 계정이고, 다른 풀이 쓰는 중이 아니어야 한다.
pool_eligible() {
    local n="$1" p
    pool_accounts | grep -qx "$n" || return 1
    for p in $(pool_names); do
        [[ "$p" == "$POOL" ]] && continue
        [[ "$(pool_current_account "$p")" == "$n" ]] && return 1
    done
    return 0
}

# stdin 의 gather_all_usage 행 중 지금 풀에서 고를 수 있는 것만(지금 계정은 늘 남긴다).
filter_pool_rows() {
    filter_pool_rows_all "${1:-}" | drop_login_ending | drop_fable_full "${1:-}"
}

# 로그인이 곧 끝나는 계정을 떠난다(선택 — .settings.leaveLoginHours = 몇 시간 전부터, 없으면 안 함). 다시 로그인은 «지금 쓰는 계정» 에는
# 할 수 없어(--relogin · 텔레그램 · 메일 코드 모두), 한 계정에 오래 머문 맥은 만료되는 순간까지 연장되지 않는다(2026-12-23 m5 3번:
# 20시간 남았는데 48시간 전부터 도는 자동 연장이 매시 건너뛰었다). 정기 점검 때 후보에서 빼면 다른 계정으로 옮기고, 그사이 연장된다.
# 로그인이 넉넉하고 쓸 만한 계정이 없으면 그대로 둔다.
drop_login_ending() { # stdin/stdout = 사용량 TSV
    local data hours limit row num email five seven handicap adjusted status rest ends kept="" left=0
    data=$(cat)
    hours=$(jq -r '.settings.leaveLoginHours // 0' "$SEQUENCE_FILE" 2>/dev/null || echo 0)
    if [[ "$hours" =~ ^[0-9]+$ ]] && (( hours > 0 )); then
        limit=$(( $(date +%s) + hours * 3600 ))
        while IFS= read -r row; do
            IFS=$'\x1f' read -r num email five seven handicap adjusted status rest <<<"$row"
            ends=""
            [[ -f "$LOGIN_EXPIRY_DIR/account-$num" ]] && { read -r ends < "$LOGIN_EXPIRY_DIR/account-$num" || true; }
            [[ "$ends" =~ ^[0-9]+$ ]] && (( ends > 0 && ends <= limit )) && continue
            kept+="$row"$'\n'
            [[ "$status" == ok || "$status" == estimated ]] || continue
            is_saturated "$five" "$seven" || over_handicap_cap "$five" "$seven" "$handicap" || left=1
        done <<<"$data"
        (( left == 1 )) && data="${kept%$'\n'}"
    fi
    [[ -z "$data" ]] || printf '%s\n' "$data"
}

# Fable 지키기(선택, 기본 off — sequence.json 의 .settings.fableGuard). Fable 주간 한도는 전체의 절반쯤이라 Fable 을 많이 쓰면 7d 보다
# 먼저 찬다. 그러면 7d 가 60% 대라도 Fable 세션·서브에이전트가 모두 막힌다(2026-12-23 3번: 7d 67% 에 Fable 60%, 분당 2%p).
# 켜면 ① Fable 을 쓰는 중에 지금 계정의 Fable 이 차면 tick 이 Fable 이 남은 계정으로 옮기고 ② 그동안(30분) picker 가 Fable 이 찬
# 계정을 후보에서 뺀다. Fable 이 남은 쓸 만한 계정이 없으면 아무것도 하지 않는다. fablePriority(먼저 고르기)와는 따로다.
FABLE_FULL=97
readonly FABLE_USED_FILE="$BACKUP_DIR/fable-used"
fable_guard_on() {
    [[ -f "$FABLE_USED_FILE" ]] && (( $(date +%s) - $(file_mtime "$FABLE_USED_FILE") < 1800 )) || return 1
    [[ "$(jq -r '.settings.fableGuard // false' "$SEQUENCE_FILE" 2>/dev/null)" == true ]]
}
drop_fable_full() { # [지금 계정], stdin/stdout = 사용량 TSV
    local current="${1:-}" limit data num email five seven handicap adjusted status five_rem seven_rem extra extra_util fable rest left=0 kept="" row
    data=$(cat)
    if fable_guard_on; then
        while IFS= read -r row; do
            IFS=$'\x1f' read -r num email five seven handicap adjusted status five_rem seven_rem extra extra_util fable rest <<<"$row"
            # 옮겨 갈 곳은 더 넉넉해야 한다 — 차기 직전에 떠난 계정(95% 따위)으로 정기 점검이 되돌아가지 않게.
            limit=$FABLE_FULL
            [[ "$num" == "$current" ]] || limit=90
            [[ "$fable" =~ ^[0-9]+$ ]] && (( fable >= limit )) && continue
            kept+="$row"$'\n'
            [[ "$status" == ok || "$status" == estimated ]] || continue
            is_saturated "$five" "$seven" || over_handicap_cap "$five" "$seven" "$handicap" || left=1
        done <<<"$data"
        (( left == 1 )) && data="${kept%$'\n'}"
    fi
    [[ -z "$data" ]] || printf '%s\n' "$data"
}

filter_pool_rows_all() {
    local current="${1:-}" row n
    while IFS= read -r row; do
        n="${row%%$'\x1f'*}"
        [[ -z "$n" ]] && continue
        if [[ "$n" == "$current" ]] || pool_eligible "$n"; then
            printf '%s\n' "$row"
        fi
    done
}

# 풀 쪽 .pools[p].active 기록(표시용). default 풀은 예전처럼 activeAccountNumber.
set_pool_active() {
    local n="$1"
    if [[ "$POOL" == "default" ]]; then
        seq_update --arg n "$n" '.activeAccountNumber = ($n | tonumber)'
    else
        seq_update --arg p "$POOL" --arg n "$n" '.pools[$p].active = ($n | tonumber)'
    fi
}

# 풀이 둘 이상이면 「Pools: default(~/.claude)=1 · work(~/.claude-work)=4」 한 줄.
print_pools_line() {
    local names p cur out=()
    names=$(pool_names)
    [[ $(echo "$names" | wc -l) -gt 1 ]] || return 0
    for p in $names; do
        cur=$(pool_current_account "$p")
        out+=("$([[ "$p" == "$POOL" ]] && echo "*")$p($(pool_dir "$p" | sed "s|^$HOME|~|"))=${cur:--}")
    done
    echo "Pools: ${out[*]}"
}

# Read account credentials from backup.
# macOS: keychain is authoritative. When it returns usable creds we also
# mirror them to a chmod-600 file so that cron (which runs in a session
# with no keychain access) can still perform read-only usage lookups.
# If the keychain read fails (typical cron context), we fall back to that
# file mirror. Same security tier as the existing $BACKUP_DIR/configs/ files.
read_account_credentials() {
    local account_num="$1"
    local email="$2"
    local platform
    platform=$(detect_platform)

    case "$platform" in
        macos)
            local cred_file="$BACKUP_DIR/credentials/.claude-credentials-${account_num}-${email}.json"
            local keychain_result
            keychain_result=$(security find-generic-password -s "Claude Code-Account-${account_num}-${email}" -w 2>/dev/null || true)
            if [[ -n "$keychain_result" ]]; then
                # 파일에도 비춰 둔다(cron·ssh 는 키체인을 못 읽는다). 단 파일이 더 새것이면 키체인이 잠긴 세션이
                # 파일에만 저장한 토큰이다 — 옛 키체인 값으로 덮으면 그 로그인을 잃는다. 거꾸로 키체인에 옮긴다.
                local mirror=""
                [[ -f "$cred_file" ]] && mirror=$(cat "$cred_file" 2>/dev/null || true)
                if [[ "$mirror" != "$keychain_result" ]]; then
                    if creds_newer "$mirror" "$keychain_result"; then
                        keychain_put "Claude Code-Account-${account_num}-${email}" "$mirror" || true
                        keychain_result="$mirror"
                    else
                        write_private_file "$cred_file" "$keychain_result" 2>/dev/null || true
                    fi
                fi
                echo "$keychain_result"
                return
            fi
            # Keychain inaccessible (locked / cron). Fall back to file mirror.
            if [[ -f "$cred_file" ]]; then
                cat "$cred_file"
            else
                echo ""
            fi
            ;;
        linux|wsl)
            local cred_file="$BACKUP_DIR/credentials/.claude-credentials-${account_num}-${email}.json"
            if [[ -f "$cred_file" ]]; then
                cat "$cred_file"
            else
                echo ""
            fi
            ;;
    esac
}

# Write account credentials to backup.
# macOS: keychain is authoritative; also mirror to file so cron can read.
write_account_credentials() {
    local account_num="$1"
    local email="$2"
    local credentials="$3"
    local platform
    platform=$(detect_platform)

    case "$platform" in
        macos)
            # 둘 중 하나에만 남아도 잃지 않는다. 키체인이 잠긴 세션(ssh)은 파일에만 쓰고, 다음에 읽을 때 키체인으로 옮긴다.
            local cred_file="$BACKUP_DIR/credentials/.claude-credentials-${account_num}-${email}.json" kept=0
            keychain_put "Claude Code-Account-${account_num}-${email}" "$credentials" && kept=1
            write_private_file "$cred_file" "$credentials" && kept=1
            if (( kept == 0 )); then
                echo "$(date '+%F %T') 오류: Account-$account_num 의 토큰을 키체인에도 파일에도 쓰지 못했다" >&2
                return 1
            fi
            ;;
        linux|wsl)
            local cred_file="$BACKUP_DIR/credentials/.claude-credentials-${account_num}-${email}.json"
            write_private_file "$cred_file" "$credentials" || return 1
            ;;
    esac
}

# Read account config from backup
read_account_config() {
    local account_num="$1"
    local email="$2"
    local config_file
    config_file="$BACKUP_DIR/configs/.claude-config-${account_num}-${email}.json"

    if [[ -f "$config_file" ]]; then
        cat "$config_file"
    else
        echo ""
    fi
}

# Write account config to backup
write_account_config() {
    local account_num="$1"
    local email="$2"
    local config="$3"
    local config_file="$BACKUP_DIR/configs/.claude-config-${account_num}-${email}.json"
    
    write_private_file "$config_file" "$config"
}

# Initialize sequence.json if it doesn't exist
init_sequence_file() {
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        local init_content='{
  "activeAccountNumber": null,
  "lastUpdated": "'$(date -u +%Y-%m-%dT%H:%M:%SZ)'",
  "sequence": [],
  "accounts": {}
}'
        write_json "$SEQUENCE_FILE" "$init_content"
    fi
}

# Get next account number
get_next_account_number() {
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        echo "1"
        return
    fi
    
    local max_num
    max_num=$(jq -r '.accounts | keys | map(tonumber) | max // 0' "$SEQUENCE_FILE")
    echo $((max_num + 1))
}

# Fetch the live utilization% for a managed account without switching to it.
# Usage: fetch_account_utilization <num> <email>
#   Returns: "<five_hour> <seven_day>" on stdout (space-separated integers 0-100)
#   Exit: 0 on success, non-zero (silent except stderr) on any failure.
# Strategy: read the per-account keychain credential, drop accounts whose
# accessToken has expired, and call Anthropic's OAuth usage API. See
# claude-hud project ("usage-api.js") — https://github.com/Piebald-AI/claude-hud
# for the shape reference.
# ── 초기화권(Claude Code 의 「cedar_ember」) ──────────────────────────────────
# 사용량 API 에 cedar_ember=1 을 붙이면 계정의 초기화권(grants[])이 온다 — 「One full limit reset
# (November 2026)」처럼 한 번 쓰면 7d 사용량을 지워 주는 권이다(자연 리셋 시각은 그대로).
# Claude Code 는 한도 벽에서 「초기화할까요」 하고 묻는데, ccswitch 는 99% 에서 미리 옮기므로 그 물음이
# 뜨지 않는다 — 그래서 ccswitch 가 직접 쓴다(2026-12-09). 머리글(User-Agent·x-app)이 Claude Code 와
# 같아야 한다 — 아니면 모든 계정이 eligible=false·ineligible_reason="surface" 로 온다.
# 다루는 것은 7d(seven_day)를 지우는 권뿐이다. Fable 권(seven_day_overage_included 만 지움)은 두고 본다.
# handicap 을 7d 리셋 직전에만 낮춘다(선택 — .settings.handicapRelease = 그래도 남겨 둘 %p, 없으면 안 함). 채팅에 쓸 몫으로
# 남긴 것도 리셋되면 버려진다. 1 마다 6분 전부터(10 은 1시간, 20 은 2시간) 한 계단으로 낮추고, 리셋되면 저절로 돌아온다.
# 낮춘 상한에 닿아 한 번 떠나면 그 리셋까지 다시 낮추지 않는다(handicap-release/account-N = "<리셋 epoch> done") — 오가지 않게.
readonly HANDICAP_RELEASE_DIR="$BACKUP_DIR/handicap-release"
readonly HANDICAP_RELEASE_FRESH=180   # 이보다 오래된 값으로는 낮추지 않는다 — 못 보는 사이 남길 몫까지 쓴다
handicap_release_mark() { # <번호> <7d 리셋 epoch> → 그 리셋에 남긴 표시(done · 돌아오려 한 횟수). 없으면 빈 값
    local at="" what=""
    [[ -f "$HANDICAP_RELEASE_DIR/account-$1" ]] && { read -r at what < "$HANDICAP_RELEASE_DIR/account-$1" || true; }
    # 같은 리셋도 응답마다 1초쯤 다를 수 있다.
    [[ "$at" =~ ^[0-9]+$ ]] && (( at - $2 < 3600 && $2 - at < 3600 )) && echo "$what"
    return 0
}
set_handicap_release_mark() { # <번호> <7d 리셋 epoch> <표시>
    /bin/mkdir -p "$HANDICAP_RELEASE_DIR" 2>/dev/null && echo "$2 $3" > "$HANDICAP_RELEASE_DIR/account-$1"
}
handicap_release_keep() { # <번호> <handicap> <7d 리셋 epoch> → 지금 낮출 값, 낮출 때가 아니면 실패
    local keep left
    [[ "$2" =~ ^[0-9]+$ && "$3" =~ ^[0-9]+$ ]] && (( $2 > 0 )) || return 1
    left=$(( $3 - $(date +%s) ))
    (( left > 0 && left <= $2 * 360 )) || return 1
    keep=$(jq -r '.settings.handicapRelease // 0' "$SEQUENCE_FILE" 2>/dev/null)
    [[ "$keep" =~ ^[0-9]+$ ]] && (( keep > 0 && keep < $2 )) || return 1
    [[ "$(handicap_release_mark "$1" "$3")" != "done" ]] || return 1
    echo "$keep"
}
handicap_now() { # <번호> <handicap> <7d 리셋 epoch> → 지금 적용할 handicap
    local keep
    if keep=$(handicap_release_keep "$@") && (( $(usage_cache_age "$1") <= HANDICAP_RELEASE_FRESH )); then echo "$keep"; else echo "$2"; fi
}

readonly RESET_GRANT_DIR="$BACKUP_DIR/reset-grant"
# 권이 끝나기 이만큼 전부터는 7d 가 조금이라도 있으면 쓴다 — 버리느니 쓴다.
readonly RESET_GRANT_LEAD=1800
# 「차서」 쓰는 것은 7d 가 이만큼은 됐을 때만(handicap 상한은 예외). unstick 은 창이 뜬 계정을 막힌 것으로 보려고
# 포화 기준을 그 계정의 사용률까지 낮추는데, 한도 창은 Fable 한도에도 뜬다 — 7d 40% 에 권을 쓰지 않게.
readonly RESET_GRANT_MIN_SEVEN=90
# 쓴 기록(사람이 읽는 한 줄씩). hub 가 텔레그램으로 옮긴다(reset_claims_forward).
readonly RESET_CLAIM_LOG="$BACKUP_DIR/reset-claims.log"

# 계정 N 의 사용량을 마지막으로 본(캐시를 쓴) 지 몇 초 됐나. 본 적이 없으면 아주 큰 값.
usage_cache_age() {
    local f="$USAGE_CACHE_DIR/account-$1" m
    [[ -f "$f" ]] || { echo 999999999; return 0; }
    m=$(file_mtime "$f")
    echo $(( $(date +%s) - m ))
}
file_mtime() {
    if [[ "$(detect_platform)" == "macos" ]]; then /usr/bin/stat -f %m "$1" 2>/dev/null || echo 0
    else /usr/bin/stat -c %Y "$1" 2>/dev/null || echo 0; fi
}

# 조회가 막혔을 때(429) 지금 계정의 사용량을 상태줄에서 얻는다. Claude Code 는 응답마다 상태줄 스크립트에
# rate_limits.seven_day.{used_percentage,resets_at} 를 넘기고, 스크립트가 live-usage/<resets_at> 에 「5h 7d」(5h 없으면 -)를
# 적는다. 어느 계정 것인지는 리셋 시각으로 가린다 — 캐시의 7d 리셋과 같은 것만. 3분 안에 적힌 것만 쓴다.
# 오래된 세션이 옛 값을 다시 적을 수 있고, 초기화권을 쓰면 리셋 시각은 그대로인 채 7d 만 0 이 된다. 그래서 마지막으로 본 값보다
# 낮은 것과, 그 사이 오를 수 있는 폭(분당 3%p + 3 — 2026-12-23 세션 스물이 몰렸을 때 분당 1.25%p 였다)을 넘는 것은 버린다. 맞으면 캐시에도 적는다(뒤의 판단이 같은 값을 본다).
live_usage() { # <번호> → 조회와 같은 한 줄, 쓸 수 없으면 실패
    local cache="$USAGE_CACHE_DIR/account-$1" now f five seven reset rest lfive lseven age
    /bin/mkdir -p "$LIVE_USAGE_DIR" 2>/dev/null
    [[ -f "$cache" ]] || return 1
    read -r five seven rest < "$cache" || true
    reset=$(echo "$rest" | awk '{print $2}'); now=$(date +%s)
    [[ "$seven" =~ ^[0-9]+$ && "$reset" =~ ^[0-9]+$ ]] && (( reset > now )) || return 1
    for f in "$LIVE_USAGE_DIR"/*; do [[ "${f##*/}" =~ ^[0-9]+$ ]] && (( ${f##*/} <= now )) && /bin/rm -f "$f"; done
    f="$LIVE_USAGE_DIR/$reset"
    [[ -f "$f" ]] && (( now - $(file_mtime "$f") <= 180 )) || return 1
    # 리셋 시각이 같은 계정이 둘이면 누구 것인지 모른다.
    [[ "$(cat "$USAGE_CACHE_DIR"/account-* 2>/dev/null | awk -v r="$reset" '$4 == r' | wc -l)" -eq 1 ]] || return 1
    read -r lfive lseven < "$f" || true
    [[ "$lseven" =~ ^[0-9]+$ ]] || return 1
    [[ "$lfive" =~ ^[0-9]+$ ]] || lfive=$five
    age=$(usage_cache_age "$1")
    # 같은 때 재도 상태줄이 1 낮게 나오곤 한다(52 대 53, 2026-12-22 실측) — 그만큼은 봐주고 높은 쪽을 쓴다.
    (( lseven + 1 >= seven && lseven <= seven + 3 + age / 20 )) || return 1
    (( lseven >= seven )) || lseven=$seven
    echo "$lfive $lseven $rest" | tee "$cache"
}

# 응답의 초기화권을 계정 칸에 남긴다: "<grant id> <끝 epoch>". 7d 를 지우는 권이 없으면 지운다.
# 대상이 아니라는 응답(surface 등)이면 손대지 않는다.
save_reset_grant() {
    local f="$RESET_GRANT_DIR/account-$1" response="$2" line
    jq -e '.cedar_ember.eligible == true' <<<"$response" >/dev/null 2>&1 || return 0
    line=$(jq -r '
        def epoch: (. // "") | sub("\\.[0-9]+"; "") | sub("[+-][0-9]{2}:[0-9]{2}$"; "Z")
            | if . == "" then 9999999999 else (try (strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) catch 9999999999) end;
        [.cedar_ember.grants[]?
         | select(any(.clears[]?; . == "seven_day"))
         | select((.resets_left // 0) > 0 and (.paused // false) == false)
         | select(.usable_now == true or .use_requires_limit == true)
         | [.id, (.ends_at | epoch)]]
        | sort_by(.[1]) | .[0] // empty | "\(.[0]) \(.[1])"' <<<"$response" 2>/dev/null) || return 0
    /bin/mkdir -p "$RESET_GRANT_DIR" 2>/dev/null
    if [[ -n "$line" ]]; then printf '%s\n' "$line" > "$f"; else /bin/rm -f "$f"; fi
}

# 계정 N 에 남은(아직 안 끝난) 7d 초기화권의 끝 epoch. 없으면 1.
reset_grant_ends() {
    local f="$RESET_GRANT_DIR/account-$1" id="" ends=""
    [[ -f "$f" ]] || return 1
    read -r id ends < "$f" 2>/dev/null || true
    [[ -n "$id" && "$ends" =~ ^[0-9]+$ ]] && (( ends > $(date +%s) )) || return 1
    echo "$ends"
}

# 초기화권을 늦어도 언제 써야 하나 — "<기한 epoch> grant|login". 로그인(refresh token)이 권보다
# 먼저 끝나면 그 뒤엔 권을 쓸 토큰이 없으니 로그인 끝이 기한이다(2026-12-22 m6: 19번은 로그인이
# 12-24 05:37, 권은 12-25 16:59 에 끝나 권 끝 30분 전을 기다리면 권을 버린다).
# $1 = 권 끝 epoch, $2 = 로그인 끝(login-expiry/ 의 값 — epoch, 모르면 빈 값, 죽었으면 revoked).
reset_grant_deadline() {
    local ends="$1" login="$2"
    if [[ "$login" =~ ^[0-9]+$ ]] && (( login > 0 && login < ends )); then
        echo "$login login"
    else
        echo "$ends grant"
    fi
}

# 계정 N 의 초기화권을 지금 쓸 때인가 — 까닭을 RESET_DUE_WHY 에 남긴다.
#  ① 7d 가 차서(포화·handicap 상한) 더 못 쓴다 — 지우면 다시 쓸 수 있을 때만(5h 가 막힌 거면 소용없다).
#  ② 기한(reset_grant_deadline — 권 끝, 로그인이 먼저 끝나면 로그인 끝)이 RESET_GRANT_LEAD 안이고
#     7d 가 0 이 아니다. 로그인이 이미 끝났으면 쓰지 않는다 — 10분마다 실패 기록만 남는다.
# ①이어도 자연 리셋이 기한보다 먼저이고 그때까지가 리셋 뒤 기한까지보다 짧으면 아낀다(RESET_HOLD_AT 에 리셋
# 시각) — 곧 거저 지워질 것에 권을 쓰느니, 옮겼다가 리셋된 뒤에 쓴다. $5 = 0 이면 옮길 곳이 없는 것이라 아끼지 않는다.
reset_grant_due() {
    local n="$1" five="$2" seven="$3" hc="$4" can_wait="${5:-1}" ends login="" deadline kind now nat=""
    RESET_DUE_WHY="" RESET_HOLD_AT=""
    ends=$(reset_grant_ends "$n") || return 1
    [[ "$seven" =~ ^[0-9]+$ ]] && (( seven > 0 )) || return 1
    [[ "$hc" =~ ^[0-9]+$ ]] || hc=0
    [[ -f "$LOGIN_EXPIRY_DIR/account-$n" ]] && { read -r login < "$LOGIN_EXPIRY_DIR/account-$n" 2>/dev/null || true; }
    now=$(date +%s)
    # 로그인이 끝났거나 죽었으면 요청할 토큰이 없다 — 꽉 찼어도 마찬가지다. 예전엔 10분마다 실패하고 그때마다 텔레그램 글이 됐다.
    [[ "$login" == revoked ]] && return 1
    [[ "$login" =~ ^[0-9]+$ ]] && (( login > 0 && login <= now )) && return 1
    read -r deadline kind <<<"$(reset_grant_deadline "$ends" "$login")"
    if { { is_saturated "$five" "$seven" && (( seven >= RESET_GRANT_MIN_SEVEN )); } || over_handicap_cap "$five" "$seven" "$hc"; } \
       && ! is_saturated "$five" 0 && ! over_handicap_cap "$five" 0 "$hc"; then
        [[ -f "$USAGE_CACHE_DIR/account-$n" ]] && { read -r _ _ _ nat _ < "$USAGE_CACHE_DIR/account-$n" || true; }
        if (( can_wait )) && [[ "$nat" =~ ^[0-9]+$ ]] && (( nat > now && nat < deadline && nat - now < deadline - nat )); then
            RESET_HOLD_AT="$nat"
            return 1
        fi
        RESET_DUE_WHY="7d ${seven}% 가 차서"
        return 0
    fi
    if (( deadline - now <= RESET_GRANT_LEAD )); then
        if [[ "$kind" == login ]]; then
            RESET_DUE_WHY="로그인이 $(fmt_epoch "$deadline" '+%m-%d %H:%M') 에 끝나 그 전에(7d ${seven}%)"
        else
            RESET_DUE_WHY="초기화권이 $(fmt_epoch "$ends" '+%m-%d %H:%M') 에 사라져서(7d ${seven}%)"
        fi
        return 0
    fi
    return 1
}

# 계정 N 의 초기화권을 쓴다($2 = 까닭). 되면 0 — 캐시의 7d 를 0 으로 고치고 기록을 남긴다.
# 안 되면 10분은 다시 묻지 않는다(매분 tick 이 같은 요청을 되풀이하지 않게).
claim_reset_grant() {
    local n="$1" why="$2" f="$RESET_GRANT_DIR/account-$1" grant="" ends="" email org cred token exp rid resp result
    local cache="$USAGE_CACHE_DIR/account-$1" before="?" tried=0 now
    read -r grant ends < "$f" 2>/dev/null || true
    [[ -n "$grant" ]] || return 1
    now=$(date +%s)
    [[ -f "$f.tried" ]] && read -r tried < "$f.tried" 2>/dev/null
    [[ "$tried" =~ ^[0-9]+$ ]] && (( now - tried < 600 )) && return 1
    email=$(jq -r --arg n "$n" '.accounts[$n].email // ""' "$SEQUENCE_FILE")
    org=$(jq -r --arg n "$n" '.accounts[$n].organizationUuid // ""' "$SEQUENCE_FILE")
    [[ -n "$email" && -n "$org" ]] || return 1
    echo "$now" > "$f.tried"
    if [[ "$n" == "$(pool_current_account "${POOL:-default}" 2>/dev/null || true)" ]]; then
        cred=$(read_live_credential)
    else
        cred=$(read_account_credentials "$n" "$email")
        exp=$(jq -r '.claudeAiOauth.expiresAt // 0' <<<"$cred" 2>/dev/null || echo 0)
        if ! [[ "$exp" =~ ^[0-9]+$ ]] || (( exp / 1000 <= now + 60 )); then
            # 쉬던 계정은 access token 이 끝나 있다 — --refresh 처럼 Claude Code 에 갱신을 맡긴다.
            ( cmd_refresh "$n" ) >/dev/null 2>&1 || true
            cred=$(read_account_credentials "$n" "$email")
        fi
    fi
    token=$(jq -r '.claudeAiOauth.accessToken // ""' <<<"$cred" 2>/dev/null)
    [[ -n "$token" ]] || return 1
    [[ -f "$cache" ]] && before=$(/usr/bin/awk '{print $2}' "$cache" 2>/dev/null)
    rid=$(uuidgen | tr -d - | tr '[:upper:]' '[:lower:]')
    # 토큰은 ps 에 안 보이게 -K - 로 넘긴다.
    resp=$(printf 'header = "Authorization: Bearer %s"\nurl = "%s"\n' "$token" \
            "https://api.anthropic.com/api/organizations/$org/reset_rate_limits" \
        | curl -sS -m 30 -K - -X POST -H "anthropic-beta: $USAGE_API_BETA" -H "Content-Type: application/json" \
            -H "User-Agent: $USAGE_API_UA" -H "x-app: cli" \
            --data "$(jq -cn --arg g "$grant" --arg r "$rid" '{program: "cedar_ember", grant_id: $g, request_id: $r}')" \
            2>/dev/null) || resp=""
    result=$(jq -r '.result // empty' <<<"$resp" 2>/dev/null || true)
    if [[ "$result" == "reset" ]]; then
        /bin/rm -f "$f" "$f.tried"
        if [[ -f "$cache" ]]; then
            /usr/bin/awk '{ $2 = 0; print }' "$cache" > "$cache.tmp" 2>/dev/null && /bin/mv "$cache.tmp" "$cache"
        fi
        echo "$(date '+%m-%d %H:%M') ♻️ Account-$n $email — $why 초기화권을 썼습니다: 7d ${before}% → 0%" | tee -a "$RESET_CLAIM_LOG"
        return 0
    fi
    # 같은 계정을 쓰는 다른 맥이 방금 썼을 수 있다(두 맥이 같은 때 상한에 닿는다). 다시 조회해 7d 가 내려가 있으면 된 것이다 —
    # 실패로 보면 비워진 계정을 두고 옮기고, «못 썼습니다» 글까지 나간다.
    if [[ "$result" == already_used && "$before" =~ ^[0-9]+$ ]]; then
        # 막 비워진 값은 몇 초 늦게 나온다 — 두 맥이 같은 순간에 쓰면 첫 조회는 옛 값이다(2026-12-25 16:29).
        local again i
        for i in 1 2 3 4; do
            (( i == 1 )) || sleep 5
            again=$(fetch_account_utilization "$n" "$email" "$cred" 2>/dev/null) || continue
            again=$(/usr/bin/awk '{print $2}' <<<"$again")
            if [[ "$again" =~ ^[0-9]+$ ]] && (( again + 20 < before )); then
                /bin/rm -f "$f" "$f.tried"
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] Account-$n reset grant was already used on another machine — 7d ${before}% → ${again}%, staying."
                return 0
            fi
        done
    fi
    # 이미 썼거나 대상이 아니면 권을 지운다 — 다음 조회가 맞는 값으로 다시 채운다.
    case "$result" in already_used|ineligible|unavailable) /bin/rm -f "$f" ;; esac
    echo "$(date '+%m-%d %H:%M') ⚠️ Account-$n $email — 초기화권을 못 썼습니다(${result:-응답 없음}$(jq -r '.reason // empty | " · " + .' <<<"$resp" 2>/dev/null || true))" | tee -a "$RESET_CLAIM_LOG"
    return 1
}

# 사용량 TSV 를 받아 쓸 때가 된 초기화권을 쓰고, 쓴 계정의 줄을 7d 0 으로 고쳐 RESET_DATA 에 돌려준다.
# $1 = claim(정말 쓴다) | simulate(미리보기 — 쓴 셈만 친다). 전역으로 돌려주므로 파이프가 아니라
# <<<"$data" 로 부른다(warm_cold_targets 와 같다).
claim_due_reset_grants() {
    local mode="$1" data rows="" row num email five seven handicap adjusted status rest usable=0
    # 첫 계정이 로그인 만료·백업 없음이면 아래에서 reset_grant_due 를 부르지 않는다 — 비워 두지 않으면 set -u 로 정기 전환이 죽는다.
    RESET_HOLD_AT=""
    data=$(cat)
    # 옮길 곳(차지도 상한에 닿지도 않은 계정)이 있나 — 없으면 권을 아끼지 않는다.
    while IFS=$'\x1f' read -r num email five seven handicap adjusted status rest; do
        [[ "$status" == "ok" || "$status" == "estimated" ]] || continue
        is_saturated "$five" "$seven" || over_handicap_cap "$five" "$seven" "$handicap" || usable=1
    done <<<"$data"
    while IFS= read -r row; do
        [[ -n "$row" ]] || continue
        IFS=$'\x1f' read -r num email five seven handicap adjusted status rest <<<"$row"
        if [[ "$status" == "ok" || "$status" == "estimated" ]] \
           && reset_grant_due "$num" "$five" "$seven" "$handicap" "$usable" \
           && { [[ "$mode" == "simulate" ]] || claim_reset_grant "$num" "$RESET_DUE_WHY"; }; then
            row=$(/usr/bin/awk -F$'\x1f' -v OFS=$'\x1f' '{ $4 = 0; $6 = ($3 ~ /^[0-9]+$/ ? $3 : 0) + $5; print }' <<<"$row")
        fi
        if [[ "$mode" == "claim" && -n "$RESET_HOLD_AT" ]]; then
            echo "Note: keeping Account-$num's reset grant — its weekly window resets on its own at $(fmt_epoch "$RESET_HOLD_AT" '+%m-%d %H:%M'), before the grant ends."
        fi
        RESET_HOLD_AT=""
        rows+="$row"$'\n'
    done <<<"$data"
    RESET_DATA="${rows%$'\n'}"
}

# 아직 알리지 않은 초기화권 기록을 찍고 알린 것으로 표시한다(--reset-claims-new, hub 가 ssh 로 부른다).
reset_claims_new() {
    local seen=0 total
    [[ -f "$RESET_CLAIM_LOG" ]] || return 0
    [[ -f "$RESET_CLAIM_LOG.sent" ]] && read -r seen < "$RESET_CLAIM_LOG.sent"
    [[ "$seen" =~ ^[0-9]+$ ]] || seen=0
    total=$(/usr/bin/wc -l < "$RESET_CLAIM_LOG" | tr -d ' ')
    (( total < seen )) && seen=0
    (( total > seen )) || return 0
    tail -n "+$(( seen + 1 ))" "$RESET_CLAIM_LOG"
    echo "$total" > "$RESET_CLAIM_LOG.sent"
}

fetch_account_utilization() {
    local account_num="$1"
    local email="$2"
    # $3: 호출자가 이미 읽어 둔 자격증명(선택). 키체인 조회는 계정당 ~30ms 라
    # 같은 루프에서 두 번 읽으면 그대로 두 배가 된다. 있으면 재사용한다.
    local cred="${3-}"

    if [[ -z "$cred" ]]; then
        cred=$(read_account_credentials "$account_num" "$email")
    fi
    if [[ -z "$cred" ]]; then
        echo "  [Account-$account_num $email] no credentials in backup" >&2
        return 1
    fi

    local access_token expires_at_ms
    access_token=$(echo "$cred" | jq -r '.claudeAiOauth.accessToken // ""' 2>/dev/null)
    expires_at_ms=$(echo "$cred" | jq -r '.claudeAiOauth.expiresAt // 0' 2>/dev/null)

    if [[ -z "$access_token" || "$access_token" == "null" ]]; then
        echo "  [Account-$account_num $email] no accessToken in credential blob" >&2
        return 1
    fi

    if [[ "$expires_at_ms" =~ ^[0-9]+$ ]]; then
        local now_ms=$(( $(date +%s) * 1000 ))
        if (( expires_at_ms > 0 && expires_at_ms <= now_ms )); then
            echo "  [Account-$account_num $email] accessToken expired; skipping" >&2
            return 1
        fi
    fi

    # Cache lookup: when CCSWITCH_USE_CACHE=1 and a fresh cache row exists,
    # skip the API call entirely. Honored only by --show-usage; --switch-lowest
    # never sets the env var so its decision uses live data.
    local cache_file="$USAGE_CACHE_DIR/account-$account_num"
    if [[ "${CCSWITCH_USE_CACHE:-0}" == "1" && -f "$cache_file" ]]; then
        local cache_mtime now_sec age
        if [[ "$(detect_platform)" == "macos" ]]; then
            cache_mtime=$(/usr/bin/stat -f %m "$cache_file" 2>/dev/null || echo 0)
        else
            cache_mtime=$(/usr/bin/stat -c %Y "$cache_file" 2>/dev/null || echo 0)
        fi
        now_sec=$(date +%s)
        age=$(( now_sec - cache_mtime ))
        if (( age >= 0 && age < USAGE_CACHE_TTL )); then
            cat "$cache_file"
            return 0
        fi
    fi

    # Fetch fresh. Capture body, headers, and HTTP status so we can detect
    # rate-limit (429) clearly and read its Retry-After header.
    local body_file hdrs_file status
    body_file=$(/usr/bin/mktemp -t ccswitch_body.XXXXXX) || {
        echo "  [Account-$account_num $email] mktemp failed" >&2
        return 1
    }
    hdrs_file=$(/usr/bin/mktemp -t ccswitch_hdrs.XXXXXX) || {
        /bin/rm -f "$body_file"
        echo "  [Account-$account_num $email] mktemp failed" >&2
        return 1
    }
    # 토큰은 ps 에 안 보이게 -K - 로 넘긴다.
    status=$(curl -sS --max-time "$USAGE_API_TIMEOUT" -K - \
        -D "$hdrs_file" \
        -o "$body_file" \
        -w "%{http_code}" \
        -H "anthropic-beta: $USAGE_API_BETA" \
        -H "User-Agent: $USAGE_API_UA" \
        -H "x-app: cli" \
        "$USAGE_API_URL?cedar_ember=1" 2>/dev/null < <(printf 'header = "Authorization: Bearer %s"\n' "$access_token")) || {
        /bin/rm -f "$body_file" "$hdrs_file"
        echo "  [Account-$account_num $email] usage API request failed (network/timeout)" >&2
        return 1
    }

    if [[ "$status" == "429" ]]; then
        # Anthropic returns a Retry-After header (seconds) on rate limits.
        # Extract case-insensitively and strip CR.
        local retry_after
        retry_after=$(/usr/bin/grep -i '^retry-after:' "$hdrs_file" 2>/dev/null \
            | /usr/bin/awk '{gsub(/\r/,""); print $2; exit}')
        /bin/rm -f "$body_file" "$hdrs_file"
        if [[ -n "$retry_after" ]]; then
            echo "  [Account-$account_num $email] rate-limited by Anthropic API (HTTP 429); Retry-After: ${retry_after}s" >&2
        else
            echo "  [Account-$account_num $email] rate-limited by Anthropic API (HTTP 429); no Retry-After header" >&2
        fi
        return 2
    fi

    if [[ "$status" != "200" ]]; then
        /bin/rm -f "$body_file" "$hdrs_file"
        echo "  [Account-$account_num $email] usage API HTTP $status" >&2
        return 1
    fi

    local response
    response=$(/bin/cat "$body_file")
    /bin/rm -f "$body_file" "$hdrs_file"

    # 5h 창이 열려 있지 않으면(그동안 안 썼거나 7d 가 막혀 못 쓴 계정) API 는
    # "five_hour": null 을 준다 — 5h 0 이고 7d 는 실측이다. 예전엔 이것을 이상한
    # 응답으로 버려, 실제 7d 100% 인 계정이 이틀 전 캐시(48%)로 남아 picker 가
    # 꽉 찬 계정으로 옮겼다(2026-10-31, 8번). 키가 아예 없으면 오류 응답이다.
    if ! echo "$response" | jq -e 'has("five_hour") and (.five_hour == null or (.five_hour.utilization | type) == "number")' >/dev/null 2>&1; then
        echo "  [Account-$account_num $email] unexpected usage API response" >&2
        return 1
    fi

    # Returns seven space-separated fields:
    #   <5h%> <7d%> <5h_resets_epoch> <7d_resets_epoch> <extra_enabled> <extra_util> <fable%>
    # resets_at are Unix epoch seconds; 0 if missing or unparsable.
    # extra_enabled is "true"/"false" from the live API (preferred over the
    # snapshot in backup config). extra_util is the rounded extra-usage
    # percentage (0 when disabled or absent).
    local five seven five_reset seven_reset extra_enabled extra_util fable
    five=$(echo "$response" | jq -r '((.five_hour.utilization // 0) | floor)')
    seven=$(echo "$response" | jq -r '((.seven_day.utilization // 0) | floor)')
    # Anthropic returns "2026-04-26T21:10:00.809428+00:00" (microseconds +
    # numeric tz). jq's fromdateiso8601 doesn't handle either; strip both,
    # then strptime+mktime as UTC. resets_at IS UTC per API contract.
    local _iso_to_epoch='(. // "") | sub("\\.[0-9]+"; "") | sub("[+-][0-9]{2}:[0-9]{2}$"; "Z") | if . == "" then 0 else (try (strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) catch 0) end'
    five_reset=$(echo "$response" | jq -r ".five_hour.resets_at | $_iso_to_epoch")
    seven_reset=$(echo "$response" | jq -r ".seven_day.resets_at | $_iso_to_epoch")
    extra_enabled=$(echo "$response" | jq -r '.extra_usage.is_enabled // false')
    extra_util=$(echo "$response" | jq -r '((.extra_usage.utilization // 0) | floor)')
    # Fable 은 별도 필드가 없고 limits[] 안에 weekly_scoped 로 들어온다:
    #   {kind:"weekly_scoped", percent:31, scope:{model:{display_name:"Fable"}}}
    # 없는 계정/플랜이면 -1 (미지원)로 두어 0%(=여유 만땅)와 구분한다.
    fable=$(echo "$response" | jq -r '[.limits[]? | select(.scope.model.display_name == "Fable") | .percent] | if length > 0 then (.[0] | floor) else -1 end')
    [[ "$fable" =~ ^-?[0-9]+$ ]] || fable=-1
    save_reset_grant "$account_num" "$response"

    local result="$five $seven $five_reset $seven_reset $extra_enabled $extra_util $fable"
    # Always write cache on success — even when the caller didn't request
    # cache use. Costs nothing and means a subsequent --show-usage hit
    # within TTL serves from disk without burning more API quota.
    /bin/mkdir -p "$USAGE_CACHE_DIR" 2>/dev/null
    if (( five_reset == 0 )) && [[ -f "$cache_file" ]]; then
        local prev_seven="" prev_five_reset="" prev_mtime=0
        read -r _ prev_seven prev_five_reset _ < "$cache_file" 2>/dev/null || true
        if [[ "$prev_five_reset" == "0" ]]; then
            if [[ "$(detect_platform)" == "macos" ]]; then
                prev_mtime=$(/usr/bin/stat -f %m "$cache_file" 2>/dev/null || echo 0)
            else
                prev_mtime=$(/usr/bin/stat -c %Y "$cache_file" 2>/dev/null || echo 0)
            fi
            note_used_without_five_hour "$account_num" "$email" "$prev_seven" "$seven" "$(( $(date +%s) - prev_mtime ))"
        fi
    fi
    printf '%s\n' "$result" > "$cache_file" 2>/dev/null
    echo "$result"
}

# Read this account's handicap from sequence.json.
# Args: account_num. Missing / null / non-integer yields 0.
# Fable 전용 handicap. 일반 handicap 과 별개로, "이 계정의 Fable 은
# 마지막에 써라" 를 표현한다. picker 는 fable + fable_handicap 을
# 유효값으로 보고, 그게 100 이상이면 Fable 여유 그룹에서 빠진다.
# 즉 100 을 주면 다른 계정 Fable 이 전부 소진된 뒤에야 쓰인다.
# 이 계정으로 실제 전환할 수 있는지 = 자격증명과 config 백업이 둘 다 비어 있지 않은지.
# 키체인 항목이 "존재하지만 비어 있는" 경우(로그인 만료 후 덮어써진 경우 등)도
# 여기서 걸러진다. perform_switch 가 "Missing backup data" 로 죽는 조건과 동일.
account_has_backup() {
    local account_num="$1" email="$2"
    # config 백업은 수 MB 라 변수로 읽지 않는다. 파일 크기만 본다.
    # (한 번 슬럽해서 ${var//...} 치환하면 bash 가 CPU 를 통째로 태운다.)
    local config_file
    config_file="$BACKUP_DIR/configs/.claude-config-${account_num}-${email}.json"
    [[ -s "$config_file" ]] || return 1
    # 자격증명은 작다. 키체인 항목이 "있지만 비어 있는" 경우까지 걸러낸다.
    local creds
    creds=$(read_account_credentials "$account_num" "$email")
    [[ -n "${creds//[[:space:]]/}" ]] || return 1
    ! refresh_expired "$creds"
}

# 백업 칸의 refresh token 이 만료됐다 — 그 계정으로 옮기면 access 가 만료되는 즉시
# (이미 만료면 곧바로) 세션이 「Login expired」로 멈춘다. /login 후 --add-account 말고는
# 복구할 길이 없으니 전환 후보에서 뺀다. 2026-11-02 17:00 7d 리셋 즉시 전환이 refresh 가
# 이미 만료된 4번으로 옮겨 1분 뒤 세션들이 로그인 만료로 멈췄다 — --list 와 알림은
# 이미 「refresh 만료」를 알고 있었는데 전환 판단만 안 봤다.
# 지금 쓰는 계정은 백업 칸이 아니라 live 저장소로 본다(live_login_expired) — 백업 칸은
# 동기화가 늦을 수 있다. refresh 만료는 로그인 28일 뒤로 고정이라 지금 쓰는 계정도 죽는다.
refresh_expired() {
    local refresh_ms
    refresh_ms=$(jq -r '.claudeAiOauth.refreshTokenExpiresAt // 0' <<<"$1" 2>/dev/null || echo 0)
    [[ "$refresh_ms" =~ ^[0-9]+$ ]] && (( refresh_ms > 0 && refresh_ms / 1000 <= $(date +%s) )) && return 0
    # Claude Code 는 refresh token 이 거절되면 토큰을 빈 문자열로 비운다. 만료 시각도 해시도 없어 따로 본다(칸이 아예 없는 옛 것은 아니다).
    jq -e '.claudeAiOauth.refreshToken == ""' <<<"$1" >/dev/null 2>&1 && return 0
    refresh_revoked "$1"
}

# 만료 시각 전에 죽은 refresh token(다른 곳의 로그아웃·회전 등). 만료 시각만으로는 알 수 없어서
# --refresh 가 Claude Code 에게 갱신을 시켜 「could not be refreshed」로 실패하면 그 토큰의
# sha256 을 REFRESH_DEAD_DIR 에 남긴다. 토큰 자체는 남기지 않는다. 다시 로그인하면 토큰이
# 바뀌어 표시는 저절로 풀린다. 2026-11-24 9번이 만료 8일 전에 죽어 --refresh 가 며칠째
# 「이미 죽음」을 냈는데 표·전환은 몰라서, 11:00 7d 리셋 즉시 전환이 9번으로 옮겼다.
refresh_token_hash() {
    local rt
    rt=$(jq -r '.claudeAiOauth.refreshToken // empty' <<<"$1" 2>/dev/null || true)
    [[ -n "$rt" ]] || return 1
    printf '%s' "$rt" | shasum -a 256 | cut -c1-64
}

refresh_revoked() {
    local hash
    hash=$(refresh_token_hash "$1") || return 1
    [[ -f "$REFRESH_DEAD_DIR/$hash" ]]
}

mark_refresh_dead() {
    local num="$1" hash
    hash=$(refresh_token_hash "$2") || return 0
    /bin/mkdir -p "$REFRESH_DEAD_DIR" 2>/dev/null || return 0
    echo "Account-$num $(date '+%Y-%m-%d %H:%M')" > "$REFRESH_DEAD_DIR/$hash" 2>/dev/null || true
}

get_account_fable_handicap() {
    local account_num="$1"
    [[ -f "$SEQUENCE_FILE" ]] || { echo 0; return; }
    local h
    h=$(jq -r --arg num "$account_num" '.accounts[$num].fableHandicap // 0' "$SEQUENCE_FILE" 2>/dev/null)
    if [[ "$h" =~ ^[0-9]+$ ]]; then
        echo "$h"
    else
        echo 0
    fi
}

get_account_handicap() {
    local account_num="$1"
    [[ -f "$SEQUENCE_FILE" ]] || { echo 0; return; }
    local h
    h=$(jq -r --arg num "$account_num" '.accounts[$num].handicap // 0' "$SEQUENCE_FILE" 2>/dev/null)
    if [[ "$h" =~ ^[0-9]+$ ]]; then
        echo "$h"
    else
        echo 0
    fi
}

# Collect usage for all managed accounts in ONE sweep. Performs one API
# call per account (unavoidable — each has its own token). Writes one TSV
# row per account to stdout:
#   num <TAB> email <TAB> five <TAB> seven <TAB> handicap <TAB> adjusted <TAB> status
# status is either "ok" or "unavailable"; on "unavailable" the numeric
# columns are blank except handicap.
# Callers compose this with render_usage_table and/or pick_from_usage_data
# so --switch-lowest and --show-usage can share one fetch.
gather_all_usage() {
    [[ -f "$SEQUENCE_FILE" ]] || return

    local nums
    nums=$(jq -r '.accounts | keys | map(tonumber) | sort | .[]' "$SEQUENCE_FILE")
    # 풀들이 지금 쓰는 계정 — 이 계정들은 백업 칸의 refresh 만료로 빼지 않는다.
    local live_nums=" " p
    for p in $(pool_names); do
        live_nums+="$(pool_current_account "$p" 2>/dev/null || true) "
    done
    # 이 풀이 지금 쓰는 계정은 백업 칸 대신 live 저장소의 로그인으로 본다 — refresh 만료는
    # 로그인 28일 뒤로 고정이라 지금 쓰는 계정도 죽는다(2026-11-22 m1 3번).
    local fetch_rc=0
    local pool_cur live_cred=""
    pool_cur=$(identify_current_account 2>/dev/null || true)
    [[ -n "$pool_cur" ]] && live_cred=$(read_live_credential || true)

    while read -r num; do
        [[ -z "$num" ]] && continue
        local email
        email=$(jq -r --arg num "$num" '.accounts[$num].email // ""' "$SEQUENCE_FILE")
        [[ -z "$email" ]] && continue

        local handicap util_pair five seven five_reset seven_reset fable
        local five_rem seven_rem adjusted status now has_extra
        local cache_file cached
        handicap=$(get_account_handicap "$num")
        # hasExtraUsageEnabled lives in this account's backup config blob.
        # Missing field → treat as no extra usage. Used by the saturated
        # tier in pick_from_usage_data.
        has_extra=$(jq -r '.oauthAccount.hasExtraUsageEnabled // false' \
            "$BACKUP_DIR/configs/.claude-config-${num}-${email}.json" 2>/dev/null)
        [[ "$has_extra" == "true" ]] || has_extra=false

        # Fetch fresh; on any failure other than rate-limit, fall back to
        # the last cached values (regardless of TTL). Stale-but-actionable
        # numbers beat blanks; render marks them with "?" so the operator
        # knows it's an estimate. Reset times are stored as absolute epochs
        # so remaining-time still tracks correctly even from old cache.
        # 자격증명은 이 루프에서 딱 한 번만 읽는다(키체인 조회가 계정당 ~30ms).
        # 읽은 값을 nobackup 판정과 fetch 양쪽에 재사용한다.
        local cred_cached config_backup
        cred_cached=$(read_account_credentials "$num" "$email")
        config_backup="$BACKUP_DIR/configs/.claude-config-${num}-${email}.json"
        local login_cred="$cred_cached" login_ms
        # live 를 못 읽으면(ssh 로 들어와 키체인이 잠김) 백업 칸 시각으로 — 보통 같은 로그인이다.
        [[ "$num" == "$pool_cur" && -n "$live_cred" ]] && login_cred="$live_cred"
        if [[ "$num" == "$pool_cur" ]]; then
            notify_login_expiry "$num" "$email" "$login_cred" 1
        elif [[ "$live_nums" != *" $num "* ]]; then
            notify_login_expiry "$num" "$email" "$login_cred"
        fi
        login_ms=$(jq -r '.claudeAiOauth.refreshTokenExpiresAt // 0' <<<"$login_cred" 2>/dev/null || echo 0)
        [[ "$login_ms" =~ ^[0-9]+$ ]] || login_ms=0
        local login_val="$(( login_ms / 1000 ))"
        refresh_revoked "$login_cred" && login_val="revoked"
        /bin/mkdir -p "$LOGIN_EXPIRY_DIR" 2>/dev/null \
            && echo "$login_val" > "$LOGIN_EXPIRY_DIR/account-$num" 2>/dev/null || true
        if [[ ! -s "$config_backup" || -z "${cred_cached//[[:space:]]/}" ]]; then
            # 전환 불가 계정. 캐시 추정치로 채우면 "5h=0/7d=0" 처럼 보여 picker 가
            # 최우선으로 고른 뒤 perform_switch 에서 죽는다. 아예 후보에서 뺀다.
            status="nobackup"
            echo "  [Account-$num $email] no backup credentials — excluded (re-login and run --add-account)" >&2
        elif [[ "$num" == "$pool_cur" ]] && refresh_expired "$live_cred"; then
            status="nobackup"
            echo "  [Account-$num $email] login expired (refresh token) — this session's login is dead; switching away (then run --relogin $num)" >&2
        elif [[ "$live_nums" != *" $num "* ]] && refresh_expired "$cred_cached"; then
            status="nobackup"
            if refresh_revoked "$cred_cached"; then
                echo "  [Account-$num $email] login revoked before expiry (refresh failed) — excluded (run --relogin $num)" >&2
            else
                echo "  [Account-$num $email] login expired (refresh token) — excluded (run --relogin $num)" >&2
            fi
        elif util_pair=$(fetch_account_utilization "$num" "$email" "$cred_cached") \
             || { fetch_rc=$?; [[ "$num" == "$pool_cur" ]] && { util_pair=$(live_usage "$num") \
                  || { (( $(usage_cache_age "$num") <= 600 )) && util_pair=$(cat "$USAGE_CACHE_DIR/account-$num"); }; }; }; then
            # 지금 계정만 조회가 막히면(429) 묵은 추정치가 되어, 실측이 없는 다른 계정으로 옮기곤 했다. 상태줄이 적은 값이나
            # 10분 안에 본 값(매분 점검이 캐시에 적는다)이 있으면 그것이 실측이다.
            status="ok"
        else
            cache_file="$USAGE_CACHE_DIR/account-$num"
            if [[ -f "$cache_file" ]] && cached=$(cat "$cache_file" 2>/dev/null) && [[ -n "$cached" ]]; then
                # 429 도 캐시가 있으면 그 계정만 추정치로 대체하고 나머지는 계속 조회한다.
                # 예전엔 한 계정의 429 가 표 전체를 중단시켰다.
                util_pair="$cached"
                status="estimated"
                echo "  [Account-$num $email] falling back to cached estimate" >&2
            elif (( fetch_rc == 2 )); then
                return 2
            else
                status="unavailable"
            fi
        fi

        local extra_util=""
        if [[ "$status" == "ok" || "$status" == "estimated" ]]; then
            five=$(echo "$util_pair" | awk '{print $1}')
            seven=$(echo "$util_pair" | awk '{print $2}')
            five_reset=$(echo "$util_pair" | awk '{print $3}')
            seven_reset=$(echo "$util_pair" | awk '{print $4}')
            # Fields 5-6 may be absent in legacy 4-field caches written
            # before the extra_usage extraction landed; fall back gracefully.
            local extra_enabled_live
            extra_enabled_live=$(echo "$util_pair" | awk '{print $5}')
            extra_util=$(echo "$util_pair" | awk '{print $6}')
            # 7번째 = Fable %. 구버전 캐시(6필드)면 비어 있으므로 -1(미지원) 처리.
            fable=$(echo "$util_pair" | awk '{print $7}')
            [[ "$fable" =~ ^-?[0-9]+$ ]] || fable=-1
            if [[ "$extra_enabled_live" == "true" || "$extra_enabled_live" == "false" ]]; then
                # Live API value supersedes the snapshot from backup config
                # so plan changes show up immediately.
                has_extra="$extra_enabled_live"
            fi
            now=$(date +%s)
            # Cache rollover: when working from cached data and a stored
            # reset epoch is already in the past, the window has rolled
            # over since cache write. The cached utilization (typically
            # the 100% reading from when the cap was hit) is stale —
            # treat that window as 0% so the algorithm doesn't keep
            # avoiding a slot that already refreshed.
            if [[ "$status" == "estimated" ]]; then
                if (( five_reset > 0 && five_reset <= now )); then
                    five=0
                fi
                if (( seven_reset > 0 && seven_reset <= now )); then
                    seven=0
                    # Fable 도 같이 되돌린다. API 에서 Fable 은
                    # kind=weekly_scoped / group=weekly 이고 resets_at 이
                    # seven_day 와 동일하다(마이크로초까지). 즉 7d 가 롤오버했으면
                    # Fable 도 반드시 리셋된 상태다.
                    # 이 보정이 없으면 캐시에 남은 Fable=100 때문에 "방금 주간
                    # 한도가 리셋된 계정"이 Fable 소진으로 오인돼 최하위로 밀린다.
                    if [[ "$fable" =~ ^[0-9]+$ ]]; then
                        fable=0
                    fi
                fi
            fi
            [[ "$status" == "ok" ]] && update_no_five_hour "$num" "$email" "$five_reset"
            if [[ "$five" == "0" ]] && (( five_reset == 0 )) && has_no_five_hour "$num" "$email"; then
                five="-"
            fi
            # Remaining-time fields are still needed for the table's
            # "5h-rst"/"7d-rst" columns and for cold-tier qualification
            # in the picker.
            five_rem=$(( five_reset > now ? five_reset - now : 0 ))
            seven_rem=$(( seven_reset > now ? seven_reset - now : 0 ))
            handicap=$(handicap_now "$num" "$handicap" "$seven_reset")
            # Adjusted utilization = max(5h, 7d) + handicap - urgency_bonus.
            #
            # raw component: whichever window is tighter is the binding
            # cap right now. handicap stacks on top per the existing
            # "leave headroom" semantic.
            #
            # urgency_bonus: when the *binding* window's reset is
            # imminent, the account's headroom is about to refresh
            # anyway, so we should prefer spending it now over saving
            # an account whose 7d cap won't refresh for days. Without
            # this, an account at 7d=65 with 8h to reset loses to an
            # account at 7d=48 with 4 days to reset — but the 65/8h one
            # is the better pick because right after reset it gives a
            # fresh 7d of full cap, contributing far more total usage
            # to the fleet than the 48/4d one will over the same horizon.
            #
            # Threshold = 48h. Outside that window urgency is 0. Inside,
            # each remaining hour costs 1 point of urgency bonus, capped
            # at 48 (i.e. reset-in-an-hour gets +47). The bonus stays
            # smaller than typical raw-max differences so a 7d=20 account
            # still beats a 7d=95 account even when 95's reset is hours
            # away — urgency tips the scale only between near-equal
            # candidates or when an account is about to refresh and
            # another is sitting on weeks of stale cap.
            # 임계는 binding 창의 길이에 맞춘다. 48h 는 7d 창을 전제로 고른
            # 값이라, 5h 창이 binding 일 때 그대로 쓰면 남은 시간이 항상
            # 5시간 미만이라 보너스가 매번 44~48 이 되어 raw_max 를 통째로
            # 덮어쓴다. 그러면 5h 9% 와 5h 38% 가 똑같이 adjusted 0 이 되어
            # picker 가 둘을 구분하지 못한다.
            local raw_max bind_rem urgency_window
            if [[ "$five" =~ ^[0-9]+$ ]] && (( five > seven )); then
                raw_max=$five; bind_rem=$five_rem; urgency_window=5
            else
                raw_max=$seven; bind_rem=$seven_rem; urgency_window=48
            fi
            local urgency_bonus=0
            # Skip urgency for handicapped accounts. Handicap's whole
            # point is "leave headroom on this account" — urgency would
            # invert that intent by promoting a handicapped account
            # whose 5h is about to reset to the top of the picker.
            # 이미 포화(100%)된 계정엔 urgency 를 주지 않는다. 보너스의 취지는
            # "곧 리셋되니 남은 걸 지금 써라" 인데, 100% 면 쓸 게 없어서 그
            # 전제가 성립하지 않는다. 그대로 두면 7d=100 인 죽은 계정이
            # adjusted 66 처럼 보여 hysteresis 가 전환을 막는다(실제 버그).
            if (( raw_max < 100 )) \
               && (( handicap == 0 )) && [[ "$bind_rem" =~ ^[0-9]+$ ]] && (( bind_rem > 0 )); then
                local bind_hours=$(( bind_rem / 3600 ))
                if (( bind_hours < urgency_window )); then
                    urgency_bonus=$(( urgency_window - bind_hours ))
                fi
            fi
            adjusted=$(( raw_max + handicap - urgency_bonus ))
            (( adjusted < 0 )) && adjusted=0
        else
            five=""; seven=""; five_rem=""; seven_rem=""; adjusted=""; fable=-1
        fi

        # Use ASCII US (\x1f, Unit Separator) instead of tab as the TSV
        # delimiter. Bash `read -r` with IFS=$'\t' treats tab as whitespace
        # and collapses consecutive tabs, dropping empty fields. With a
        # non-whitespace separator, empty fields are preserved.
        local fable_hc
        fable_hc=$(get_account_fable_handicap "$num")
        printf '%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\n' \
            "$num" "$email" "$five" "$seven" "$handicap" "$adjusted" "$status" \
            "$five_rem" "$seven_rem" "$has_extra" "$extra_util" "$fable" "$fable_hc"
    done <<< "$nums"
}

# Format seconds-remaining as a compact human string.
# < 1h: "Nm"   < 1d: "NhMm"   else: "NdNh".  Empty input → "-".
format_remaining() {
    local sec="${1:-}"
    if [[ -z "$sec" || "$sec" == "0" ]]; then echo "-"; return; fi
    if (( sec < 0 )); then echo "0m"; return; fi
    local d=$(( sec / 86400 ))
    local h=$(( (sec % 86400) / 3600 ))
    local m=$(( (sec % 3600) / 60 ))
    if (( d > 0 )); then
        printf '%dd%dh' "$d" "$h"
    elif (( h > 0 )); then
        printf '%dh%dm' "$h" "$m"
    else
        printf '%dm' "$m"
    fi
}

# Render a usage table from gather_all_usage TSV on stdin.
# Args: current_account_num (used for the "*" active marker).
# 표의 한 줄(12칸). $1 이 0 이면 5h%·5h-rst 두 칸(4·5번째)을 뺀다.
usage_table_row() {
    local with_five="$1"; shift
    if (( with_five )); then
        printf '%-3s %-2s %-32s %5s %7s %5s %7s %8s %9s %9s %4s %7s %12s\n' "$@"
    else
        printf '%-3s %-2s %-32s %5s %7s %8s %9s %9s %4s %7s %12s\n' "$1" "$2" "$3" "${@:6}"
    fi
}

render_usage_table() {
    local current_account="${1:-}"
    local num email five seven handicap adjusted status five_rem seven_rem has_extra extra_util fable fable_hc prefix ext_disp fable_disp
    # 5h 한도가 있는 계정이 하나도 없으면(모든 줄이 「-」) 5h 두 칸은 보여 줄 게 없어 뺀다.
    # 그래서 줄을 먼저 다 받아 둔다.
    local rows=() row with_five=0
    while IFS= read -r row; do
        [[ -n "$row" ]] || continue
        rows+=("$row")
        IFS=$'\x1f' read -r num email five seven handicap adjusted status five_rem seven_rem has_extra extra_util fable fable_hc <<<"$row"
        [[ "$status" == "ok" || "$status" == "estimated" ]] && [[ -n "$five" && "$five" != "-" ]] && with_five=1
    done
    usage_table_row "$with_five" \
        "" "#" "Email" "5h%" "5h-rst" "7d%" "7d-rst" "Fable" "Handicap" "Adjusted" "Ext" "Login" "Reset"
    # Login 칸: 로그인(refresh token) 만료까지 남은 시간 — 로그인 28일 뒤로 고정, 써도 늘지 않는다.
    # 만료 전에 죽은 로그인(refresh_revoked)은 「revoked」.
    # Reset 칸: 7d 를 지우는 초기화권이 남았으면 그 권이 끝나는 때(reset_grant_ends).
    local login_disp login_s now reset_disp reset_s
    now=$(date +%s)
    for row in ${rows[@]+"${rows[@]}"}; do
        IFS=$'\x1f' read -r num email five seven handicap adjusted status five_rem seven_rem has_extra extra_util fable fable_hc <<<"$row"
        [[ -z "$num" ]] && continue
        if [[ "$num" == "$current_account" ]]; then prefix="*"; else prefix=" "; fi
        login_disp="?"; login_s=0
        [[ -f "$LOGIN_EXPIRY_DIR/account-$num" ]] && read -r login_s < "$LOGIN_EXPIRY_DIR/account-$num"
        if [[ "$login_s" == "revoked" ]]; then
            login_disp="revoked"
        elif [[ "$login_s" =~ ^[0-9]+$ ]] && (( login_s > 0 )); then
            if (( login_s <= now )); then login_disp="expired"; else login_disp=$(format_back_in $(( login_s - now ))); fi
        fi
        reset_disp="-"
        reset_s=$(reset_grant_ends "$num") && reset_disp="~$(fmt_epoch "$reset_s" '+%m-%d %H:%M')"
        # Fable 컬럼: -1(또는 비어있음)은 이 계정/플랜에 Fable 한도가 없다는 뜻.
        # Fable handicap 이 걸려 있으면 "53+100" 처럼 붙여 보여준다.
        # 왜 안 뽑히는지 표에서 바로 보이게 하기 위함.
        if [[ "$fable" =~ ^[0-9]+$ ]]; then
            if [[ "$fable_hc" =~ ^[0-9]+$ ]] && (( fable_hc > 0 )); then
                fable_disp="${fable}+${fable_hc}"
            else
                fable_disp="${fable}%"
            fi
        else
            fable_disp="-"
        fi
        # Ext column: prefer the live extra_usage.utilization% from the
        # API. Fall back to "yes" (enabled but utilization unknown) when
        # cached/legacy. "-" when extra usage is not enabled.
        if [[ "$has_extra" == "true" ]]; then
            if [[ "$extra_util" =~ ^[0-9]+$ ]]; then
                ext_disp="${extra_util}%"
            else
                ext_disp="yes"
            fi
        else
            ext_disp="-"
        fi
        if [[ "$status" == "ok" ]]; then
            usage_table_row "$with_five" \
                "$prefix" "$num" "$email" \
                "$five" "$(format_remaining "$five_rem")" \
                "$seven" "$(format_remaining "$seven_rem")" \
                "$fable_disp" "$handicap" "$adjusted" "$ext_disp" "$login_disp" "$reset_disp"
        elif [[ "$status" == "estimated" ]]; then
            # "?" suffix marks values as cached estimates. Reset-time columns
            # interpolate naturally because cached reset epochs are absolute.
            usage_table_row "$with_five" \
                "$prefix" "$num" "$email" \
                "$([[ "$five" == "-" ]] && echo "-" || echo "${five}?")" "$(format_remaining "$five_rem")" \
                "${seven}?" "$(format_remaining "$seven_rem")" \
                "$fable_disp" "$handicap" "${adjusted}?" "$ext_disp" "$login_disp" "$reset_disp"
        else
            usage_table_row "$with_five" \
                "$prefix" "$num" "$email" "-" "-" "-" "-" "-" "$handicap" \
                "$([[ "$status" == "nobackup" ]] && echo "no-backup" || echo "N/A")" "$ext_disp" "$login_disp" "$reset_disp"
        fi
    done
}

# Pick account number from gather_all_usage TSV on stdin.
# Optional arg: current active num — used for round-robin tie-break in
# maxed-with-extra and to keep "Next target" stable when nothing better
# exists.
#
# Priority tiers (higher tier wins; tie-break = lowest adjusted, except
# stale tier which uses smaller num):
#   1) stale  (status=="unavailable") — refresh expired token.
#   2) cold   (5h=0 AND no 5h reset_at AND 7d != 100) — start the 5h
#      clock so the slot becomes a usable resource later.
#   3) healthy-clean (status=="ok" AND neither window at 100% AND
#      handicap==0) — normal pick.
#   4) maxed-with-extra (some window at 100% but hasExtraUsageEnabled
#      for that account) — overage usage is paid but works. Within this
#      tier the current active num is excluded first, so the picker
#      rotates between equally-eligible ext accounts on each run instead
#      of always re-picking the same lowest-extra_util one. Falls back
#      to including current only if it's the sole candidate.
#   5) healthy-handicap (status=="ok" AND neither window at 100% AND
#      handicap>0) — handicap means "leave headroom", so prefer paying
#      for overage on a maxed-with-extra account before dipping into
#      this slot. Only picked when no ext capacity is available.
#   6) maxed-no-extra (some window at 100% AND no extra usage) — last
#      resort before blocked-handicap. 가장 빨리 다시 쓸 수 있는(막힌 창이
#      모두 풀리는) 계정을 고른다 — saturated_back_in.
#   7) blocked-handicap (handicap>0 AND adjusted>=100) — handicap
#      treats the account as if it were maxed regardless of available
#      extra capacity. Picked only if every other tier is empty so a
#      cron run never silently fails when the whole fleet is exhausted.
# Prints empty only if absolutely no rows.
pick_from_usage_data() {
    local current_num="${1:-}"
    local stale_num=""
    local cold_num="" cold_score="" cold_rem=""
    # cold 도 Fable 여유 유무로 갈라 담는다. Fable 이 남은 계정이 하나라도
    # 있으면 소진된 계정은 어떤 tier 로도 이기지 못하게 하기 위함.
    local cold_fable_num="" cold_fable_score="" cold_fable_rem=""
    local healthy_num="" healthy_score="" healthy_rem=""
    # 리셋 임박 + 여유 있는 계정. healthy 보다 먼저 쓴다.
    local expiring_num="" expiring_rem="" expiring_score=""
    # maxed-extra has two collectors: "_alt" excludes the current active
    # num to enforce round-robin; the unsuffixed one keeps every ext
    # candidate so we can still fall back when current is the only one.
    local maxed_extra_num="" maxed_extra_eu="" maxed_extra_adj=""
    local maxed_extra_alt_num="" maxed_extra_alt_eu="" maxed_extra_alt_adj=""
    local maxed_noextra_num="" maxed_noextra_score="" maxed_noextra_back=""
    local blocked_num="" blocked_score=""
    local num email five seven handicap adjusted status five_rem seven_rem has_extra extra_util fable fable_hc
    # 5h 제한 없는 판의 EDF 수집기 — 7d 리셋이 가장 이른 계정. handicap 은 위
    # blocked-handicap 에서 상한으로만 작동한다(raw+handicap >= 100 이면 후보가 아님).
    local data edf_mode=0 edf_num="" edf_rem="" edf_score=""
    data=$(cat)
    all_no_five_hour_rows <<<"$data" && edf_mode=1
    # Fable 우선 선택용 수집기. healthy tier 안에서 "Fable 여유 있는 계정" 을
    # 별도로 모아, 있으면 그쪽을 먼저 쓴다. 전부 소진(100%)되면 기존 로직대로.
    local fable_num="" fable_score="" fable_rem=""
    # 초기화권이 남은 계정(reset-grant). 차면 초기화하고 계속 쓰므로 먼저 채운다.
    local grant_num="" grant_ends="" grant_key="" g_ends g_cur g_seven g_soon g_after g_tight g_key
    while IFS=$'\x1f' read -r num email five seven handicap adjusted status five_rem seven_rem has_extra extra_util fable fable_hc; do
        [[ -z "$num" ]] && continue
        # 유효 Fable = 실제 사용률 + 계정별 Fable handicap.
        # handicap 100 을 주면 유효값이 항상 100 이상이라 Fable 여유 그룹에서
        # 빠지고, 결과적으로 그 계정 Fable 은 가장 마지막에 쓰이게 된다.
        # Fable 미지원(-1)은 handicap 과 무관하게 -1 로 유지한다.
        local fable_eff="$fable"
        if [[ "$fable" =~ ^[0-9]+$ ]]; then
            [[ "$fable_hc" =~ ^[0-9]+$ ]] || fable_hc=0
            fable_eff=$(( fable + fable_hc ))
            (( fable_eff > 100 )) && fable_eff=100
            if (( fable_hc > 0 )); then
                why_acct "$num" "Fable 유효 ${fable_eff} = 실제 ${fable}% + handicap ${fable_hc}"
            fi
        fi
        if [[ "$status" == "nobackup" ]]; then
            why_acct "$num" "제외: 백업 자격증명 없음 (전환 불가)"
            continue
        fi
        if [[ "$status" == "unavailable" ]]; then
            why_acct "$num" "stale 후보: 사용량 조회 실패 (토큰 갱신 목적)"
            if [[ -z "$stale_num" ]] || (( num < stale_num )); then
                stale_num="$num"
            fi
            continue
        fi
        # status=="ok" from here on.
        # Normalize seven_rem for tie-break math. seven_rem==0 means we
        # don't know when this account's 7d window resets (no
        # resets_at from the API). Treat unknown as "infinity remaining"
        # so it loses every closer-reset tie-break — otherwise a 0
        # would *win* the "smaller is better" comparison and incorrectly
        # promote unknown-reset accounts over known-imminent-reset ones.
        local seven_rem_norm="${seven_rem:-0}"
        [[ "$seven_rem_norm" =~ ^[0-9]+$ ]] || seven_rem_norm=0
        if [[ "$seven_rem_norm" == "0" ]]; then
            seven_rem_norm=999999999
        fi
        # Handicap override: any handicap>0 account whose raw-max +
        # handicap reaches 100% is treated as effectively blocked, even
        # if extra usage would normally rescue it. The user's intent for
        # handicap is "leave headroom" — honoring extra here would defeat
        # that. Route to blocked tier and skip all other classification so
        # one such account can't masquerade as healthy/cold elsewhere.
        # NOTE: must check raw+handicap, not the displayed `adjusted`,
        # because adjusted now subtracts an urgency_bonus when reset is
        # near — that would let an account at raw=80+handicap=30 (=110,
        # should be blocked) slip through with a 2h-to-reset bonus of
        # 46 lowering adjusted to 64.
        # 숫자인 창만 본다. 둘 다 숫자일 때만 셌더니 5h 제한 없는 계정(5h 「-」)은
        # raw 가 0 이 되어 handicap 상한이 걸리지 않았다 — 7d 77% + handicap 30 도
        # 후보로 남았다(2026-11-12, EDF 시험에서 발견).
        local raw_max_p=0
        [[ "$five" =~ ^[0-9]+$ ]] && raw_max_p=$five
        [[ "$seven" =~ ^[0-9]+$ ]] && (( seven > raw_max_p )) && raw_max_p=$seven
        local raw_with_handicap=$(( raw_max_p + handicap ))
        if over_handicap_cap "$five" "$seven" "$handicap"; then
            why_acct "$num" "blocked-handicap: raw ${raw_max_p}% + handicap ${handicap} = ${raw_with_handicap} >= 100 (최후 수단)"
            if [[ -z "$blocked_num" ]] || (( raw_with_handicap < blocked_score )); then
                blocked_num="$num"
                blocked_score="$raw_with_handicap"
            fi
            continue
        fi
        # Cold-tier qualification: 5h=0 + no known 5h reset + 7d not maxed.
        # Cold ignores handicap because its purpose is starting the 5h
        # clock, which doesn't conflict with "use this account less".
        # Tie-break: smaller seven_rem wins (closer 7d reset = the
        # account's headroom is about to refresh anyway, so spend it
        # first rather than burning a slot with weeks of cap left).
        if ! is_cold_candidate "$five" "$five_rem" "$seven" "$status"; then
            if [[ "$five" == "-" ]]; then
                why_acct "$num" "cold 제외: 5h 제한 없음 — 건드려도 5h 창이 안 열림"
            elif [[ "$five" == "0" && ( -z "$five_rem" || "$five_rem" == "0" ) ]]; then
                if [[ "$status" != "ok" ]]; then
                    why_acct "$num" "cold 제외: 실측 없음(status=${status}) — 5h 0 은 추정치"
                else
                    why_acct "$num" "cold 제외: 7d ${seven}% >= COLD_MAX_SEVEN(${COLD_MAX_SEVEN})"
                fi
            fi
        fi
        if is_cold_candidate "$five" "$five_rem" "$seven" "$status"; then
            if fable_priority_enabled \
               && [[ "$fable_eff" =~ ^[0-9]+$ ]] && (( fable_eff < 100 )); then
                # Fable 여유 있는 cold — 최우선 그룹 (Fable 우선 모드일 때만).
                why_acct "$num" "cold(Fable 여유) 후보: 5h 미사용, 7d ${seven}%, Fable 유효 ${fable_eff}, adjusted ${adjusted}"
                if [[ -z "$cold_fable_num" ]]; then
                    cold_fable_num="$num"; cold_fable_score="$adjusted"; cold_fable_rem="$seven_rem_norm"
                elif (( adjusted < cold_fable_score )); then
                    cold_fable_num="$num"; cold_fable_score="$adjusted"; cold_fable_rem="$seven_rem_norm"
                elif (( adjusted == cold_fable_score && seven_rem_norm < cold_fable_rem )); then
                    cold_fable_num="$num"; cold_fable_score="$adjusted"; cold_fable_rem="$seven_rem_norm"
                fi
            else
                # Fable 소진(100%) 또는 미지원(-1) — 후순위 그룹.
                why_acct "$num" "cold 후보: 5h 미사용, 7d ${seven}%, Fable 유효 ${fable_eff}, adjusted ${adjusted}"
                if [[ -z "$cold_num" ]]; then
                    cold_num="$num"; cold_score="$adjusted"; cold_rem="$seven_rem_norm"
                elif (( adjusted < cold_score )); then
                    cold_num="$num"; cold_score="$adjusted"; cold_rem="$seven_rem_norm"
                elif (( adjusted == cold_score && seven_rem_norm < cold_rem )); then
                    cold_num="$num"; cold_score="$adjusted"; cold_rem="$seven_rem_norm"
                fi
            fi
        fi
        # Saturation classification.
        # Healthy tie-break: same seven_rem rule as cold — when two
        # accounts have identical adjusted (common when the API hands
        # back integer percentages), prefer the one whose 7d window is
        # closer to resetting. Otherwise the picker would lock onto the
        # lowest num forever and waste imminent-reset headroom.
        if ! is_saturated "$five" "$seven"; then
            # Single healthy tier: handicap already lives in `adjusted`
            # (max + handicap), so a handicapped account competes on its
            # score alone — no separate lower tier. This is what lets a
            # handicapped account with the lowest adjusted win over a
            # non-handicap account sitting at, say, 94%. The
            # blocked-handicap guard above still fully excludes a
            # handicapped account whose raw+handicap >= 100.
            why_acct "$num" "healthy 후보: 5h ${five}%, 7d ${seven}%, adjusted ${adjusted}"
            if [[ -z "$healthy_num" ]]; then
                healthy_num="$num"; healthy_score="$adjusted"; healthy_rem="$seven_rem_norm"
            elif (( adjusted < healthy_score )); then
                healthy_num="$num"; healthy_score="$adjusted"; healthy_rem="$seven_rem_norm"
            elif (( adjusted == healthy_score && seven_rem_norm < healthy_rem )); then
                healthy_num="$num"; healthy_score="$adjusted"; healthy_rem="$seven_rem_norm"
            fi
            if (( edf_mode )); then
                why_acct "$num" "edf 후보: 7d ${seven}%, 리셋까지 $(format_back_in "$seven_rem_norm")"
                if [[ -z "$edf_num" ]] \
                   || (( seven_rem_norm < edf_rem )) \
                   || (( seven_rem_norm == edf_rem && adjusted < edf_score )); then
                    edf_num="$num"; edf_rem="$seven_rem_norm"; edf_score="$adjusted"
                fi
            fi
            # 초기화권이 남은 계정을 먼저 채운다 — 차면 옮기지 않고 초기화하고 계속 쓴다
            # (claim_due_reset_grants). 권이 먼저 끝나는 쪽부터, 같으면 지금 계정(오가지 않게),
            # 곧(EXPIRING_MAX_HOURS 안에) 저절로 리셋되는 쪽(남은 몫이 거저 사라진다), 저절로 리셋된 뒤 권 끝까지 하루가 안 남는
            # 쪽(그때는 다시 채울 시간이 없어 권을 버린다 — 2026-12-22: 12-25 16:00 에 리셋되고 권은 16:59 에 끝나는 1번이
            # handicap 때문에 맨 뒤였다), handicap 이 작은 쪽(덜 쓰기로 한
            # 계정은 뒤로), 7d 리셋이 이른 쪽, 그다음 7d 가 높은 쪽(먼저 차서 먼저 쓴다).
            if g_ends=$(reset_grant_ends "$num"); then
                g_cur=0; g_seven=0
                [[ "$num" == "$current_num" ]] && g_cur=1
                [[ "$seven" =~ ^[0-9]+$ ]] && g_seven=$seven
                why_acct "$num" "reset-grant 후보: 초기화권 ~$(fmt_epoch "$g_ends" '+%m-%d %H:%M'), 7d ${seven}%"
                # 앞 칸부터 견준다: 권 끝, 지금 계정이 아님, 곧 리셋이 아님, 리셋 뒤에 채울 시간이 있음, handicap, 7d 리셋까지, 남은 7d. 작은 쪽이 먼저.
                g_soon=1; is_expiring_candidate "$seven" "$seven_rem" && g_soon=0
                g_after=$(( g_ends - $(date +%s) - seven_rem_norm )) # 저절로 리셋된 뒤 권 끝까지 남는 초
                g_tight=1; (( g_after > 0 && g_after < 86400 )) && g_tight=0
                g_key=$(printf '%012d %d %d %d %03d %010d %03d' "$g_ends" "$(( 1 - g_cur ))" "$g_soon" "$g_tight" "$handicap" "$seven_rem_norm" "$(( 100 - g_seven ))")
                if [[ -z "$grant_num" || "$g_key" < "$grant_key" ]]; then
                    grant_num="$num"; grant_ends="$g_ends"; grant_key="$g_key"
                fi
            fi
            # 리셋이 임박한데 여유가 남은 계정. 가장 임박한 것부터,
            # 동률이면 adjusted 낮은 쪽.
            if is_expiring_candidate "$seven" "$seven_rem"; then
                why_acct "$num" "expiring 후보: 7d ${seven}% (< ${EXPIRING_MAX_SEVEN}), 리셋까지 $(( seven_rem / 3600 ))h (<= ${EXPIRING_MAX_HOURS}h)"
                if [[ -z "$expiring_num" ]] \
                   || (( seven_rem < expiring_rem )) \
                   || (( seven_rem == expiring_rem && adjusted < expiring_score )); then
                    expiring_num="$num"; expiring_rem="$seven_rem"; expiring_score="$adjusted"
                fi
            fi
            # Fable 여유가 남은 계정(0 <= fable < 100)만 따로 모은다.
            # 정렬 키는 Fable 사용률 오름차순(가장 많이 남은 순), 동률이면
            # adjusted, 그 다음 7d reset 임박 순.
            if fable_priority_enabled \
               && [[ "$fable_eff" =~ ^[0-9]+$ ]] && (( fable_eff < 100 )); then
                why_acct "$num" "fable-first 후보: Fable 유효 ${fable_eff} (< 100), adjusted ${adjusted}"
                if [[ -z "$fable_num" ]]; then
                    fable_num="$num"; fable_score="$fable_eff"; fable_rem="$adjusted"
                elif (( fable_eff < fable_score )); then
                    fable_num="$num"; fable_score="$fable_eff"; fable_rem="$adjusted"
                elif (( fable_eff == fable_score && adjusted < fable_rem )); then
                    fable_num="$num"; fable_score="$fable_eff"; fable_rem="$adjusted"
                fi
            fi
        elif [[ "$has_extra" == "true" ]]; then
            why_acct "$num" "maxed-with-extra: 5h ${five}% / 7d ${seven}% 포화, extra-usage 있음"
            # maxed-with-extra. Treat all candidates as equal-priority
            # (every pick costs paid overage), but prefer "not current" so
            # consecutive runs alternate between them. Tie-break inside
            # each collector: lowest extra_util%, then lowest adjusted.
            # extra_util missing → assume 100 so unknown-ext doesn't beat
            # an account with a known low ext%.
            local eu
            if [[ "$extra_util" =~ ^[0-9]+$ ]]; then eu="$extra_util"; else eu=100; fi
            if [[ -z "$maxed_extra_num" ]]; then
                maxed_extra_num="$num"; maxed_extra_eu="$eu"; maxed_extra_adj="$adjusted"
            elif (( eu < maxed_extra_eu )); then
                maxed_extra_num="$num"; maxed_extra_eu="$eu"; maxed_extra_adj="$adjusted"
            elif (( eu == maxed_extra_eu && adjusted < maxed_extra_adj )); then
                maxed_extra_num="$num"; maxed_extra_eu="$eu"; maxed_extra_adj="$adjusted"
            fi
            if [[ -n "$current_num" && "$num" != "$current_num" ]]; then
                if [[ -z "$maxed_extra_alt_num" ]]; then
                    maxed_extra_alt_num="$num"; maxed_extra_alt_eu="$eu"; maxed_extra_alt_adj="$adjusted"
                elif (( eu < maxed_extra_alt_eu )); then
                    maxed_extra_alt_num="$num"; maxed_extra_alt_eu="$eu"; maxed_extra_alt_adj="$adjusted"
                elif (( eu == maxed_extra_alt_eu && adjusted < maxed_extra_alt_adj )); then
                    maxed_extra_alt_num="$num"; maxed_extra_alt_eu="$eu"; maxed_extra_alt_adj="$adjusted"
                fi
            fi
        else
            # 전부 막혔으면 가장 빨리 다시 쓸 수 있는 계정에 가 있는다 — 풀리는 순간
            # 전환·재시작 없이 바로 쓴다. 다시 쓸 수 있는 시각 = 막힌 창들이 모두
            # 풀리는 시각(둘 다 막혔으면 늦은 쪽). 모르면 맨 뒤. 동률이면 adjusted.
            local back
            back=$(saturated_back_in "$five" "$five_rem" "$seven" "$seven_rem")
            why_acct "$num" "maxed-no-extra: 포화 + extra-usage 없음, $(format_back_in "$back") 뒤 풀림"
            if [[ -z "$maxed_noextra_num" ]] \
               || (( back < maxed_noextra_back )) \
               || (( back == maxed_noextra_back && adjusted < maxed_noextra_score )); then
                maxed_noextra_num="$num"; maxed_noextra_score="$adjusted"; maxed_noextra_back="$back"
            fi
        fi
    done <<<"$data"
    if [[ -n "$stale_num" ]]; then
        why "→ 선택: Account-$stale_num (tier=stale — 토큰 갱신 우선)"
        echo "$stale_num"
    elif [[ -n "$cold_fable_num" ]]; then
        why "→ 선택: Account-$cold_fable_num (tier=cold-fable — Fable 여유 + 5h 미사용)"
        # ── Fable 여유가 있는 그룹 (cold → healthy) ──────────────────
        # Fable 잔량이 tier 보다 우선한다. 예전엔 cold 가 fable 보다 위라
        # Fable 100% 계정이 "5h 가 0" 이라는 이유만으로 계속 뽑혔다.
        echo "$cold_fable_num"
    elif [[ -n "$fable_num" ]]; then
        why "→ 선택: Account-$fable_num (tier=fable-first — Fable 유효 ${fable_score})"
        echo "$fable_num"
    elif [[ -n "$grant_num" ]]; then
        why "→ 선택: Account-$grant_num (tier=reset-grant — 초기화권 ~$(fmt_epoch "$grant_ends" '+%m-%d %H:%M') 이 남아 먼저 채운다)"
        echo "$grant_num"
    elif [[ -n "$cold_num" ]]; then
        why "→ 선택: Account-$cold_num (tier=cold — 5h 클럭 시작)"
        # ── 여기부터 Fable 소진/미지원 그룹 ───────────────────────────
        echo "$cold_num"
    elif [[ -n "$edf_num" ]]; then
        why "→ 선택: Account-$edf_num (tier=edf — 5h 제한 없는 판, 7d 리셋이 가장 이름: $(format_back_in "$edf_rem") 뒤)"
        echo "$edf_num"
    elif [[ -n "$expiring_num" ]]; then
        why "→ 선택: Account-$expiring_num (tier=expiring — 7d 리셋까지 $(( expiring_rem / 3600 ))h, 여유 남음)"
        echo "$expiring_num"
    elif [[ -n "$healthy_num" ]]; then
        why "→ 선택: Account-$healthy_num (tier=healthy — adjusted ${healthy_score} 최저)"
        echo "$healthy_num"
    elif [[ -n "$maxed_extra_alt_num" ]]; then
        why "→ 선택: Account-$maxed_extra_alt_num (tier=maxed-extra-alt — 포화지만 extra-usage)"
        echo "$maxed_extra_alt_num"
    elif [[ -n "$maxed_extra_num" ]]; then
        why "→ 선택: Account-$maxed_extra_num (tier=maxed-extra)"
        echo "$maxed_extra_num"
    elif [[ -n "$maxed_noextra_num" ]]; then
        why "→ 선택: Account-$maxed_noextra_num (tier=maxed-no-extra — 전부 포화, $(format_back_in "$maxed_noextra_back") 뒤 가장 먼저 풀림)"
        echo "$maxed_noextra_num"
    else
        echo "$blocked_num"
    fi
}

# Check if account exists. Matches by (email, organizationUuid) when the uuid
# is provided, falling back to email-only for callers that have no uuid.
account_exists() {
    local email="$1"
    local org_uuid="${2:-}"

    [[ -f "$SEQUENCE_FILE" ]] || return 1

    if [[ -n "$org_uuid" ]]; then
        jq -e --arg email "$email" --arg ou "$org_uuid" '
            .accounts[] | select(.email == $email and (.organizationUuid // "") == $ou)
        ' "$SEQUENCE_FILE" >/dev/null 2>&1
    else
        jq -e --arg email "$email" '.accounts[] | select(.email == $email)' "$SEQUENCE_FILE" >/dev/null 2>&1
    fi
}

# Add account
cmd_add_account() {
    setup_directories
    init_sequence_file

    local current_email current_account_uuid current_org_uuid current_org_name
    IFS=$'\t' read -r current_email current_account_uuid current_org_uuid current_org_name < <(get_current_account_full)

    if [[ -z "$current_email" ]]; then
        echo "Error: No active Claude account found. Please log in first."
        exit 1
    fi

    if account_exists "$current_email" "$current_org_uuid"; then
        local label
        label=$(format_org_label "$current_org_name" "$current_org_uuid" "$current_email")
        echo "Account $current_email ($label) is already managed."
        exit 0
    fi

    local account_num
    account_num=$(get_next_account_number)

    local current_creds current_config
    current_creds=$(read_live_credentials_of "$current_account_uuid" "$current_org_uuid")
    current_config=$(cat "$(get_claude_config_path)")

    if [[ -z "$current_creds" ]]; then
        echo "Error: $current_email 의 유효한 자격증명을 키체인·~/.claude/.credentials.json 어디서도 찾지 못함"
        echo "  → Claude Code 에서 그 계정으로 /login 한 뒤 다시 실행"
        exit 1
    fi

    write_account_credentials "$account_num" "$current_email" "$current_creds"
    write_account_config "$account_num" "$current_email" "$current_config"

    seq_update \
        --arg num "$account_num" \
        --arg email "$current_email" \
        --arg uuid "$current_account_uuid" \
        --arg ou "$current_org_uuid" \
        --arg on "$current_org_name" \
        --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
        .accounts[$num] = {
            email: $email,
            uuid: $uuid,
            organizationUuid: $ou,
            organizationName: $on,
            added: $now
        } |
        .sequence += [$num | tonumber] |
        .activeAccountNumber = ($num | tonumber) |
        .lastUpdated = $now
    '

    local label
    label=$(format_org_label "$current_org_name" "$current_org_uuid" "$current_email")
    echo "Added Account $account_num: $current_email ($label)"
}

# Remove account
cmd_remove_account() {
    if [[ $# -eq 0 ]]; then
        echo "Usage: $0 --remove-account <account_number>"
        exit 1
    fi

    local identifier="$1"
    local account_num

    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        echo "Error: No accounts are managed yet"
        exit 1
    fi

    # Accept account number only. Email is intentionally rejected to avoid
    # ambiguity when the same email exists in multiple organizations.
    if ! [[ "$identifier" =~ ^[0-9]+$ ]]; then
        echo "Error: --remove-account accepts account number only (see --list for numbers)." >&2
        exit 1
    fi
    account_num="$identifier"

    local account_info
    account_info=$(jq -r --arg num "$account_num" '.accounts[$num] // empty' "$SEQUENCE_FILE")

    if [[ -z "$account_info" ]]; then
        echo "Error: Account-$account_num does not exist"
        exit 1
    fi

    local email
    email=$(echo "$account_info" | jq -r '.email')
    
    local active_account
    active_account=$(jq -r '.activeAccountNumber' "$SEQUENCE_FILE")
    
    if [[ "$active_account" == "$account_num" ]]; then
        echo "Warning: Account-$account_num ($email) is currently active"
    fi
    
    echo -n "Are you sure you want to permanently remove Account-$account_num ($email)? [y/N] "
    read -r confirm
    
    if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
        echo "Cancelled"
        exit 0
    fi
    
    # Remove backup files
    local platform
    platform=$(detect_platform)
    case "$platform" in
        macos)
            security delete-generic-password -s "Claude Code-Account-${account_num}-${email}" 2>/dev/null || true
            ;;
    esac
    # 맥에도 키체인을 비춘 파일이 있다 — 남기면 지운 계정의 토큰이 평문으로 남고, 같은 번호·메일로 다시 읽힌다.
    rm -f "${BACKUP_DIR:?}/credentials/.claude-credentials-${account_num}-${email}.json"
    rm -f "$BACKUP_DIR/configs/.claude-config-${account_num}-${email}.json"
    rm -f "$BACKUP_DIR/expiry-notified/account-${account_num}"
    
    # Update sequence.json
    seq_update --arg num "$account_num" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
        del(.accounts[$num]) |
        .sequence = (.sequence | map(select(. != ($num | tonumber)))) |
        .lastUpdated = $now
    '
    
    echo "Account-$account_num ($email) has been removed"
}

# First-run setup workflow
first_run_setup() {
    local current_email
    current_email=$(get_current_account)
    
    if [[ "$current_email" == "none" ]]; then
        echo "No active Claude account found. Please log in first."
        return 1
    fi
    
    echo -n "No managed accounts found. Add current account ($current_email) to managed list? [Y/n] "
    read -r response
    
    if [[ "$response" == "n" || "$response" == "N" ]]; then
        echo "Setup cancelled. You can run '$0 --add-account' later."
        return 1
    fi
    
    cmd_add_account
    return 0
}

# List accounts
cmd_list() {
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        echo "No accounts are managed yet."
        first_run_setup
        exit 0
    fi

    # Lazy-migrate all accounts to fill in org info from their backup configs.
    local all_nums
    all_nums=$(jq -r '.accounts | keys[]' "$SEQUENCE_FILE")
    while read -r n; do
        [[ -n "$n" ]] && ensure_org_info "$n"
    done <<< "$all_nums"

    local current_email current_account_uuid current_org_uuid
    IFS=$'\t' read -r current_email current_account_uuid current_org_uuid _ < <(get_current_account_full)

    # Match on (accountUuid, organizationUuid): Anthropic reuses the same
    # accountUuid across orgs for the same user, so uuid alone is not unique.
    local active_account_num=""
    if [[ -n "$current_account_uuid" && -n "$current_org_uuid" ]]; then
        active_account_num=$(jq -r --arg uuid "$current_account_uuid" --arg ou "$current_org_uuid" \
            '.accounts | to_entries[] | select(.value.uuid == $uuid and (.value.organizationUuid // "") == $ou) | .key' \
            "$SEQUENCE_FILE" 2>/dev/null | head -n1)
    fi
    if [[ -z "$active_account_num" && -n "$current_org_uuid" ]]; then
        active_account_num=$(jq -r --arg uuid "$current_account_uuid" --arg ou "$current_org_uuid" \
            '.accounts | to_entries[] | select((.value.organizationUuid // "") == $ou and ($uuid == "" or (.value.uuid // "") == "")) | .key' \
            "$SEQUENCE_FILE" 2>/dev/null | head -n1)
    fi
    if [[ -z "$active_account_num" && -n "$current_email" ]]; then
        active_account_num=$(jq -r --arg email "$current_email" \
            '.accounts | to_entries[] | select(.value.email == $email) | .key' "$SEQUENCE_FILE" 2>/dev/null | head -n1)
    fi

    # Header: clearly state the current active session up-front.
    if [[ -n "$active_account_num" ]]; then
        local a_entry a_email a_org_uuid a_org_name a_label
        a_entry=$(jq -r --arg num "$active_account_num" '.accounts[$num]' "$SEQUENCE_FILE")
        a_email=$(echo "$a_entry" | jq -r '.email // ""')
        a_org_uuid=$(echo "$a_entry" | jq -r '.organizationUuid // ""')
        a_org_name=$(echo "$a_entry" | jq -r '.organizationName // ""')
        a_label=$(format_org_label "$a_org_name" "$a_org_uuid" "$a_email")
        echo "Current: Account-$active_account_num  $a_email ($a_label)"
    elif [[ -n "$current_email" ]]; then
        echo "Current: (unmanaged live session)  $current_email  org=${current_org_uuid:-?}"
    else
        echo "Current: (no active session)"
    fi
    echo ""

    # 풀마다 지금 쓰는 계정은 Claude Code 가 live 저장소에서 갱신 — 백업 칸 만료 시각은 무의미.
    local in_use
    in_use=$(pool_active_accounts)

    echo "Accounts:"
    local seq_nums
    seq_nums=$(jq -r '.sequence[]' "$SEQUENCE_FILE")
    while read -r num; do
        [[ -z "$num" ]] && continue
        local entry email org_uuid org_name label prefix handicap suffix
        entry=$(jq -r --arg num "$num" '.accounts[$num]' "$SEQUENCE_FILE")
        email=$(echo "$entry" | jq -r '.email // ""')
        org_uuid=$(echo "$entry" | jq -r '.organizationUuid // ""')
        org_name=$(echo "$entry" | jq -r '.organizationName // ""')
        label=$(format_org_label "$org_name" "$org_uuid" "$email")

        if [[ "$num" == "$active_account_num" ]]; then
            prefix="* "
        else
            prefix="  "
        fi

        handicap=$(echo "$entry" | jq -r '.handicap // 0')
        if [[ "$handicap" =~ ^[0-9]+$ ]] && (( handicap > 0 )); then
            suffix=" [handicap: ${handicap}%]"
        else
            suffix=""
        fi

        local cred token
        if [[ "$in_use" == *" $num "* ]]; then
            token="사용 중"
        else
            cred=$(read_account_credentials "$num" "$email")
            if [[ -z "${cred//[[:space:]]/}" ]]; then
                token="백업 없음"
            else
                token=$(token_status_label "$cred")
            fi
        fi

        echo "${prefix}${num}: $email ($label)${suffix}  [$token]"
    done <<< "$seq_nums"
    print_pools_line
}

# Switch to next account
cmd_switch() {
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        echo "Error: No accounts are managed yet"
        exit 1
    fi

    local current_email current_account_uuid current_org_uuid
    IFS=$'\t' read -r current_email current_account_uuid current_org_uuid _ < <(get_current_account_full)

    if [[ -z "$current_email" ]]; then
        echo "Error: No active Claude account found"
        exit 1
    fi

    # Match on (accountUuid, organizationUuid): Anthropic reuses the same
    # accountUuid across orgs for the same user.
    local active_account=""
    if [[ -n "$current_account_uuid" && -n "$current_org_uuid" ]]; then
        active_account=$(jq -r --arg uuid "$current_account_uuid" --arg ou "$current_org_uuid" \
            '.accounts | to_entries[] | select(.value.uuid == $uuid and (.value.organizationUuid // "") == $ou) | .key' \
            "$SEQUENCE_FILE" 2>/dev/null | head -n1)
    fi
    if [[ -z "$active_account" && -n "$current_org_uuid" ]]; then
        active_account=$(jq -r --arg uuid "$current_account_uuid" --arg ou "$current_org_uuid" \
            '.accounts | to_entries[] | select((.value.organizationUuid // "") == $ou and ($uuid == "" or (.value.uuid // "") == "")) | .key' \
            "$SEQUENCE_FILE" 2>/dev/null | head -n1)
    fi

    if [[ -z "$active_account" ]]; then
        echo "Notice: Active account '$current_email' was not managed."
        cmd_add_account
        local account_num
        account_num=$(jq -r '.activeAccountNumber' "$SEQUENCE_FILE")
        echo "It has been automatically added as Account-$account_num."
        echo "Please run './ccswitch.sh --switch' again to switch to the next account."
        exit 0
    fi

    # Keep the pool's active record in sequence.json consistent with reality.
    set_pool_active "$active_account"

    # wait_for_claude_close

    local sequence
    sequence=($(jq -r '.sequence[]' "$SEQUENCE_FILE"))
    
    # Find next account in sequence
    local next_account current_index=0
    for i in "${!sequence[@]}"; do
        if [[ "${sequence[i]}" == "$active_account" ]]; then
            current_index=$i
            break
        fi
    done
    
    local seq_len=${#sequence[@]} step cand cand_email
    next_account=""
    for ((step = 1; step < seq_len; step++)); do
        cand="${sequence[$(((current_index + step) % seq_len))]}"
        cand_email=$(jq -r --arg n "$cand" '.accounts[$n].email // ""' "$SEQUENCE_FILE")
        pool_eligible "$cand" || continue
        if account_has_backup "$cand" "$cand_email"; then
            next_account="$cand"
            break
        fi
        echo "Skipping Account-$cand ($cand_email): no backup credentials or login expired — re-login and run --add-account" >&2
    done
    if [[ -z "$next_account" ]]; then
        echo "Error: 이 풀에서 전환할 수 있는 다른 계정이 없다 (백업이 없거나 다른 풀이 쓰는 중)"
        exit 1
    fi

    perform_switch "$next_account"
}

# Switch to specific account
cmd_switch_to() {
    if [[ $# -eq 0 ]]; then
        echo "Usage: $0 --switch-to <account_number|email>"
        exit 1
    fi
    
    local identifier="$1"
    local target_account
    
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        echo "Error: No accounts are managed yet"
        exit 1
    fi
    
    target_account=$(resolve_account_identifier "$identifier")
    if [[ -z "$target_account" ]]; then
        # Ambiguous case already reported to stderr by resolver.
        if [[ "$identifier" =~ ^[0-9]+$ ]]; then
            echo "Error: Account-$identifier does not exist"
        else
            echo "Error: No account found matching: $identifier" >&2
        fi
        exit 1
    fi

    local account_info
    account_info=$(jq -r --arg num "$target_account" '.accounts[$num] // empty' "$SEQUENCE_FILE")

    if [[ -z "$account_info" ]]; then
        echo "Error: Account-$target_account does not exist"
        exit 1
    fi

    # wait_for_claude_close
    perform_switch "$target_account"
}

# Resolve currently-active account number via (uuid, organizationUuid)
# match, falling back to organizationUuid-only. Empty when unknown.
identify_current_account() {
    local current_email current_account_uuid current_org_uuid
    IFS=$'\t' read -r current_email current_account_uuid current_org_uuid _ < <(get_current_account_full)

    local current_account=""
    if [[ -n "$current_account_uuid" && -n "$current_org_uuid" ]]; then
        current_account=$(jq -r --arg uuid "$current_account_uuid" --arg ou "$current_org_uuid" \
            '.accounts | to_entries[] | select(.value.uuid == $uuid and (.value.organizationUuid // "") == $ou) | .key' \
            "$SEQUENCE_FILE" 2>/dev/null | head -n1)
    fi
    if [[ -z "$current_account" && -n "$current_org_uuid" ]]; then
        current_account=$(jq -r --arg uuid "$current_account_uuid" --arg ou "$current_org_uuid" \
            '.accounts | to_entries[] | select((.value.organizationUuid // "") == $ou and ($uuid == "" or (.value.uuid // "") == "")) | .key' \
            "$SEQUENCE_FILE" 2>/dev/null | head -n1)
    fi
    echo "$current_account"
}

# Lightweight 1-minute tick, meant to be driven by the LaunchAgent.
# Two triggers, cheapest-first so the common case costs one API call:
#   1) EMERGENCY: fetch ONLY the current account. If it's saturated
#      (5h>=100 or 7d>=100), switch away immediately — hysteresis is
#      forced off because staying on a 100% account is never right.
#   2) HOURLY: once an hour, on this machine's sweep minute (see
#      sweep_minute), run the normal switch-lowest, which sweeps every
#      account. This preserves the old once-an-hour cadence.
# Every other minute does nothing and prints nothing, so cron.log stays
# quiet and we make at most one usage-API call per minute (the active
# account), well under any rate limit.
# 매시 전체 조회(sweep)를 돌릴 «분»(0-59).
# 예전엔 모든 PC 가 :00 에 돌려, 같은 공인 IP·같은 계정으로 조회(PC 당 계정 수만큼)가
# 한꺼번에 몰렸다(429). 호스트 이름 해시로 PC 마다 다른 분에 흩는다.
# CCSWITCH_SWEEP_MINUTE 로 고정할 수 있다.
sweep_minute() {
    local m="${CCSWITCH_SWEEP_MINUTE:-}"
    if [[ -z "$m" ]]; then
        m=$( (hostname -s 2>/dev/null || hostname) | cksum | cut -d' ' -f1 )
    elif [[ ! "$m" =~ ^[0-9]+$ ]] || (( 10#$m > 59 )); then
        echo "Error: CCSWITCH_SWEEP_MINUTE must be 0-59 (got '$m')" >&2
        return 1
    fi
    echo $(( 10#$m % 60 ))
}

# ── 한도 창 풀기(unstick) ──────────────────────────────────────────────────────
# 계정을 옮겨도, 이미 한도 벽에 닿은 Claude Code 칸은 「Stop and wait / Wait here /
# Switch to usage credits」 고르기 창에서 누가 누를 때까지 멈춰 있다(2026-12-11 m6: 세션 7개).
# 켠 맥(touch $BACKUP_DIR/unstick-on)에서는 tick 이 매분 tmux 칸을 보고, 그 창이 맨 아래에
# 떠 있으면 1번(Stop)만 눌러 닫고, 입력창이 비어 있으면 「이어 가기」 한 줄을 넣는다.
# 🔴 3번(usage credits, 돈이 듦)은 절대 고르지 않는다 — 누르기 직전에 1번 줄이 「Stop and wait」
#    인지 다시 보고 아니면 손대지 않는다.
# 같은 칸이 UNSTICK_REPEAT_SECONDS 안에 또 막히면, 사용량 API 는 아직 여유라고 해도 지금 계정이
# 실제로 막힌 것으로 보고 그 계정의 사용률 이상인 계정을 빼고 다시 고른다(기본 풀만 — 칸이 어느
# 풀인지 모른다).
readonly UNSTICK_FLAG="$BACKUP_DIR/unstick-on"
readonly UNSTICK_STATE="$BACKUP_DIR/unstick-state"
readonly UNSTICK_REPEAT_SECONDS=300
readonly UNSTICK_BLIND_SECONDS=180
# 넣는 글에는 숫자를 쓰지 않는다 — 넣는 순간 확인 창이 떠 있으면 숫자 글쇠가 「1. Yes」 를 고를 수 있다.
readonly UNSTICK_NUDGE='[ccswitch 자동] 한도 창이 떠서 쓸 수 있는 계정으로 옮기고 Stop 으로 닫았습니다. 한도는 신경 쓰지 말고 멈춘 일을 이어 가 주십시오. 예약은 CronList 로 확인하고, 끊긴 감시나 실패한 서브에이전트가 있으면 다시 걸어 주십시오.'

# 2026-12-28: 고르기 창 대신 입력창 아래에 「⚠ Usage limit reached · … resets 9:10am」 띠만 뜨는 판이 있다. 계정을 옮긴
# 뒤에도 세션 15개가 그 시각까지 멈춰 있었다. 띠만 뜬 칸에는 누를 것이 없으니 「이어 가기」 한 줄만 넣는다.
readonly UNSTICK_BAND_NUDGE='[ccswitch 자동] 한도 띠가 떠서 쓸 수 있는 계정으로 옮겼습니다. 띠에 적힌 시각은 옛 계정 것이니 기다리지 말고 멈춘 일을 지금 이어 가 주십시오. 예약은 CronList 로 확인하고, 끊긴 감시나 실패한 서브에이전트가 있으면 다시 걸어 주십시오.'
readonly UNSTICK_BAND_REPEAT_SECONDS=7200   # 같은 칸·같은 계정에는 이 안에 다시 넣지 않는다
readonly UNSTICK_BAND_FRESH_SECONDS=900     # 지금 계정 사용률을 이보다 오래 못 봤으면 넣지 않는다

unstick_tmux() {
    local t
    for t in "$(command -v tmux 2>/dev/null || true)" "/etc/profiles/per-user/$USER/bin/tmux" \
        /run/current-system/sw/bin/tmux /opt/homebrew/bin/tmux /usr/local/bin/tmux; do
        [[ -n "$t" && -x "$t" ]] && { echo "$t"; return 0; }
    done
    return 1
}

# 칸 화면(보이는 부분)의 맨 아래가 한도 고르기 창인가 — 스크롤에 남은 옛 글은 치지 않는다.
unstick_is_dialog() {
    local tail_lines
    tail_lines=$(printf '%s\n' "$1" | /usr/bin/grep -v '^[[:space:]]*$' | tail -8)
    # 마지막 줄은 판마다 대소문자가 다르다(2.1.355 부터 「enter to confirm · esc to cancel」 — 대문자만
    # 찾던 때는 켜 두어도 한 칸도 못 풀었다, 2026-12-22 실제 창으로 확인).
    /usr/bin/grep -qi 'enter to confirm' <<<"$(tail -1 <<<"$tail_lines")" || return 1
    /usr/bin/grep -qE '^[[:space:]]*(❯[[:space:]]*)?1\. Stop and wait for limit to reset' <<<"$tail_lines" || return 1
    /usr/bin/grep -q 'usage credits' <<<"$tail_lines"
}

# 봐도 되는 칸인가(순수함수: 도는 프로그램 이름, 세션·창 이름과 폴더). 이 맥에서 도는 claude 만 본다 — ssh 로 남의
# 화면을 비추는 칸은 빼고, 이름이나 폴더에 private 이 들었으면 화면도 읽지 않는다.
unstick_pane_ok() {
    [[ "$1" =~ ^(claude|node|[0-9]+\.[0-9]+\.[0-9]+)$ ]] || return 1
    [[ "$2" != *[Pp][Rr][Ii][Vv][Aa][Tt][Ee]* ]]
}

# 화면 글자만 보고 「한도로 멈춘 칸」 인지 가린다(순수함수). 맨 아래 ❯ 가 입력창이고(고르기·확인 창이 아님), 도는
# 표시(「… (3s」·「esc to interrupt」)가 없고, 아래 셋 가운데 하나여야 한다.
#  - 입력창 아래에 띠가 있다
#  - 마지막 글이 「Automatic continue stopped · your login changed …」 다. 계정을 옮기면 기다리던 칸의 띠가 이 글로
#    바뀐다 — 띠만 찾던 때는 먼저 바뀐 칸을 놓쳤다(2027-01-02)
#  - 마지막 글이 「You've hit your … limit …/usage-credits to finish what you're working on.」 이다(띠가 안 뜨는 칸)
# 마지막 글인지는 입력창 바로 위에서 오른쪽 끝에 붙는 알림과 「Background command …」 같은 한 줄을 건너뛰고 본다.
unstick_is_band() {
    printf '%s\n' "$1" | /usr/bin/awk '
        /[^[:space:]]/ { line[++n] = $0 }
        END {
            for (i = n; i > 0 && !box; i--) if (line[i] ~ /^❯/) box = i
            if (!box || line[box] ~ /^❯[^0-9A-Za-z]*[0-9]+\./) exit 1
            for (i = box + 1; i <= n; i++) {
                if (line[i] ~ /^[[:space:]]*────/) rule = 1
                else if (rule && line[i] ~ /^[^0-9A-Za-z]*(Usage limit reached ·|Continuing automatically at [0-9])/) band = 1
            }
            if (!band && line[box - 1] ~ /^[[:space:]]*───/) {
                for (i = box - 2; i > 0; i--)
                    if (line[i] !~ /^                    / && line[i] !~ /^[^[:space:]0-9A-Za-z]+ (Background command|Running scheduled task) /) break
                for (k = (i > 3 ? i - 3 : 1); k <= i; k++) {
                    if (line[k] ~ /^[^[:space:]0-9A-Za-z]+ Automatic continue stopped/ || line[k] ~ /^ *⎿ +You[^ ]*ve hit your /) last = ""
                    t = line[k]; gsub(/[[:space:]]+/, " ", t); last = last " " t
                }
                if (last ~ /^ [^ ]+ Automatic continue stopped · your login changed.* send a prompt to continue ?$/) band = 1
                if (last ~ /^ +⎿ You[^ ]*ve hit your [^.]*limit .*\/usage-credits to finish what you[^ ]* working on\. ?$/) band = 1
            }
            for (i = (box > 14 ? box - 14 : 1); i <= n; i++)
                if (line[i] ~ /^[^[:space:]0-9A-Za-z]+ .*… \([0-9]+[hms]/ || line[i] ~ /esc to interrupt/) exit 1
            exit !band
        }'
}

# 지금 계정에 이어 갈 여유가 있나. 모르거나 오래 못 봤으면 없는 것으로 본다(넣어도 바로 또 멈춘다).
unstick_has_room() {
    local cur="$1" c5='' c7=''
    [[ -n "$cur" && -f "$USAGE_CACHE_DIR/account-$cur" ]] || return 1
    (( $(usage_cache_age "$cur") < UNSTICK_BAND_FRESH_SECONDS )) || return 1
    read -r c5 c7 _ < "$USAGE_CACHE_DIR/account-$cur" || true
    [[ "$c7" =~ ^[0-9]+$ ]] || return 1
    [[ "$c5" =~ ^[0-9]+$ ]] || c5=0   # 5h 창이 아직 안 열린 계정
    (( c5 < 95 && c7 < 99 ))
}

# 한도 고르기 창이 떠 있는 칸들과, 띠가 보이는 칸들(「band:%번호」 — unstick_is_band 가 다시 가린다). 모든 칸의 화면을 tmux 한 번으로 받아 awk 하나로 추린다 — 매분 도는데
# 칸마다 tmux·grep 을 따로 띄우면 칸 40개에 프로세스가 수백 개라 바쁜 맥을 더 막는다(2026-12-22).
# 여기서는 후보만 고르고, 누르기 직전에 unstick_is_dialog 가 다시 본다.
# tmux 가 10초 안에 답하지 않으면 이번 분은 넘어간다.
unstick_find() {
    local tm="$1" p cmd names args=()
    while read -r p cmd names; do
        unstick_pane_ok "$cmd" "$names" || continue
        # 번호를 글로 넣으면 display-message 가 「%12」 를 시각 서식으로 읽어 % 를 지운다.
        args+=(display-message -p -t "$p" '@@unstick-pane #{pane_id}' \; capture-pane -p -t "$p" \;)
    # 칸 사이는 빈칸으로 나눈다. launchd 에는 LANG 이 없어 tmux 가 탭을 _ 로 바꾼다(한 칸도 못 읽게 된다).
    done < <(perl -e 'alarm 10; exec @ARGV' "$tm" list-panes -a \
        -F '#{pane_id} #{pane_current_command} #{session_name} #{window_name} #{pane_current_path}' 2>/dev/null)
    (( ${#args[@]} > 0 )) || return 0
    perl -e 'alarm 10; exec @ARGV' "$tm" "${args[@]}" 2>/dev/null | /usr/bin/awk '
        function flush(  i, stop, credits, band) {
            if (pane != "" && n > 0 && tolower(line[n]) ~ /enter to confirm/) {
                for (i = n; i > n - 8 && i > 0; i--) {
                    if (line[i] ~ /^[^0-9A-Za-z]*1\. Stop and wait for limit to reset/) stop = 1
                    if (line[i] ~ /usage credits/) credits = 1
                }
                if (stop && credits) print pane
            } else if (pane != "") {
                for (i = n; i > n - 14 && i > 0; i--) if (line[i] ~ /^[^0-9A-Za-z]*(Usage limit reached|Continuing automatically at|Automatic continue stopped|You[^ ]*ve hit your )/) band = 1
                if (band) print "band:" pane
            }
            n = 0
        }
        /^@@unstick-pane %[0-9]+$/ { flush(); pane = $2; next }
        /[^[:space:]]/ { line[++n] = $0 }
        END { flush() }'
}

# 화면(색 표시까지 든 것)과 우리 글들 → 입력창에 든 것(순수함수): empty | ours | draft | none(입력창이 안 보이거나 고르는 창).
# 흐린 추천 문구는 빼고 본다. 낮은 칸에서는 긴 글이 접혀 위 줄에 「↑ 1 more」 가 붙고 ❯ 가 든 첫 줄이 사라진다 — ❯ 만
# 찾던 때는 넣은 글을 못 알아봐 Enter 를 누르지 않았다(2027-01-02, 높이 10~11줄). 그때는 보이는 글이 우리 글의 끝과 같은지 본다.
unstick_box() {
    printf '%s\n' "$1" | /usr/bin/perl -CSA -Mutf8 -e '
        my @ours = map { (my $t = $_) =~ s/\s+//g; $t } @ARGV; @ARGV = ();
        my @l = map { chomp; s/\e\[2m.*?(?:\e\[(?:0|22)m|$)//g; s/\e\[[0-9;:]*m//g; s/\x{a0}/ /g; $_ } <STDIN>;
        my $i = $#l;
        $i-- while $i >= 0 && $l[$i] !~ /❯/ && $l[$i] !~ /^\s*───.*↑ \d+ more/;
        if ($i < 0) { print "none"; exit }
        if ($l[$i] !~ /❯/) {
            my $t = "";
            for (@l[$i + 1 .. $#l]) { last if /^\s*───/; $t .= $_ }
            $t =~ s/\s+//g;
            print((grep { length($t) >= 20 && length($t) <= length($_) && substr($_, -length($t)) eq $t } @ours) ? "ours" : "draft");
            exit;
        }
        (my $t = $l[$i]) =~ s/^.*?❯\s*//; $t =~ s/\s+$//;
        if ($t =~ /^\d+\. /) { print "none"; exit }
        $t =~ s/\s+//g;
        print $t eq "" ? "empty" : (grep { length($t) >= 12 && index($_, $t) == 0 } @ours) ? "ours" : "draft";
    ' "$UNSTICK_NUDGE" "$UNSTICK_BAND_NUDGE"
}
unstick_box_of() { unstick_box "$("$1" capture-pane -p -e -t "$2" 2>/dev/null)"; }

# 넣은 글을 보낸다. Enter 는 입력창에 우리 글이 보일 때만 누른다 — 그 사이 확인 창이 뜨면 누르지 않는다. 맥이 바쁘면
# 글이 늦게 보이거나 Enter 를 놓쳐 글만 남으므로 몇 번 다시 본다. 끝까지 비지 않은 칸은 UNSTICK_LEFT 에 남긴다 —
# 깨우지 못한 것을 깨웠다고 적지 않는다.
unstick_enter() {
    local tm="$1" sent="$2" p try
    UNSTICK_LEFT=' '
    [[ -n "$sent" ]] || return 0
    for try in 1 2 3 4 5; do
        sleep 1
        for p in $sent; do
            [[ "$(unstick_box_of "$tm" "$p")" == ours ]] || continue
            "$tm" send-keys -t "$p" Enter
        done
    done
    sleep 1
    for p in $sent; do
        [[ "$(unstick_box_of "$tm" "$p")" == empty ]] || UNSTICK_LEFT+="$p "
    done
}

# 칸 하나의 결과를 적는다: 칸, 이름, 무엇이었나, 보낸 뒤에 적을 말.
unstick_report() {
    local how="$4"
    [[ "$UNSTICK_LEFT" == *" $1 "* ]] && how='typed the nudge but it was NOT sent (still in the input box, or another window opened).'
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] Unstick: $1 ($2) $3; $how"
}
unstick_title() { "$1" display -p -t "$2" '#{pane_title}' 2>/dev/null | sed 's/^[^[:alnum:]]* //'; }

# 띠만 뜬 칸에 「이어 가기」를 한 번 넣는다. 지금 계정이 찼으면 두고, 옮겨진 뒤 다음 분에 넣는다.
unstick_bands() {
    local tm="$1" bands="$2" now="$3" cur p screen sent=''
    cur=$(POOL=default identify_current_account 2>/dev/null || true)
    unstick_has_room "$cur" || return 0
    touch "$UNSTICK_STATE"
    for p in $bands; do
        p=${p#band:}
        /usr/bin/awk -v p="$p" -v a="band-$cur" -v t="$(( now - UNSTICK_BAND_REPEAT_SECONDS ))" \
            '$1==p && $3==a && $2>t{f=1} END{exit !f}' "$UNSTICK_STATE" && continue
        screen=$("$tm" capture-pane -p -t "$p" 2>/dev/null) || continue
        unstick_is_band "$screen" || continue
        [[ "$(unstick_box_of "$tm" "$p")" == empty ]] || continue   # 쓰던 글이 있으면 두고, 다음 분에 다시 본다
        echo "$p $now band-$cur" >> "$UNSTICK_STATE"
        "$tm" send-keys -t "$p" -l "$UNSTICK_BAND_NUDGE"
        sent+=" $p"
    done
    unstick_enter "$tm" "$sent"
    for p in $sent; do
        unstick_report "$p" "$(unstick_title "$tm" "$p")" 'halted on the limit banner' "nudged it to continue on Account-$cur."
    done
}

cmd_unstick() {
    local tm p screen title now hits bands forced=0 sent=''
    tm=$(unstick_tmux) || return 0
    now=$(date +%s)
    hits=$(unstick_find "$tm" || true)
    bands=$(/usr/bin/grep '^band:' <<<"$hits" || true)
    hits=$(/usr/bin/grep -v '^band:' <<<"$hits" || true)
    [[ -z "$bands" ]] || unstick_bands "$tm" "$bands" "$now"
    [[ -n "$hits" ]] || return 0

    # 같은 칸이 방금 풀었는데 또 막혔으면 지금 계정이 실제로 막힌 것 — 그 계정 사용률 이상을 빼고 다시 고른다.
    # 지금 계정을 UNSTICK_BLIND_SECONDS 넘게 못 봤을(429) 때도 그렇게 본다 — 찼는지 모르는 채 창만 닫으면 바로 또 막힌다.
    # (방금 옮겨 왔으면 옮길 때 조회해서 캐시가 새것이라 여기 걸리지 않는다.)
    touch "$UNSTICK_STATE"
    local cur blind=0
    cur=$(POOL=default identify_current_account 2>/dev/null || true)
    [[ -n "$cur" ]] && (( $(usage_cache_age "$cur") >= UNSTICK_BLIND_SECONDS )) && blind=1
    for p in $hits; do
        local last
        last=$(/usr/bin/awk -v p="$p" '$1==p && $3==""{print $2}' "$UNSTICK_STATE" | tail -1)
        [[ "$last" =~ ^[0-9]+$ ]] || last=0
        if (( blind == 1 || now - last < UNSTICK_REPEAT_SECONDS )) && (( forced == 0 )); then
            local cache c5 c7
            cache="$USAGE_CACHE_DIR/account-$cur"
            c5=0 c7=0
            [[ -n "$cur" && -f "$cache" ]] && { read -r c5 c7 _ < "$cache" || true; }
            [[ "$c5" =~ ^[0-9]+$ ]] || c5=0
            [[ "$c7" =~ ^[0-9]+$ ]] || c7=0
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] Unstick: $p $( (( now - last < UNSTICK_REPEAT_SECONDS )) && echo "blocked again within ${UNSTICK_REPEAT_SECONDS}s" || echo "blocked while Account-$cur has not been readable for a while") — treating Account-$cur (5h ${c5}% / 7d ${c7}%) as blocked and re-picking."
            CCSWITCH_EMERGENCY_FIVE=$(( c5 > 0 ? c5 : 100 )) CCSWITCH_EMERGENCY_SEVEN=$(( c7 > 0 ? c7 : 100 )) \
                CCSWITCH_HYSTERESIS_DELTA=0 POOL=default "$BASH" "$(cron_script_path)" --switch-lowest 2>&1 \
                | /usr/bin/grep -E '^(Decision|Switched|Note)' || true
            forced=1
        fi
    done

    for p in $hits; do
        screen=$("$tm" capture-pane -p -t "$p" 2>/dev/null) || continue
        unstick_is_dialog "$screen" || continue   # 그새 누가 닫았다
        title=$(unstick_title "$tm" "$p")
        "$tm" send-keys -t "$p" 1
        sleep 2
        screen=$("$tm" capture-pane -p -t "$p" 2>/dev/null) || continue
        if unstick_is_dialog "$screen"; then
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] Unstick: $p ($title) dialog still open after pressing 1 — leaving it."
            continue
        fi
        echo "$p $now" >> "$UNSTICK_STATE"
        if [[ "$(unstick_box_of "$tm" "$p")" != empty ]]; then
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] Unstick: $p ($title) closed limit dialog (Stop); input has a draft, so no nudge."
        else
            "$tm" send-keys -t "$p" -l "$UNSTICK_NUDGE"
            sent+=" $p"
        fi
    done
    unstick_enter "$tm" "$sent"
    for p in $sent; do
        unstick_report "$p" "$(unstick_title "$tm" "$p")" 'closed limit dialog (Stop)' 'nudged it to continue.'
    done
    # 상태 파일은 최근 것만 둔다.
    /usr/bin/awk -v now="$now" -v keep="$UNSTICK_REPEAT_SECONDS" -v band="$UNSTICK_BAND_REPEAT_SECONDS" \
        'now-$2 < ($3 == "" ? keep*4 : band)' "$UNSTICK_STATE" > "$UNSTICK_STATE.tmp" 2>/dev/null \
        && mv "$UNSTICK_STATE.tmp" "$UNSTICK_STATE"
}

# 자동 갱신 대상: access token 이 5분 안에 만료(또는 이미 만료)되고 refresh token 은
# 살아 있는, 어느 풀도 쓰지 않는 계정 번호. refresh 가 죽은 계정은 doctor 로 살릴 수
# 없으므로 빼야 매시 헛도는 호출이 안 생김 — 만료 시각이 지났거나, 갱신이 거절돼
# refresh-dead 기록(refresh_revoked)이 남은 토큰. refreshTokenExpiresAt 이 없는 옛 자격증명은 시도.
auto_refresh_targets() {
    local active n email cred access_ms refresh_ms now_ms
    active=$(pool_active_accounts)
    # 지금 쓰는 계정을 모르면 건드리지 않음 — cmd_refresh 와 같은 규칙.
    [[ "$active" == " " ]] && return 0
    now_ms=$(( $(date +%s) * 1000 ))
    for n in $(jq -r '.accounts | keys | map(tonumber) | sort | .[]' "$SEQUENCE_FILE"); do
        [[ "$active" == *" $n "* ]] && continue
        email=$(jq -r --arg n "$n" '.accounts[$n].email // ""' "$SEQUENCE_FILE")
        [[ -n "$email" ]] || continue
        cred=$(read_account_credentials "$n" "$email")
        [[ -n "${cred//[[:space:]]/}" ]] || continue
        access_ms=$(creds_expires_at "$cred")
        (( access_ms > now_ms + 300000 )) && continue
        refresh_ms=$(creds_refresh_expires_at "$cred")
        (( refresh_ms > 0 && refresh_ms <= now_ms )) && continue
        refresh_revoked "$cred" && continue
        echo "$n"
    done
}

# 모든 풀을 차례로 한 번씩 tick 한다(풀마다 서브셸 — POOL 과 exit 이 서로 새지 않게).
# sweep 1분 전 tick 은 풀 루프(긴급 판정)를 마친 뒤 만료된 백업 토큰을 갱신 — 긴급 판정을
# 늦추지 않으면서 다음 분 sweep 이 캐시 추정치 대신 실측으로 고르게.
# 시간은 AUTO_REFRESH_BUDGET 으로 제한(넘기면 sweep 분 tick 이 건너뛰어짐).
# CCSWITCH_AUTO_REFRESH=0 이면 끔.
# 매시 <분> 에 한 번 할 일을 지금 할 때인가. 할 때면 한 것으로 적는다. 그 분을 놓쳤으면 10분 안에 메운다 — tick 이 60초를
# 넘기면 launchd 가 다음 분을 건너뛰어, 정기 점검이 통째로 빠졌다(2026-12-22 m1: 48시간 가운데 열 번).
hourly_due() { # <이름> <분>
    local f="$BACKUP_DIR/hourly-$1" now late slot last=0
    now=$(date +%s)
    late=$(( (10#$(fmt_epoch "$now" '+%M') - $2 + 60) % 60 ))   # now 와 같은 순간의 분으로 — 따로 물으면 분이 바뀔 수 있다
    slot=$(( now - now % 60 - late * 60 ))   # 이번에 할 차례였던 분의 시작
    [[ -f "$f" ]] && { read -r last < "$f" || true; }
    [[ "$last" =~ ^[0-9]+$ ]] || last=0
    # 처음(기록 없음)에는 그 분에만 하고, 아니면 지금부터 센다 — 적어 두지 않으면 그 분을 늘 놓치는 맥에서는 영영 시작하지 않는다.
    if (( last == 0 && late != 0 )); then echo "$now" > "$f"; return 1; fi
    (( last < slot && late < 10 )) || return 1
    echo "$now" > "$f"
}

cmd_tick() {
    [[ -f "$SEQUENCE_FILE" ]] || return 0
    local p targets refresh_now=0 began=$SECONDS left
    if [[ "${CCSWITCH_AUTO_REFRESH:-1}" != 0 ]] && hourly_due refresh $(( ($(sweep_minute) + 59) % 60 )); then
        refresh_now=1
    fi
    SWEEP_DUE=0
    if hourly_due sweep "$(sweep_minute)"; then SWEEP_DUE=1; fi
    for p in $(pool_names); do
        # Windows: 지금 계정 토큰을 매분 백업 칸에 옮긴다. 정기 sweep(한 시간)에서만 하면 그 사이
        # Claude Code 가 회전한 refresh token 이 /login 등으로 live 에서 사라질 때 백업 칸에는 이미
        # 무효가 된 옛 토큰만 남는다(2026-12-03: 1·2번이 만료일 전에 「could not be refreshed」).
        # 주인 확인(creds_owner)은 토큰 해시로 캐시돼 토큰이 바뀔 때만 API 를 부른다.
        if is_windows; then ( POOL="$p"; cmd_sync_current ) >/dev/null 2>&1 || true; fi
        ( POOL="$p"; cmd_tick_pool ) || true
    done
    # 풀이 옮긴 뒤에 한도 창에 멈춘 칸을 푼다(켠 맥만).
    [[ -f "$UNSTICK_FLAG" ]] && { ( cmd_unstick ) || true; }
    if (( refresh_now )); then
        targets=$(auto_refresh_targets)
        if [[ -n "$targets" ]]; then
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] Auto-refresh: Account $(echo $targets | tr ' ' ',')"
            # cmd_refresh 의 exit·trap EXIT 가 tick 을 끝내지 않게 서브셸로.
            ( REFRESH_DEADLINE=$(( $(date +%s) + AUTO_REFRESH_BUDGET )); cmd_refresh $targets ) || true
        fi
    fi
    # 텔레그램 다시 로그인(hub 맥만): 정기 분에 모든 맥의 만료 임박 로그인 링크를 보내고, 매분 답장을 읽는다.
    # 다른 맥은 hub 가 ssh 로 부른다 — 봇·설정·tick 이 없어도 된다.
    if tg_is_hub; then
        if (( SWEEP_DUE )); then relogin_tg_scan || true; fi
        reset_claims_forward "$(tg_name)" || true
        # 35초 기다린다 — tick(매분) 안에서 답장을 거의 바로 받게(20초일 땐 결과가 최대 40초 늦어
        # 「응답이 없다」로 보였다, 2026-11-30). tick 이 60초를 넘기면 launchd 가 한 번 건너뛴다.
        # curl 이 40초에 끊으므로(tg_api) 그보다 짧게 — 같으면 답장 없는 분마다 「timed out」이 찍힌다.
        # 앞에서 오래 걸렸으면(자동 갱신·정기 점검) 그만큼 짧게 기다려 다음 분을 건너뛰지 않게 한다.
        left=$(( 52 - (SECONDS - began) ))
        (( left <= 35 )) || left=35
        (( left >= 1 )) || left=1
        relogin_tg_poll "$left" || true
    fi
    # Windows: 쉬는 계정의 만료된 토큰을 30분마다 갱신한다(맥에서 따로 돌리는 --refresh 와 같은 일).
    # 별도 예약 작업이 아니라 tick 안에서 부른다 — 작업 스케줄러가 tick 을 겹쳐 돌리지 않으므로
    # 갱신(토큰 회전)과 전환이 같은 계정을 동시에 건드리지 않는다. sweep 분에서 15분 비켜 돈다.
    if is_windows && (( ( 10#$(date +%M) - $(sweep_minute) + 75 ) % 30 == 0 )); then
        local out
        out=$( ( cmd_refresh ) 2>&1 ) || true
        if [[ "$out" == *"✅"* || "$out" == *"❌"* ]]; then
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] --refresh:"
            echo "$out" | grep -E "✅|❌"
        fi
    fi
}

# 긴급 전환 보류 표식(풀마다): "<계정> <epoch>". 긴급 조회 뒤에도 그 계정에 머물렀을
# 때(옮길 곳 없음) 남긴다.
emergency_hold_file() {
    echo "$BACKUP_DIR/emergency-hold-${POOL:-default}"
}

# 계정 N 이 긴급 전환 보류 중인가 — 같은 계정이고 EMERGENCY_HOLD_SECONDS 안.
emergency_on_hold() {
    local f acct at
    f=$(emergency_hold_file)
    [[ -f "$f" ]] || return 1
    read -r acct at < "$f" || return 1
    [[ "$acct" == "$1" && "$at" =~ ^[0-9]+$ ]] || return 1
    (( $(date +%s) - at < EMERGENCY_HOLD_SECONDS ))
}

# 키체인을 쓰는 맥에 <풀 폴더>/.credentials.json 이 남아 있으면 알린다(파일이 바뀔 때마다 한 번). 이 파일이
# 있으면 떠 있는 Claude Code 는 변경 감지를 이 파일의 수정 시각으로 해서, 키체인만 바꾸는 전환을 못 따라온다 —
# 옛 계정으로 계속 돌다 한도에 멈춘다(2026-08 m1, 2026-10-29 m5). 키체인이 잠긴 세션이 쓰는 중일 수 있어
# 지우지는 않고 알리기만 한다(cron.log 와 --show-usage). 키체인에 항목이 없으면 그 파일이 진짜 로그인이라 말하지 않는다.
leftover_credentials_file() {
    local f
    f="$(pool_dir)/.credentials.json"
    [[ -f "$f" && "$(detect_platform)" == "macos" && -n "$(read_live_store keychain)" ]] || return 1
    echo "$f"
}

warn_leftover_credentials_file() {
    local f marker stamp
    f=$(leftover_credentials_file) || return 0
    marker="$BACKUP_DIR/credentials-file-warned-${POOL:-default}"
    stamp=$(/usr/bin/stat -f %m "$f" 2>/dev/null || echo 0)
    [[ -f "$marker" && "$(cat "$marker" 2>/dev/null)" == "$stamp" ]] && return 0
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] Leftover $f — running Claude Code sessions will not follow account switches while it exists. If no ssh-side (locked keychain) session uses it: mv '$f' '$f.bak'"
    echo "$stamp" > "$marker"
}

# 지금 계정 말고 Fable 이 남은 쓸 만한 계정이 있나(캐시만 본다).
fable_elsewhere() {
    local n five seven reset fable hc now
    now=$(date +%s)
    for n in $(pool_accounts); do
        [[ "$n" != "$1" ]] && pool_eligible "$n" && [[ -f "$USAGE_CACHE_DIR/account-$n" ]] && account_has_backup "$n" "$(jq -r --arg n "$n" '.accounts[$n].email' "$SEQUENCE_FILE")" || continue
        read -r five seven _ reset _ _ fable _ < "$USAGE_CACHE_DIR/account-$n" || true
        [[ "$reset" =~ ^[0-9]+$ ]] && (( reset > 0 && reset <= now )) && return 0
        hc=$(jq -r --arg n "$n" '.accounts[$n].handicap // 0' "$SEQUENCE_FILE")
        [[ "$fable" =~ ^[0-9]+$ ]] && (( fable < FABLE_FULL )) || continue
        is_saturated "$five" "$seven" || over_handicap_cap "$five" "$seven" "$hc" || return 0
    done
    return 1
}

# 지금 계정을 낮춘 handicap 으로 원래 상한 위에서 쓰고 있는데 값이 오래됐나. 그렇다면 이 리셋에는 더 낮추지 않게 적는다.
handicap_release_blind() {
    local five="" seven="" reset="" hc
    [[ -f "$USAGE_CACHE_DIR/account-$1" ]] && { read -r five seven _ reset _ < "$USAGE_CACHE_DIR/account-$1" || true; }
    hc=$(get_account_handicap "$1")
    handicap_release_keep "$1" "$hc" "$reset" >/dev/null && over_handicap_cap "$five" "$seven" "$hc" || return 1
    (( $(usage_cache_age "$1") > HANDICAP_RELEASE_FRESH )) || return 1
    set_handicap_release_mark "$1" "$reset" "done"
}

# 원래 handicap 때문에 못 쓰던 계정이 리셋 직전이라 풀렸으면 정기 점검(한 시간에 한 번)을 기다리지 않고 다시 고른다.
# 어디로 갈지는 picker 가 정한다. 조회가 막히는 등으로 못 옮기면 5분 간격으로 세 번까지만 — 매번 모든 계정을 조회한다.
handicap_release_return() { # <지금 계정>
    local n email five seven reset hc keep tries
    for n in $(pool_accounts); do
        [[ "$n" != "$1" ]] && pool_eligible "$n" && [[ -f "$USAGE_CACHE_DIR/account-$n" ]] || continue
        five="" seven="" reset=""
        read -r five seven _ reset _ < "$USAGE_CACHE_DIR/account-$n" || true
        hc=$(get_account_handicap "$n")
        keep=$(handicap_release_keep "$n" "$hc" "$reset") || continue
        over_handicap_cap "$five" "$seven" "$hc" && ! over_handicap_cap "$five" "$seven" "$keep" || continue
        tries=$(handicap_release_mark "$n" "$reset"); [[ "$tries" =~ ^[0-9]+$ ]] || tries=0
        (( tries < 3 )) || continue
        (( tries == 0 || $(date +%s) - $(file_mtime "$HANDICAP_RELEASE_DIR/account-$n") >= 300 )) || continue
        # 캐시는 한 시간 묵었을 수 있다 — 지금 값을 보고도 쓸 수 있을 때만.
        email=$(jq -r --arg n "$n" '.accounts[$n].email // ""' "$SEQUENCE_FILE")
        read -r five seven _ reset _ < <(fetch_account_utilization "$n" "$email" 2>/dev/null) || continue
        ! over_handicap_cap "$five" "$seven" "$keep" || continue
        set_handicap_release_mark "$n" "$reset" "$(( tries + 1 ))"
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Handicap release: Account-$n resets in $(( (reset - $(date +%s)) / 60 ))m at 7d=${seven}% — handicap ${hc} counts as ${keep} until then; picking again."
        CCSWITCH_HYSTERESIS_DELTA=0 cmd_switch_lowest
        return 0
    done
    return 1
}

cmd_tick_pool() {
    [[ -f "$SEQUENCE_FILE" ]] || return 0
    warn_leftover_credentials_file || true

    local minute current email util five seven
    minute=$(date +%M)
    current=$(identify_current_account)

    # 이 풀의 로그인이 죽었으면(refresh 만료 — 로그인 28일 뒤로 고정, 써도 늘지 않는다) 바로
    # 옮긴다. 세션이 전부 「Login expired」로 멈춰 있는데, 아래 사용량 조회는 토큰이 죽어 조용히
    # 실패할 뿐이라 아무도 몰랐다(2026-11-22 m1: 3번이 05시께 죽은 채 06:45 /login 까지 그대로).
    if [[ -n "$current" ]] && live_login_expired && ! emergency_on_hold "$current"; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Login expired: Account-$current (this pool's login, refresh token) — switching now."
        CCSWITCH_HYSTERESIS_DELTA=0 cmd_switch_lowest
        if [[ "$(identify_current_account)" == "$current" ]]; then
            echo "$current $(date +%s)" > "$(emergency_hold_file)"
        fi
        return 0
    fi

    # Emergency saturation check: current account only (1 API call).
    if [[ -n "$current" ]]; then
        email=$(jq -r --arg n "$current" '.accounts[$n].email // ""' "$SEQUENCE_FILE")
        # 지금 계정의 토큰은 Claude Code 가 live 저장소에서 갱신하고, 이 조회가 읽는 백업 칸은
        # 옛 토큰으로 남는다. 그 토큰이 만료되면 조회가 매분 조용히 실패해 포화를 못 본다
        # (2026-12-11 m6: 11:38 에 access 가 몇 분 남은 7번으로 옮긴 뒤 11:43~12:37 동안 못 봐서
        # 12:23 부터 세션 7개가 주간 한도 창에 멈췄고, 12:37 정기 sweep 의 sync 에서야 옮겼다).
        # 실패하면(429 가 아닐 때) live 를 백업 칸에 옮기고 한 번 더 묻는다.
        local util_rc=0 prev_seven="" prev_fable="" prev_age
        prev_age=$(usage_cache_age "$current")
        [[ -f "$USAGE_CACHE_DIR/account-$current" ]] && { read -r _ prev_seven _ _ _ _ prev_fable _ < "$USAGE_CACHE_DIR/account-$current" || true; }
        if [[ -n "$email" ]]; then
            util=$(fetch_account_utilization "$current" "$email" 2>/dev/null) || util_rc=$?
            if (( util_rc == 1 )); then
                ( backup_live_credentials ) >/dev/null 2>&1 || true
                util_rc=0
                util=$(fetch_account_utilization "$current" "$email" 2>/dev/null) || util_rc=$?
            fi
            # 그래도 안 되면 상태줄이 적어 둔 값으로 본다(live_usage).
            local live_row
            if (( util_rc != 0 )) && live_row=$(live_usage "$current"); then util=$live_row; util_rc=0; fi
            # 그래도 10분 넘게 못 보고 있으면 10분에 한 줄 남긴다 — 조용히 눈이 멀어 있지 않게. 429 는 계정마다
            # 걸려(세션이 많으면 몇 분에 한 번만 된다) 한 번 실패는 흔하다 — 마지막으로 본 때로 가린다.
            local unseen
            unseen=$(usage_cache_age "$current")
            if (( util_rc != 0 && unseen >= 600 )); then
                local blind_file="$BACKUP_DIR/emergency-blind-${POOL:-default}" blind_at=0
                [[ -f "$blind_file" ]] && { read -r blind_at < "$blind_file" || true; }
                [[ "$blind_at" =~ ^[0-9]+$ ]] || blind_at=0
                if (( $(date +%s) - blind_at >= 600 )); then
                    echo "[$(date '+%Y-%m-%d %H:%M:%S')] Emergency check blind: no usage reading for current Account-$current in $(( unseen / 60 ))m (rc=$util_rc) — saturation will be caught by the hourly sweep, or by unstick when a limit dialog shows up."
                    date +%s > "$blind_file"
                fi
            fi
        fi
        if [[ -n "$email" ]] && (( util_rc == 0 )); then
            five=$(echo "$util" | awk '{print $1}')
            seven=$(echo "$util" | awk '{print $2}')
            [[ "$five" =~ ^[0-9]+$ ]] || five=0
            [[ "$seven" =~ ^[0-9]+$ ]] || seven=0
            # 직전 긴급 조회에서 이 계정이 이미 가장 나은 자리였으면(전부 포화) 보류 동안은
            # 다시 묻지 않는다 — 매분 전 계정 조회(429 위험)가 된다. 리셋은 아래 7d fast
            # path(캐시만 봄)와 정기 sweep 이 잡는다.
            # handicap 상한도 매분 본다 — 정기 sweep 에서만 보면 한 시간 동안 상한을 넘겨 쓴다.
            local hc full_hc seven_reset reason="" rise=0
            full_hc=$(get_account_handicap "$current")
            seven_reset=$(echo "$util" | awk '{print $4}')
            hc=$(handicap_now "$current" "$full_hc" "$seven_reset")
            # 빠르게 차는 중이면 다음 점검(1분 뒤) 전에 100% 에 닿아 세션들이 한도 창에 멈춘다. 앞 점검에서 오른 만큼 문턱을 낮춘다(95 까지).
            # 이 tick 의 모든 판단(초기화권·picker)이 같은 문턱을 쓴다 — 여기만 낮추면 picker 가 지금 계정을 다시 고른다.
            if [[ "$prev_seven" =~ ^[0-9]+$ ]] && (( prev_age >= 30 && prev_age <= 600 && seven > prev_seven )); then
                rise=$(( ((seven - prev_seven) * 60 + prev_age - 1) / prev_age ))
                (( rise <= 4 )) || rise=4
                (( EMERGENCY_SEVEN - rise >= 95 )) && EMERGENCY_SEVEN=$(( EMERGENCY_SEVEN - rise ))
            fi
            # 리셋 직전이라 낮춘 handicap 은 남길 몫이 얼마 없다 — 빠르게 차는 중이면 그만큼 먼저 떠난다.
            local slack=0
            (( hc < full_hc && rise > 1 )) && slack=$(( rise - 1 ))
            if is_saturated "$five" "$seven"; then
                reason="Emergency: Account-$current saturated (5h=${five}% 7d=${seven}%)"
            elif over_handicap_cap "$five" "$(( seven + slack ))" "$hc"; then
                reason="Handicap cap: Account-$current at 5h=${five}% 7d=${seven}% + handicap ${hc} >= 100"
            fi
            [[ -n "$reason" ]] && (( hc < full_hc )) && set_handicap_release_mark "$current" "$seven_reset" "done"
            # Fable 이 오르고 있으면 쓰는 중이다. 차기 직전이면 Fable 이 남은 계정으로 옮긴다(켠 맥만, drop_fable_full).
            local fable
            fable=$(echo "$util" | awk '{print $7}')
            if [[ "$fable" =~ ^[0-9]+$ && "$prev_fable" =~ ^[0-9]+$ ]] && (( fable > prev_fable )); then
                touch "$FABLE_USED_FILE"
                if (( prev_age >= 30 && prev_age <= 600 )); then
                    rise=$(( ((fable - prev_fable) * 60 + prev_age - 1) / prev_age ))
                    (( rise <= 7 )) || rise=7
                    FABLE_FULL=$(( FABLE_FULL - rise ))
                fi
            fi
            if [[ -z "$reason" && "$fable" =~ ^[0-9]+$ ]] && (( fable >= FABLE_FULL )) && fable_guard_on && fable_elsewhere "$current"; then
                reason="Emergency: Account-$current Fable limit nearly used (Fable ${fable}%, 7d ${seven}%)"
            fi
            # 초기화권이 남았으면 옮기지 않고 쓴다 — 7d 가 지워져 이 계정을 계속 쓴다.
            if [[ -n "$reason" ]] && reset_grant_due "$current" "$five" "$seven" "$hc" \
               && claim_reset_grant "$current" "$RESET_DUE_WHY"; then
                return 0
            fi
            if [[ -n "$reason" ]] && ! emergency_on_hold "$current"; then
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] $reason — switching now."
                CCSWITCH_HYSTERESIS_DELTA=0 cmd_switch_lowest
                if [[ "$(identify_current_account)" == "$current" ]]; then
                    echo "$current $(date +%s)" > "$(emergency_hold_file)"
                fi
                return 0
            fi
        # 낮춘 handicap 으로 원래 상한을 넘겨 쓰는 중에 값을 못 보게 되면(429) 바로 떠난다 — 남길 몫까지 쓰게 된다.
        elif [[ -n "$email" ]] && handicap_release_blind "$current" && ! emergency_on_hold "$current"; then
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] Handicap release: no usage reading for Account-$current in $(( $(usage_cache_age "$current") / 60 ))m — leaving before it eats into the reserve."
            CCSWITCH_HYSTERESIS_DELTA=0 cmd_switch_lowest
            if [[ "$(identify_current_account)" == "$current" ]]; then
                echo "$current $(date +%s)" > "$(emergency_hold_file)"
            fi
            return 0
        fi
    fi

    if handicap_release_return "$current"; then return 0; fi

    # 초기화권: 캐시만 보고(조회 없이) 쓸 때가 된 권을 쓴다 — 쉬는 계정이 찼거나 권이 곧 끝난다.
    # 7d 가 이미 리셋된 캐시(옛 사용량)는 보지 않는다 — 0 인 계정에 권을 버리게 된다.
    local gf gn gcache gfive gseven gseven_reset ghc
    for gf in "$RESET_GRANT_DIR"/account-*; do
        [[ -f "$gf" ]] || continue
        gn="${gf##*/account-}"
        [[ "$gn" =~ ^[0-9]+$ ]] || continue
        [[ "$gn" == "$current" ]] || pool_eligible "$gn" || continue
        gcache="$USAGE_CACHE_DIR/account-$gn"
        [[ -f "$gcache" ]] || continue
        gfive="" gseven="" gseven_reset=""
        read -r gfive gseven _ gseven_reset _ < "$gcache" 2>/dev/null || true
        [[ "$gseven_reset" =~ ^[0-9]+$ ]] && (( gseven_reset > 0 && gseven_reset <= $(date +%s) )) && continue
        ghc=$(jq -r --arg n "$gn" '.accounts[$n].handicap // 0' "$SEQUENCE_FILE")
        if reset_grant_due "$gn" "$gfive" "$gseven" "$ghc"; then
            claim_reset_grant "$gn" "$RESET_DUE_WHY" || true
        fi
    done

    # 7d weekly-reset fast path: if any managed account's 7d window has
    # just rolled over (its cached reset epoch is now in the past, within
    # a short window), switch to it immediately instead of waiting for
    # the top of the hour. A freshly-reset account is the most valuable
    # slot to start using right away. Uses cached reset epochs only —
    # zero API calls. The window (2 ticks) keeps it from re-firing
    # forever: once picked, the account becomes current and is skipped;
    # otherwise the window simply passes.
    #
    # ⚠️ Fable 을 반드시 함께 본다. 이 경로는 picker(pick_from_usage_data)를
    # 통째로 우회하기 때문에, 확인하지 않으면 7d 가 리셋될 때마다 Fable 이
    # 소진된 계정으로 강제 이동한다 (2026-09 실제 버그: 표는 Fable 우선인데
    # 자동 전환만 계속 Fable 100% 계정으로 갔다).
    # 규칙: Fable 여유가 남은 계정이 하나라도 있으면, Fable 소진(100%) 계정으로는
    # fast-path 를 발동하지 않는다. 전부 소진된 상태면 예전처럼 그냥 전환한다.
    local reset_window=120 now_s n ncache nseven_reset since nfable
    now_s=$(date +%s)

    # 현재 Fable 여유가 남은 계정이 존재하는지 먼저 확인 (캐시만 사용).
    # Fable 우선 모드가 꺼져 있으면 any_fable_left 를 0 으로 둬서
    # 아래 skip 분기가 절대 발동하지 않게 한다 = 예전 동작 그대로.
    local any_fable_left=0 cfable
    if fable_priority_enabled; then
        for n in $(jq -r '.accounts | keys | map(tonumber) | sort | .[]' "$SEQUENCE_FILE" 2>/dev/null); do
            [[ "$n" == "$current" ]] || pool_eligible "$n" || continue
            ncache="$USAGE_CACHE_DIR/account-$n"
            [[ -f "$ncache" ]] || continue
            cfable=$(awk '{print $7}' "$ncache" 2>/dev/null)
            if [[ "$cfable" =~ ^[0-9]+$ ]]; then
                # 캐시엔 handicap 이 없으므로 sequence.json 에서 읽어 더한다.
                local chc
                chc=$(get_account_fable_handicap "$n")
                if (( cfable + chc < 100 )); then
                    any_fable_left=1
                    break
                fi
            fi
        done
    fi

    for n in $(jq -r '.accounts | keys | map(tonumber) | sort | .[]' "$SEQUENCE_FILE" 2>/dev/null); do
        [[ "$n" == "$current" ]] && continue
        pool_eligible "$n" || continue
        ncache="$USAGE_CACHE_DIR/account-$n"
        [[ -f "$ncache" ]] || continue
        nseven_reset=$(awk '{print $4}' "$ncache" 2>/dev/null)
        [[ "$nseven_reset" =~ ^[0-9]+$ ]] || continue
        (( nseven_reset > 0 )) || continue
        since=$(( now_s - nseven_reset ))
        if (( since >= 0 && since < reset_window )); then
            # 5h 제한 없는 판은 7d 리셋이 이른 계정부터 쓴다(EDF) — 방금 리셋된 계정은
            # 리셋이 가장 늦은 계정이 됐으니 옮기지 않는다. 옮기면 정기 sweep 이 다시
            # 리셋 임박 계정으로 되돌려 한 번 오간다. 지금 계정이 포화·handicap 상한(또는
            # 조회 실패)이면 예전처럼 옮긴다 — 다 막힌 판에서는 방금 리셋된 계정이 유일한 출구다.
            if [[ "${seven:-}" =~ ^[0-9]+$ ]] && ! is_saturated "${five:-}" "$seven" \
               && ! over_handicap_cap "${five:-}" "$seven" "${hc:-0}" \
               && all_no_five_hour_accounts "$current"; then
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] Account-$n 7d window just reset — no account has a 5h limit, so it goes to the back of the reset order; not switching."
                continue
            fi
            local nemail
            nemail=$(jq -r --arg n "$n" '.accounts[$n].email // ""' "$SEQUENCE_FILE")
            if ! account_has_backup "$n" "$nemail"; then
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] Account-$n 7d window just reset but has no backup credentials or its login expired — skipping fast-path."
                continue
            fi
            # 7d 가 새로 채워져도 5h 창은 따로 막혀 있다. 그리로 옮기면 모든 세션이 한도 창에 멈춘다
            # (2026-12-25 m6: 07:42 에 5h 99% 로 떠난 계정에 08:00 7d 리셋으로 되돌아가 6분 동안 세션 7개가 멈췄다).
            local nfive nfive_reset
            read -r nfive _ nfive_reset _ < "$ncache" || true
            if five_hour_full "$nfive" "$nfive_reset" "$now_s"; then
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] Account-$n 7d window just reset but its 5h window is ${nfive}% until $(fmt_epoch "$nfive_reset" '+%H:%M') — skipping fast-path."
                continue
            fi
            nfable=$(awk '{print $7}' "$ncache" 2>/dev/null)
            local nhc=0
            [[ "$nfable" =~ ^[0-9]+$ ]] && nhc=$(get_account_fable_handicap "$n")
            if (( any_fable_left == 1 )) \
               && [[ "$nfable" =~ ^[0-9]+$ ]] && (( nfable + nhc >= 100 )); then
                if (( nhc > 0 )); then
                    echo "[$(date '+%Y-%m-%d %H:%M:%S')] Account-$n 7d window just reset but Fable ${nfable}% + handicap ${nhc} >= 100 — skipping fast-path."
                else
                    echo "[$(date '+%Y-%m-%d %H:%M:%S')] Account-$n 7d window just reset but Fable exhausted (${nfable}%) — skipping fast-path."
                fi
                continue
            fi
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] Account-$n 7d window just reset — switching now."
            cmd_switch_to "$n"
            return 0
        fi
    done

    # Hourly cadence. cmd_tick 이 정해 준다(놓친 분을 메우는 것까지). 풀 하나만 직접 부르면 분으로 본다.
    if [[ -n "${SWEEP_DUE:-}" ]]; then
        (( SWEEP_DUE )) || return 0
    else
        (( 10#$minute == $(sweep_minute) )) || return 0
    fi
    cmd_switch_lowest
    return 0
}

# Switch to the account with the lowest adjusted utilization.
# Prints the same table --show-usage would, then the decision, using ONE
# sweep of API calls. No-op if already on lowest, or no usable reading.
cmd_switch_lowest() {
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        echo "Error: No accounts are managed yet"
        exit 1
    fi

    # Refresh the current account's backup from the live keychain so a
    # token rotated by a recent interactive /login propagates before we
    # call the usage API. Subshell isolates cmd_sync_current's "exit 1"
    # and silences its normal chatter — any failure is non-fatal here.
    ( cmd_sync_current ) >/dev/null 2>&1 || true

    local current_account data target
    current_account=$(identify_current_account)
    data=$(gather_all_usage)
    local gather_rc=$?

    # If any account triggered HTTP 429, gather_all_usage bailed out early.
    # Don't switch — fresh data isn't available and continuing would just
    # add to the throttle. Diagnostic line was already printed by the
    # underlying fetch helper to stderr.
    if (( gather_rc == 2 )); then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Aborted: rate-limited by Anthropic API; not switching."
        return 0
    fi

    echo "[$(date '+%Y-%m-%d %H:%M:%S')] Usage snapshot:"
    echo "$data" | render_usage_table "$current_account"
    print_pools_line

    # 이 풀에서 고를 수 있는 계정만 picker 에 넣는다(다른 풀이 쓰는 계정·풀 밖 계정 제외).
    data=$(echo "$data" | filter_pool_rows "$current_account")
    # 쓸 때가 된 초기화권(7d 가 찼거나 권이 곧 끝남)을 쓴다 — 쓴 계정은 7d 0 으로 보고 고른다.
    claim_due_reset_grants claim <<<"$data"
    data="$RESET_DATA"
    warm_cold_targets "$current_account" touch <<<"$data"
    data="$WARM_DATA"
    target=$(echo "$data" | pick_from_usage_data "$current_account")

    if [[ -z "$target" ]]; then
        echo "Decision: no eligible account (all usage lookups failed); skipping switch."
        return 0
    fi

    if [[ "$target" == "$current_account" ]]; then
        echo "Decision: already on lowest-usage account (Account-$current_account); skipping."
        return 0
    fi

    # Hysteresis: if the candidate's adjusted utilization isn't
    # meaningfully lower than the current account's, stay put. Picker
    # already prefers tier-aware ordering (stale > cold > healthy > ext
    # > etc.), so we only apply this guard when current+target are
    # both within the "healthy / maxed_noextra"
    # bands where switching = killing the active session for marginal
    # gain. Stale / cold / blocked-handicap decisions still go through
    # immediately — those signal an account issue, not a tie.
    local current_adj target_adj current_status
    current_adj=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$current_account" '$1==n{print $6}')
    target_adj=$(echo "$data"  | /usr/bin/awk -F$'\x1f' -v n="$target"          '$1==n{print $6}')
    current_status=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$current_account" '$1==n{print $7}')
    local target_status_pre
    target_status_pre=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$target" '$1==n{print $7}')
    # 현재 계정이 이미 포화면 hysteresis 를 적용하지 않는다. "세션 끊김을
    # 피한다" 는 취지는 지금 계정을 계속 쓸 수 있을 때만 의미가 있고,
    # 100% 면 어차피 아무 작업도 못 하므로 붙잡아 둘 이유가 없다.
    local cur_five cur_seven cur_hc cur_saturated=0
    cur_five=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$current_account" '$1==n{print $3}')
    cur_seven=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$current_account" '$1==n{print $4}')
    cur_hc=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$current_account" '$1==n{print $5}')
    is_saturated "$cur_five" "$cur_seven" && cur_saturated=1
    if (( cur_saturated == 1 )); then
        echo "Note: current Account-$current_account is saturated (5h ${cur_five}% / 7d ${cur_seven}%) — bypassing hysteresis."
    # handicap 상한을 넘은 계정도 더 쓰지 않는다 — 포화와 같이 다룬다. 안 그러면 다른 계정이
    # 추정치뿐일 때 「멀쩡한 현재 계정에 머문다」가, 전부 포화일 때 hysteresis 가 붙잡는다.
    elif over_handicap_cap "$cur_five" "$cur_seven" "$cur_hc"; then
        cur_saturated=1
        echo "Note: current Account-$current_account is at its handicap cap (5h ${cur_five}% / 7d ${cur_seven}% + handicap ${cur_hc}) — bypassing hysteresis."
    fi
    # 실측으로 멀쩡한 현재 계정을 두고, 실측이 없는(캐시 추정치·조회 불가) 계정으로는
    # 넘어가지 않는다. 캐시 추정치는 마지막 조회 이후 쓴 양이 빠져 있어 늘 실제보다 낮고,
    # 그래서 picker 가 "가장 모르는 계정" 을 가장 좋아 보이게 고른다(2026-09: 다 쓴
    # 8번을 7d 16% 로 보고 멀쩡한 9번에서 넘어가려 함). 현재 계정이 포화일 때만 넘어간다.
    if (( cur_saturated == 0 )) && [[ "$current_status" == "ok" && "$target_status_pre" != "ok" ]]; then
        echo "Decision: current Account-$current_account is live and healthy (5h ${cur_five}% / 7d ${cur_seven}%); target Account-$target has no live data (status=$target_status_pre) — staying."
        return 0
    fi
    # expiring 은 hysteresis 를 우회한다. hysteresis 는 「이득이 미미하면 세션을
    # 바꾸지 말자」는 규칙이라 adjusted 차이로 판단하는데, expiring 의 근거는
    # 「주간 여유가 곧 사라진다」라 기준이 다르다. 많이 쓴 계정일수록 adjusted 가
    # 높으니, 그대로 두면 expiring 계정은 구조적으로 관문을 못 넘는다
    # (2026-10: 7d 65%·리셋 13시간 남은 계정이 delta -38 로 막혔다).
    # 값이 아래 "Tier-aware decision message" 에서야 채워지므로 여기서 직접 읽는다.
    local tgt_seven tgt_seven_rem expiring_bypass=0
    tgt_seven=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$target" '$1==n{print $4}')
    tgt_seven_rem=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$target" '$1==n{print $9}')
    is_expiring_candidate "$tgt_seven" "$tgt_seven_rem" && expiring_bypass=1
    # 5h 제한 없는 판(EDF)도 같은 이유로 우회한다 — 근거가 adjusted 가 아니라 리셋
    # 순서다. 리셋된 계정은 맨 뒤로 가므로 순서가 바뀌지 않아 세션이 오가지 않는다.
    all_no_five_hour_rows <<<"$data" && expiring_bypass=1
    # 초기화권 계정도 우회한다 — 근거가 「권이 남았다」라 adjusted 로 잴 수 없다.
    reset_grant_ends "$target" >/dev/null && expiring_bypass=1
    if (( cur_saturated == 0 )) && (( expiring_bypass == 0 )) \
       && [[ "$current_status" == "ok" && "$target_status_pre" == "ok" \
          && "$current_adj" =~ ^[0-9]+$ && "$target_adj" =~ ^[0-9]+$ ]]; then
        local delta=$((current_adj - target_adj))
        if (( delta < HYSTERESIS_DELTA )); then
            # delta 가 음수면 target 이 「더 낮은」 게 아니라 더 높은(나쁜) 것이다.
            # 그대로 찍으면 "only -38%p below" 처럼 말이 뒤집힌다.
            if (( delta < 0 )); then
                echo "Decision: target Account-$target is $(( -delta ))%p higher than current Account-$current_account; staying."
            else
                echo "Decision: target Account-$target only ${delta}%p below current Account-$current_account (threshold ${HYSTERESIS_DELTA}%p); staying to avoid session churn."
            fi
            return 0
        fi
    fi

    # Tier-aware decision message.
    local target_status target_five target_seven target_five_rem target_extra
    target_status=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$target" '$1==n{print $7}')
    target_five=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$target" '$1==n{print $3}')
    target_seven=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$target" '$1==n{print $4}')
    target_five_rem=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$target" '$1==n{print $8}')
    target_extra=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$target" '$1==n{print $10}')
    local target_seven_rem
    target_seven_rem=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$target" '$1==n{print $9}')
    if [[ "$target_status" == "unavailable" ]]; then
        echo "Decision: rotating to stale Account-$target (idle ≥1h, token expired — switching so Claude Code refreshes it)."
    elif reset_grant_ends "$target" >/dev/null && ! is_saturated "$target_five" "$target_seven"; then
        echo "Decision: using Account-$target first — it has an unused reset grant (until $(fmt_epoch "$(reset_grant_ends "$target")" '+%m-%d %H:%M')); when it fills up, ccswitch uses the grant instead of switching away."
    elif is_cold_candidate "$target_five" "$target_five_rem" "$target_seven" "$target_status"; then
        echo "Decision: warming up cold Account-$target (5h window untouched — touching now starts the clock for a future reset)."
    elif all_no_five_hour_rows <<<"$data" && ! is_saturated "$target_five" "$target_seven"; then
        echo "Decision: using Account-$target first — no account has a 5h limit, and its weekly window resets soonest (in $(format_back_in "$(( target_seven_rem > 0 ? target_seven_rem : 999999999 ))"), 7d ${target_seven}%)."
    elif is_expiring_candidate "$target_seven" "$target_seven_rem"; then
        echo "Decision: using Account-$target before its weekly window resets in $(( target_seven_rem / 3600 ))h (7d ${target_seven}% — the rest would be wasted)."
    elif is_saturated "$target_five" "$target_seven"; then
        if [[ "$target_extra" == "true" ]]; then
            echo "Decision: switching to Account-$target (all candidates saturated; this one has extra-usage available)."
        else
            echo "Decision: switching to Account-$target (every account is saturated, none have extra usage — this one frees up first, in $(format_back_in "$(saturated_back_in "$target_five" "$target_five_rem" "$target_seven" "$target_seven_rem")"))."
        fi
    else
        echo "Decision: switching to Account-$target (lower than current Account-${current_account:-?})."
    fi
    perform_switch "$target"
}

# Set a per-account handicap (percentage points added to that account's
# utilization before the lowest-usage comparison). Higher handicap means
# the account is picked less often.
cmd_set_fable_handicap() {
    if [[ $# -lt 2 ]]; then
        echo "Usage: $0 --set-fable-handicap <account_number> <percent>"
        echo "  100 = 이 계정의 Fable 을 가장 마지막에 사용 (다른 계정이 모두 소진된 뒤)"
        echo "    0 = 기본 (Fable 잔량 그대로 평가)"
        exit 1
    fi
    local account_num="$1" percent="$2"
    if ! [[ "$account_num" =~ ^[0-9]+$ ]]; then
        echo "Error: account number must be a positive integer"; exit 1
    fi
    if ! [[ "$percent" =~ ^[0-9]+$ ]] || (( percent < 0 || percent > 100 )); then
        echo "Error: percent must be an integer in [0, 100]"; exit 1
    fi
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        echo "Error: No accounts are managed yet"; exit 1
    fi
    local email
    email=$(jq -r --arg num "$account_num" '.accounts[$num].email // ""' "$SEQUENCE_FILE")
    if [[ -z "$email" ]]; then
        echo "Error: Account-$account_num does not exist"; exit 1
    fi
    if ! seq_update --arg num "$account_num" --argjson pct "$percent" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
        .accounts[$num].fableHandicap = $pct |
        .lastUpdated = $now
    '; then
        echo "Error: failed to update $SEQUENCE_FILE"; exit 1
    fi
    if (( percent >= 100 )); then
        echo "Account-$account_num ($email) Fable handicap = ${percent} — 이 계정의 Fable 은 가장 마지막에 사용됩니다."
    elif (( percent == 0 )); then
        echo "Account-$account_num ($email) Fable handicap 해제 (0)"
    else
        echo "Account-$account_num ($email) Fable handicap = ${percent} — 유효 Fable 사용률에 ${percent}%p 가산됩니다."
    fi
    if ! fable_priority_enabled; then
        echo "Note: Fable 우선 모드가 꺼져 있어 지금은 선택에 영향이 없습니다. --fable-priority on 으로 켜세요."
    fi
}

cmd_fable_priority() {
    local arg="${1:-}"
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        echo "Error: No accounts are managed yet"
        exit 1
    fi

    # 인자 없으면 현재 상태만 출력.
    if [[ -z "$arg" ]]; then
        local stored
        stored=$(jq -r '.settings.fablePriority // false' "$SEQUENCE_FILE" 2>/dev/null)
        if fable_priority_enabled; then
            echo "Fable priority: ON"
        else
            echo "Fable priority: OFF"
        fi
        echo "  stored setting : $stored"
        if [[ -n "${CCSWITCH_FABLE_PRIORITY:-}" ]]; then
            echo "  env override   : CCSWITCH_FABLE_PRIORITY=$CCSWITCH_FABLE_PRIORITY (takes precedence)"
        fi
        echo
        echo "Usage: $0 --fable-priority <on|off>"
        echo "  ON  : Fable 잔량이 tier 보다 우선. Fable 이 남은 계정을 먼저 쓰고,"
        echo "        전부 소진되면 일반 사용량 기준으로 넘어간다."
        echo "  OFF : (기본) adjusted = max(5h,7d)+handicap 만 보고 고른다."
        echo "        Fable 사용량은 표에 계속 표시되지만 선택에는 영향을 주지 않는다."
        return 0
    fi

    local want
    case "$(printf '%s' "$arg" | tr '[:upper:]' '[:lower:]')" in
        on|1|true|yes)  want=true ;;
        off|0|false|no) want=false ;;
        *)
            echo "Error: expected 'on' or 'off', got '$arg'"
            exit 1
            ;;
    esac

    if ! seq_update --argjson v "$want" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
        .settings = ((.settings // {}) | .fablePriority = $v) |
        .lastUpdated = $now
    '; then
        echo "Error: failed to update $SEQUENCE_FILE"
        exit 1
    fi

    if [[ "$want" == "true" ]]; then
        echo "Fable priority: ON — Fable 여유가 남은 계정을 우선 선택합니다."
    else
        echo "Fable priority: OFF — 전체 사용량(adjusted) 기준으로 선택합니다."
    fi
    if [[ -n "${CCSWITCH_FABLE_PRIORITY:-}" ]]; then
        echo "Note: CCSWITCH_FABLE_PRIORITY=$CCSWITCH_FABLE_PRIORITY 가 설정돼 있어 이 세션에서는 env 값이 우선합니다."
    fi
}

cmd_set_handicap() {
    if [[ $# -lt 2 ]]; then
        echo "Usage: $0 --set-handicap <account_number> <percent>"
        exit 1
    fi

    local account_num="$1"
    local percent="$2"

    if ! [[ "$account_num" =~ ^[0-9]+$ ]]; then
        echo "Error: account number must be a positive integer"
        exit 1
    fi
    if ! [[ "$percent" =~ ^[0-9]+$ ]] || (( percent < 0 || percent > 100 )); then
        echo "Error: percent must be an integer in [0, 100]"
        exit 1
    fi

    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        echo "Error: No accounts are managed yet"
        exit 1
    fi

    local email
    email=$(jq -r --arg num "$account_num" '.accounts[$num].email // ""' "$SEQUENCE_FILE")
    if [[ -z "$email" ]]; then
        echo "Error: Account-$account_num does not exist"
        exit 1
    fi

    seq_update --arg num "$account_num" --argjson pct "$percent" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
        .accounts[$num].handicap = $pct |
        .lastUpdated = $now
    '
    echo "Set handicap for Account-$account_num ($email): ${percent}%"
}

# cold 는 전환 대신 건드리기만 한다. picker 가 고른 계정이 cold(5h 미사용·리셋 미상)면
# 그 계정으로 옮기지 않고 --refresh 방식(임시 폴더에서 claude -p 한 번)으로 건드려
# 5h 클럭만 시작한 뒤 다시 고른다. 예전엔 cold 계정으로 전환해 앉아 있었는데, 실제로
# 쓰기 전엔 클럭이 돌지 않아 그 계정이 계속 cold 로 재선택됐다(2026-10).
#   $1 = 현재 계정, $2 = touch(실제로 건드림) | simulate(미리보기 — 건드리지 않음)
#   stdin = filter_pool_rows 까지 거친 TSV
#   결과(전역): WARM_DATA = 다시 고를 때 쓸 TSV, WARM_LIST = 건드린(건드릴) 계정들
# 파이프로 부르면 서브셸이라 전역이 사라진다 — 반드시 `<<<"$data"` 로 부를 것.
# 지금 계정이 포화면 하지 않는다: 긴급이면 cold 계정으로 곧장 옮기는 게 맞다.
# 한 번에 최대 2개: 건드리는 동안 tick 이 멈춰 긴급 판정이 밀리므로 짧게 끊는다.
WARM_DATA=""
WARM_LIST=""
warm_cold_targets() {
    local current="$1" mode="$2" data t f fr sv st cf cs i
    data=$(cat)
    WARM_LIST=""
    cf=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$current" '$1==n{print $3}')
    cs=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$current" '$1==n{print $4}')
    if ! is_saturated "$cf" "$cs"; then
        for i in 1 2; do
            t=$(echo "$data" | pick_from_usage_data "$current")
            [[ -n "$t" && "$t" != "$current" ]] || break
            f=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$t" '$1==n{print $3}')
            fr=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$t" '$1==n{print $8}')
            sv=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$t" '$1==n{print $4}')
            st=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$t" '$1==n{print $7}')
            is_cold_candidate "$f" "$fr" "$sv" "$st" || break
            if [[ "$mode" == "touch" ]]; then
                echo "Decision: cold Account-$t — 전환하지 않고 건드려 5h 클럭만 시작한다."
                if ( CCSWITCH_REFRESH_TOUCH=1 cmd_refresh "$t" ); then
                    data=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v OFS=$'\x1f' -v n="$t" '$1==n{$8=18000} {print}')
                else
                    # 못 건드렸으면(토큰 사망 등) 이번엔 후보에서 뺀다.
                    data=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$t" '$1!=n')
                fi
            else
                # 건드렸다고 치면 5h 창이 막 시작된 것이라 cold 가 아니다.
                data=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v OFS=$'\x1f' -v n="$t" '$1==n{$8=18000} {print}')
            fi
            WARM_LIST+="$t "
        done
    fi
    WARM_DATA="$data"
}

# Print a per-account usage table using gather_all_usage + render.
# --switch-lowest 가 지금 할 일을 한 줄("Next target: ...")로 예측한다.
# cmd_switch_lowest 와 같은 규칙(실측 유지·포화·hysteresis)을 따른다.
# --show-usage 와 TUI 가 함께 쓴다 — 예측이 두 군데 있으면 한쪽만 고쳐져
# 표시와 실제 동작이 어긋난다(2026-09: TUI 만 "Account-8" 을 계속 보여 줬다).
# 입력: stdin 에 filter_pool_rows 까지 거친 TSV, $1 = 현재 계정.
# cold 예열(warm_cold_targets)을 실제 전환과 똑같이 반영한 뒤 판단한다.
# 출력은 한 줄이어야 한다 — TUI 가 「${next#Next target: }」로 통째로 받아 쓴다.
predict_next_target() {
    local current="$1" data msg
    data=$(cat)
    claim_due_reset_grants simulate <<<"$data"
    warm_cold_targets "$current" simulate <<<"$RESET_DATA"
    msg=$(predict_next_target_core "$current" <<<"$WARM_DATA")
    [[ -n "$WARM_LIST" ]] && msg+=" · cold Account ${WARM_LIST% } 는 건드리기만(전환 안 함)"
    echo "$msg"
}

predict_next_target_core() {
    local current="$1" data target target_status
    data=$(cat)
    # Preview: which account would --switch-lowest pick right now?
    target=$(echo "$data" | pick_from_usage_data "$current")
    if [[ -z "$target" ]]; then
        echo "Next target: (no eligible account)"
    elif [[ "$target" == "$current" ]]; then
        echo "Next target: Account-$target (already active — would skip)"
    else
        local target_five target_seven target_five_rem target_extra
        target_status=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$target" '$1==n{print $7}')
        target_five=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$target" '$1==n{print $3}')
        target_seven=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$target" '$1==n{print $4}')
        target_five_rem=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$target" '$1==n{print $8}')
        target_seven_rem=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$target" '$1==n{print $9}')
        target_extra=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$target" '$1==n{print $10}')
        # Hysteresis preview: mirror the guard in cmd_switch_lowest so
        # the operator sees "would stay" instead of a misleading
        # "Next target" when the real cron tick will no-op.
        local current_adj_p target_adj_p current_status_p
        current_adj_p=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$current" '$1==n{print $6}')
        target_adj_p="$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$target" '$1==n{print $6}')"
        current_status_p=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$current" '$1==n{print $7}')
        # cmd_switch_lowest 와 동일하게: 현재 계정이 포화면 hysteresis 미적용.
        # 여기서 안 맞추면 표의 "Next target" 과 실제 전환 결과가 어긋난다.
        local cf_p cs_p ch_p cur_sat_p=0
        cf_p=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$current" '$1==n{print $3}')
        cs_p=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$current" '$1==n{print $4}')
        ch_p=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$current" '$1==n{print $5}')
        is_saturated "$cf_p" "$cs_p" && cur_sat_p=1
        over_handicap_cap "$cf_p" "$cs_p" "$ch_p" && cur_sat_p=1
        if (( cur_sat_p == 0 )) && [[ "$current_status_p" == "ok" && "$target_status" != "ok" ]]; then
            echo "Next target: Account-$current (staying — live and healthy; Account-$target has no live data, status=$target_status)"
            return 0
        fi
        # cmd_switch_lowest 의 expiring 우회를 그대로 반영 — 미리보기와 실제가
        # 어긋나면 표의 "Next target" 을 믿을 수 없게 된다.
        local expiring_bypass_p=0
        is_expiring_candidate "$target_seven" "$target_seven_rem" && expiring_bypass_p=1
        all_no_five_hour_rows <<<"$data" && expiring_bypass_p=1
        reset_grant_ends "$target" >/dev/null && expiring_bypass_p=1
        if (( cur_sat_p == 0 )) && (( expiring_bypass_p == 0 )) \
           && [[ "$current_status_p" == "ok" && "$target_status" == "ok" \
              && "$current_adj_p" =~ ^[0-9]+$ && "$target_adj_p" =~ ^[0-9]+$ ]]; then
            local delta_p=$((current_adj_p - target_adj_p))
            if (( delta_p < HYSTERESIS_DELTA )); then
                if (( delta_p < 0 )); then
                    echo "Next target: Account-$current (staying — Account-$target is $(( -delta_p ))%p higher)"
                    return 0
                fi
                echo "Next target: Account-$current (staying — Account-$target only ${delta_p}%p lower, below ${HYSTERESIS_DELTA}%p threshold)"
                return 0
            fi
        fi
        local target_fable
        target_fable=$(echo "$data" | /usr/bin/awk -F$'\x1f' -v n="$target" '$1==n{print $12}')
        local fable_note=""
        if [[ "$target_fable" =~ ^[0-9]+$ ]] && (( target_fable < 100 )); then
            fable_note=", Fable ${target_fable}%"
        elif [[ "$target_fable" == "100" ]]; then
            fable_note=", Fable 소진"
        fi
        if [[ "$target_status" == "unavailable" ]]; then
            echo "Next target: Account-$target (stale-token refresh)"
        elif is_cold_candidate "$target_five" "$target_five_rem" "$target_seven" "$target_status"; then
            echo "Next target: Account-$target (cold-warmup — 5h window untouched${fable_note})"
        elif all_no_five_hour_rows <<<"$data" && ! is_saturated "$target_five" "$target_seven"; then
            echo "Next target: Account-$target (earliest 7d reset — in $(format_back_in "$(( target_seven_rem > 0 ? target_seven_rem : 999999999 ))"), ${target_seven}% used${fable_note})"
        elif is_expiring_candidate "$target_seven" "$target_seven_rem"; then
            echo "Next target: Account-$target (expiring — 7d resets in $(( target_seven_rem / 3600 ))h, ${target_seven}% used${fable_note})"
        elif is_saturated "$target_five" "$target_seven"; then
            if [[ "$target_extra" == "true" ]]; then
                echo "Next target: Account-$target (saturated but has extra-usage)"
            else
                echo "Next target: Account-$target (all saturated, no extra-usage — frees up first, in $(format_back_in "$(saturated_back_in "$target_five" "$target_five_rem" "$target_seven" "$target_seven_rem")"))"
            fi
        else
            echo "Next target: Account-$target (lowest adjusted${fable_note})"
        fi
    fi
}

cmd_show_usage() {
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        echo "Error: No accounts are managed yet"
        exit 1
    fi
    # Refresh active account's backup in case the user just /login'd. Same
    # silent pattern as cmd_switch_lowest — failure is non-fatal.
    ( cmd_sync_current ) >/dev/null 2>&1 || true

    # Cache reads are enabled here (USAGE_CACHE_TTL) so repeated manual
    # `--show-usage` invocations don't burn API quota. --switch-lowest
    # never sets this var so its decisions still use live data.
    local data
    data=$(CCSWITCH_USE_CACHE=1 gather_all_usage)
    local gather_rc=$?
    if (( gather_rc == 2 )); then
        echo "Aborted: rate-limited by Anthropic API; try again in a moment." >&2
        return 1
    fi
    local current
    # 표는 모든 계정을 보여 주고, `*` 와 아래 Next target 은 지금 풀(--pool) 기준이다.
    current=$(identify_current_account)
    echo "$data" | render_usage_table "$current"
    print_pools_line
    data=$(echo "$data" | filter_pool_rows "$current")

    echo "$data" | predict_next_target "$current"
    local leftover
    if leftover=$(leftover_credentials_file); then
        echo "주의: $leftover 가 남아 있어 떠 있는 Claude Code 세션이 계정 전환을 못 따라옵니다. 키체인이 잠긴 세션(ssh)이 쓰는 것이 아니면 다른 이름으로 옮기세요."
    fi
}

# Perform the actual account switch
# 전환을 그만둔다 — 잡은 잠금을 풀고 나간다.
switch_fail() {
    acct_unlock "$1"
    acct_unlock "switch-$POOL"
    exit 1
}

perform_switch() {
    local target_account="$1"
    # 이 풀의 계정이 아니거나 다른 풀이 쓰는 중이면 전환하지 않는다(같은 토큰을 두 폴더가 쓰면 한쪽이 무효).
    if [[ "$(identify_current_account)" != "$target_account" ]] && ! pool_eligible "$target_account"; then
        echo "Error: Account-$target_account 는 풀 '$POOL' 에서 쓸 수 없다 (풀의 계정이 아니거나 다른 풀이 쓰는 중)"
        exit 1
    fi

    # 다른 전환이 도는 중이거나 이 계정을 갱신하는 중이면 끝나기를 기다린다 — 칸의 토큰이 곧 무효가 된다.
    # 여기서부터는 exit 대신 switch_fail 로 나간다(TUI 는 서브셸에서 불러 프로세스가 살아 있으므로 잠금이 남는다).
    local lock_rc=0 lock_what="다른 전환이 도는 중"
    acct_lock "switch-$POOL" 60 || lock_rc=$?
    if (( lock_rc == 0 )); then
        lock_what="Account-$target_account 의 토큰을 다른 프로세스가 갱신하는 중"
        acct_lock "$target_account" 60 || lock_rc=$?
    fi
    if (( lock_rc != 0 )); then
        if (( lock_rc == 2 )); then
            echo "Error: $BACKUP_DIR 에 쓸 수 없어 전환하지 않았다 — 디스크 여유를 확인한다."
        else
            echo "Error: ${lock_what}이라 전환하지 않았다 — 잠시 뒤 다시 한다."
        fi
        switch_fail "$target_account"
    fi

    local target_email
    target_email=$(jq -r --arg num "$target_account" '.accounts[$num].email' "$SEQUENCE_FILE")

    local current_email current_account_uuid current_org_uuid current_org_name
    IFS=$'\t' read -r current_email current_account_uuid current_org_uuid current_org_name < <(get_current_account_full)

    # Match on (accountUuid, organizationUuid) so the backup lands in the right slot
    # when the same email is registered under multiple orgs.
    local current_account=""
    if [[ -n "$current_account_uuid" && -n "$current_org_uuid" ]]; then
        current_account=$(jq -r --arg uuid "$current_account_uuid" --arg ou "$current_org_uuid" \
            '.accounts | to_entries[] | select(.value.uuid == $uuid and (.value.organizationUuid // "") == $ou) | .key' \
            "$SEQUENCE_FILE" 2>/dev/null | head -n1)
    fi
    if [[ -z "$current_account" && -n "$current_org_uuid" ]]; then
        current_account=$(jq -r --arg uuid "$current_account_uuid" --arg ou "$current_org_uuid" \
            '.accounts | to_entries[] | select((.value.organizationUuid // "") == $ou and ($uuid == "" or (.value.uuid // "") == "")) | .key' \
            "$SEQUENCE_FILE" 2>/dev/null | head -n1)
    fi
    if [[ -z "$current_account" && "$POOL" == "default" ]]; then
        current_account=$(jq -r '.activeAccountNumber' "$SEQUENCE_FILE")
    fi

    # Step 1: Backup current account
    # 자격증명은 토큰 주인의 칸에, 설정은 .claude.json 이 말하는 계정 칸에.
    # 새 풀처럼 지금 계정이 없으면 설정 백업은 건너뛴다(남의 칸을 덮어쓰지 않게).
    local config_path current_config
    config_path=$(get_claude_config_path)
    [[ -f "$config_path" ]] || { mkdir -p "$(dirname "$config_path")"; echo '{}' > "$config_path"; chmod 600 "$config_path"; }
    current_config=$(cat "$config_path")

    backup_live_credentials
    if (( BACKUP_UNSAVED == 3 )); then
        echo "Error: 지금 로그인을 백업하지 못해 전환하지 않는다 — 디스크 여유와 키체인을 확인한다."
        switch_fail "$target_account"
    fi
    if (( BACKUP_UNSAVED == 2 )); then
        echo "Error: 지금 로그인된 계정(${current_email:-모름})이 ccswitch 에 없어 전환하지 않는다 — 전환하면 그 로그인을 잃는다."
        echo "  → 계속 쓸 계정이면: $0 --add-account"
        echo "  → 버려도 되면: Claude Code 에서 /logout 한 뒤 다시 전환"
        # 긴급 경로가 매분 전 계정을 조회하며 되풀이하지 않게 한다.
        if [[ -n "$current_account" && "$current_account" != "null" ]]; then echo "$current_account $(date +%s)" > "$(emergency_hold_file)"; fi
        switch_fail "$target_account"
    fi
    if [[ -n "$current_account" && "$current_account" != "null" && -n "$current_email" ]]; then
        write_account_config "$current_account" "$current_email" "$current_config"
    fi
    
    # Step 2: Retrieve target account
    local target_creds target_config
    target_creds=$(read_account_credentials "$target_account" "$target_email")
    target_config=$(read_account_config "$target_account" "$target_email")
    
    if [[ -z "$target_creds" || -z "$target_config" ]]; then
        echo "Error: Missing backup data for Account-$target_account ($target_email)"
        echo "  → Log in to that account in Claude Code, then run: $0 --add-account"
        switch_fail "$target_account"
    fi

    # access token 이 만료된 계정은 옮기기 전에 먼저 갱신해 본다. 갱신이 안 되는(폐기된) 토큰을
    # 맥 동작은 바꾸지 않는다(먼저 갱신하면 쉬는 계정의 5h 창이 시작된다) — Windows 만.
    # 맥은 Windows 만큼 토큰이 자주 폐기되지 않고 폐기 토큰은 후보에서 빠지므로(refresh_revoked) Windows 만 한다.
    if is_windows && (( $(creds_expires_at "$target_creds") <= ( $(date +%s) + 60 ) * 1000 )); then
        ( cmd_refresh "$target_account" ) >&2 || true
        target_creds=$(read_account_credentials "$target_account" "$target_email")
        if (( $(creds_expires_at "$target_creds") <= ( $(date +%s) + 60 ) * 1000 )); then
            echo "Error: Account-$target_account ($target_email) 토큰을 갱신하지 못해 전환하지 않는다 — $0 --relogin $target_account"
            switch_fail "$target_account"
        fi
    fi

    # live 를 건드리기 전에 쓸 것을 모두 만들어 확인한다 — 여기서 멈추면 바뀐 것이 없다.
    # Extract oauthAccount from backup and validate
    local oauth_section
    oauth_section=$(echo "$target_config" | jq '.oauthAccount' 2>/dev/null) || oauth_section=""
    if [[ -z "$oauth_section" || "$oauth_section" == "null" ]]; then
        echo "Error: Invalid oauthAccount in backup"
        switch_fail "$target_account"
    fi
    
    # Merge with current config and validate
    local merged_config
    # approvedAccountMoves: 계정이 바뀌면 떠 있던 세션마다 「This session belongs to another account」
    # 창이 뜬다. 거기서 «don't ask again» 을 고른 것과 같은 키를 관리 중인 계정끼리 모든 방향으로 미리 넣는다.
    # 문서에 없는 내부 키라(2.1.340 실측) 판이 바뀌어 안 먹히면 창이 다시 뜰 뿐이다.
    local moves
    moves=$(jq -c '[.accounts[] | select((.uuid // "") != "" and (.organizationUuid // "") != "")
        | "login:\(.uuid):\(.organizationUuid)"] | unique as $ids
        | [$ids[] as $a | $ids[] as $b | select($a != $b) | {key: "\($a)>\($b)", value: true}] | from_entries' \
        "$SEQUENCE_FILE" 2>/dev/null) || moves='{}'
    [[ -n "$moves" ]] || moves='{}'
    merged_config=$(jq --argjson oauth "$oauth_section" --argjson moves "$moves" \
        '.oauthAccount = $oauth | .approvedAccountMoves = ($moves + (.approvedAccountMoves // {}))' \
        "$(get_claude_config_path)" 2>/dev/null) || merged_config=""
    if [[ -z "$merged_config" ]]; then
        echo "Error: Failed to merge config"
        switch_fail "$target_account"
    fi

    # Step 3: Activate target account. tick 은 ( … ) || true 안이라 set -e 가 꺼져 있다 — 실패를 직접 본다.
    # 토큰과 설정 가운데 하나만 바뀌면 다음 백업이 남의 칸을 가리키므로, 설정을 못 쓰면 토큰을 되돌린다.
    local live_before
    live_before=$(read_live_credential || true)
    # 이 사이에 끊기면 토큰과 설정이 서로 다른 계정이 된다 — 둘을 다 쓸 때까지 신호를 받지 않는다.
    trap '' TERM INT HUP
    if ! write_credentials "$target_creds"; then
        echo "Error: 로그인을 바꾸지 못해 전환하지 않았다."
        switch_fail "$target_account"
    fi
    if ! write_json "$(get_claude_config_path)" "$merged_config"; then
        [[ -z "$live_before" ]] || write_credentials "$live_before" || true
        echo "Error: 설정 파일을 쓰지 못해 전환을 되돌렸다."
        switch_fail "$target_account"
    fi
    
    trap - TERM INT HUP

    # Step 4: Update state
    set_pool_active "$target_account"
    seq_update --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '.lastUpdated = $now'
    acct_unlock "$target_account"
    acct_unlock "switch-$POOL"

    local target_org_uuid target_org_name target_label
    target_org_uuid=$(jq -r --arg num "$target_account" '.accounts[$num].organizationUuid // ""' "$SEQUENCE_FILE")
    target_org_name=$(jq -r --arg num "$target_account" '.accounts[$num].organizationName // ""' "$SEQUENCE_FILE")
    target_label=$(format_org_label "$target_org_name" "$target_org_uuid" "$target_email")

    local from_label
    from_label=$(format_org_label "$current_org_name" "$current_org_uuid" "$current_email")
    notify_switch_macos "${current_email} (${from_label})" "${target_email} (${target_label})"

    echo "Switched to Account-$target_account ($target_email - $target_label)$([[ "$POOL" != "default" ]] && echo " [pool $POOL]")"
    # Display updated account list
    cmd_list
    echo ""
    echo "Please restart Claude Code to use the new authentication."
    echo ""

}

# Refresh the backup slot for the currently-active account from the live state.
# Useful after /login or silent token refresh while staying on the same account.
# Only touches the single slot matched by (accountUuid, organizationUuid);
# other accounts' backups are untouched.
# 백업 칸의 만료된 토큰을 Claude Code 에게 갱신시킨다(--refresh).
#
# ccswitch 는 토큰을 직접 갱신하지 않는다 — 갱신 규칙을 흉내 내다 틀리면 계정이
# 날아간다. 대신 계정마다 임시 설정 폴더(CLAUDE_CONFIG_DIR)에 백업 토큰을 넣고
# `claude doctor` 를 한 번 돌려, Claude Code 가 스스로 갱신하게 한다. 지금 쓰는 세션
# (~/.claude)은 건드리지 않는다.
#
# doctor 는 계정·정책 API 를 조회하면서 토큰을 갱신하고 모델은 부르지 않음 — 5h 창도
# MTD 과금도 없음(Claude Code 2.1.312 실측, 2.1.355 에서도 확인: 만료 직전 3초 만에 갱신).
# 만료가 가까울 때만 갱신한다 — 9분 남았을 때는 하지 않았다(2026-12-22). 그래서 5분 안쪽만 시도한다. 문서화된 동작이 아니라 버전이 바뀌면
# 사라질 수 있음 — 그때는 「토큰이 갱신되지 않음」 실패로 드러남(조용히 틀리지 않음).
# 터칭 모드는 5h 창 시작이 목적이라 `claude -p` 로 모델 호출.
#
# 갱신된 토큰은 프로필 API 로 그 계정 본인 것인지·더 새것인지 확인한 뒤에만 백업
# 칸에 쓰고, 임시 폴더와 그 키체인 항목은 바로 지운다(같은 토큰을 두 곳에 두면 한쪽
# 갱신이 다른 쪽을 무효로 만든다).
#
# 비용: 일반 모드는 없음. 터칭 모드는 계정마다 Haiku 호출 한 번("ok")으로 5h 창 시작.
# 제외: 풀이 지금 쓰는 계정(Claude Code 가 관리), 백업 없는 계정, 아직 5분 이상
# 유효한 토큰(터칭 모드 제외). 인자로 번호를 주면 그 계정만.
# 캐시 기준으로 지금 포화인가(5h 또는 7d 가 100%). 리셋 시각이 지났으면
# 그 창은 이미 롤오버된 것이므로 0 으로 본다 — gather_all_usage 의 보정과 같은 규칙.
# 터칭 모드가 이걸 보는 이유: 포화 계정에 `claude -p` 를 쏘면 통과하지 못하는 게
# 아니라 **extra usage(MTD) 크레딧으로 과금**될 수 있다. 리셋되면 그때 깨우면 된다.
cache_saturated() {
    local n="$1" f five seven five_reset seven_reset now
    f="$USAGE_CACHE_DIR/account-$n"
    [[ -f "$f" ]] || return 1
    five=$(awk '{print $1}' "$f" 2>/dev/null)
    seven=$(awk '{print $2}' "$f" 2>/dev/null)
    five_reset=$(awk '{print $3}' "$f" 2>/dev/null)
    seven_reset=$(awk '{print $4}' "$f" 2>/dev/null)
    now=$(date +%s)
    [[ "$five_reset" =~ ^[0-9]+$ ]] && (( five_reset > 0 && five_reset <= now )) && five=0
    [[ "$seven_reset" =~ ^[0-9]+$ ]] && (( seven_reset > 0 && seven_reset <= now )) && seven=0
    [[ "$five" =~ ^[0-9]+$ ]] && (( five >= 100 )) && return 0
    [[ "$seven" =~ ^[0-9]+$ ]] && (( seven >= 100 )) && return 0
    return 1
}

# 잠금. 갱신(칸의 토큰을 회전시켜 다시 쓰기까지)과 전환(칸을 읽어 live 에 쓰기까지)이 겹치면 세션들이 방금 무효가 된 토큰을 쥐고,
# access 가 끝나는 때 모두 멈춘다. 열쇠는 계정 번호, 또는 switch-<풀>(전환끼리 — 토큰과 설정이 서로 다른 계정이 되지 않게).
# 둘 다 잡을 때는 switch 를 먼저 잡는다. 같은 프로세스가 다시 잡는 것은 된다. 주인이 죽었거나 3분 넘은 잠금은 치운다.
lock_dir() { echo "${BACKUP_DIR:?}/lock.account-${1:?}"; }
lock_stale() { # <폴더>
    local pid
    [[ -d "$1" ]] || return 1
    pid=$(cat "$1/pid" 2>/dev/null || true)
    { [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; } || (( $(date +%s) - $(file_mtime "$1") > 180 ))
}
acct_lock() { # <열쇠> [기다릴 초] → 0 잡음 · 1 남이 쓰는 중 · 2 잠금을 만들 수 없음(디스크)
    local d wait="${2:-0}" start
    d=$(lock_dir "$1"); start=$(date +%s)
    while ! /bin/mkdir "$d" 2>/dev/null; do
        [[ -d "$d" ]] || { [[ -d "$BACKUP_DIR" && -w "$BACKUP_DIR" ]] && /bin/mkdir "$d" 2>/dev/null && break; [[ -d "$d" ]] || return 2; }
        [[ "$(cat "$d/pid" 2>/dev/null || true)" == "$$" ]] && return 0
        if lock_stale "$d"; then
            # 치우는 것도 하나만 한다 — 둘이 함께 치우면 뒤엣것이 새 주인의 잠금을 지워 둘 다 들어간다. 잡은 뒤 다시 본다.
            if /bin/mkdir "$d.break" 2>/dev/null; then
                lock_stale "$d" && rm -rf "$d"
                rmdir "$d.break" 2>/dev/null || true
                continue
            elif (( $(date +%s) - $(file_mtime "$d.break") > 30 )); then
                rmdir "$d.break" 2>/dev/null || true
            fi
        fi
        (( $(date +%s) - start >= wait )) && return 1
        sleep 1
    done
    echo $$ 2>/dev/null > "$d/pid" || { rm -rf "$d"; return 2; }
}
acct_unlock() {
    local d
    d=$(lock_dir "$1")
    [[ "$(cat "$d/pid" 2>/dev/null || true)" == "$$" ]] && rm -rf "$d"
    return 0
}

# 임시 CLAUDE_CONFIG_DIR 에 든 자격증명(키체인이 되면 키체인, 아니면 파일).
read_temp_credential() {
    local v
    v=$(security find-generic-password -s "$(dir_keychain_service "$1")" -a "$USER" -w 2>/dev/null || true)
    [[ -z "$v" && -f "$1/.credentials.json" ]] && v=$(cat "$1/.credentials.json")
    printf '%s' "$v"
}
# 임시 폴더와 그 키체인 항목을 지운다. 갱신 폴더(account 파일이 있음)에 칸보다 새 토큰이 남아 있으면 먼저 칸에 담는다 — 갱신한
# 순간 옛 refresh token 은 죽으므로, 끊긴 갱신(TERM·Ctrl-C·저장 실패)의 새 토큰을 지우면 다시 로그인해야 한다. 못 담으면 남긴다.
drop_temp_login() {
    local D="$1" n="" email="" new
    [[ -n "$D" && -d "$D" ]] || return 0
    if [[ -f "$D/account" ]]; then
        read -r n email < "$D/account" || true
        new=$(read_temp_credential "$D")
        if [[ -n "$email" && "$(jq -r --arg n "$n" '.accounts[$n].email // ""' "$SEQUENCE_FILE" 2>/dev/null)" == "$email" ]] \
           && creds_newer "$new" "$(read_account_credentials "$n" "$email")"; then
            write_account_credentials "$n" "$email" "$new" || return 1
            echo "  Account-$n  끊긴 갱신이 받아 둔 새 토큰을 칸에 담았다" >&2
        fi
    fi
    security delete-generic-password -s "$(dir_keychain_service "$D")" -a "$USER" >/dev/null 2>&1 || true
    rm -rf "$D"
}

cmd_refresh() {
    [[ -f "$SEQUENCE_FILE" ]] || { echo "Error: No accounts are managed yet"; exit 1; }
    local bin now_ms targets=() active n
    bin=$(command -v claude || echo "$HOME/.local/bin/claude")
    now_ms=$(( $(date +%s) * 1000 ))
    active=$(pool_active_accounts)
    # 지금 쓰는 계정을 못 찾으면 멈춘다. 그 계정을 건드리면 쓰고 있는 세션이 흔들린다.
    if [[ "$active" == " " ]]; then
        echo "Error: 지금 쓰는 계정을 확인하지 못해 중단한다."
        exit 1
    fi
    if (( $# > 0 )); then
        targets=("$@")
    else
        targets=($(jq -r '.accounts | keys | map(tonumber) | sort | .[]' "$SEQUENCE_FILE"))
    fi

    local email uuid org creds cfgfile old_exp new_exp D svc out rc new owner first reason stale left note
    local ok=0 fail=0 skip=0
    # REFRESH_DEADLINE(epoch 초)는 tick 의 자동 갱신만 설정. 0 이면 시간 제한 없음.
    local deadline="${REFRESH_DEADLINE:-0}"
    # 중간에 끊긴 이전 실행이 남긴 임시 폴더·키체인 항목을 먼저 치운다. 10분 넘은 것만 — tick(초기화권·cold)과
    # 30분마다 도는 --refresh 가 겹치면, 도는 중인 것의 새 토큰을 지워 그 계정의 로그인이 풀린다.
    for stale in "$BACKUP_DIR"/refresh.*; do
        [[ -d "$stale" && -n "$(/usr/bin/find "$stale" -maxdepth 0 -mmin +10 2>/dev/null)" ]] || continue
        drop_temp_login "$stale" || true
    done
    # 이번 실행이 도중에 끊겨도(Ctrl-C 등) 새 토큰은 칸에 담고, 임시 폴더에는 토큰이 남지 않게.
    REFRESH_TMP=""
    REFRESH_HELD=""
    trap 'drop_temp_login "$REFRESH_TMP"; [[ -z "$REFRESH_HELD" ]] || acct_unlock "$REFRESH_HELD"' EXIT
    # 신호 trap 을 두면 bash 는 도는 명령(doctor)이 끝난 뒤에 받는다. 없으면 곧바로 위 EXIT 로 가, 아직 회전하지 않은 옛 토큰만 보고
    # 폴더를 지운 뒤에 doctor 가 새 토큰을 받아 온다.
    trap 'exit 143' TERM
    trap 'exit 130' INT
    trap 'exit 129' HUP
    for n in "${targets[@]}"; do
        [[ -z "$REFRESH_HELD" ]] || acct_unlock "$REFRESH_HELD"
        REFRESH_HELD=""
        left=0
        if (( deadline > 0 )); then
            left=$(( deadline - $(date +%s) ))
            if (( left < 5 )); then
                echo "  Account-$n  시간 상한 — 다음 시간으로 미룸"; skip=$((skip+1)); continue
            fi
        fi
        email=$(jq -r --arg n "$n" '.accounts[$n].email // ""' "$SEQUENCE_FILE")
        if [[ -z "$email" ]]; then echo "  Account-$n  없는 계정 — 건너뜀"; skip=$((skip+1)); continue; fi
        # 여기서부터 칸에 다시 쓸 때까지 전환이 끼어들지 못하게 잡고, 앞 계정을 갱신하는 사이 전환됐을 수 있으니 다시 본다.
        if ! acct_lock "$n"; then
            echo "  Account-$n  다른 갱신이나 전환이 쓰는 중 — 건너뜀"; skip=$((skip+1)); continue
        fi
        REFRESH_HELD="$n"
        active=$(pool_active_accounts)
        now_ms=$(( $(date +%s) * 1000 ))
        if [[ "$active" == " " ]]; then
            echo "  Account-$n  지금 쓰는 계정을 확인하지 못함 — 건너뜀"; skip=$((skip+1)); continue
        fi
        if [[ "$active" == *" $n "* ]]; then
            echo "  Account-$n  지금 쓰는 계정 — Claude Code 가 직접 갱신하므로 건너뜀"; skip=$((skip+1)); continue
        fi
        creds=$(read_account_credentials "$n" "$email")
        # config 백업은 수백 KB 라 변수로 읽지 않는다 — ${var//…} 치환이 CPU 를 태워
        # 몇 분씩 멈춘다(account_has_backup 과 같은 함정). 파일째 검사·복사한다.
        cfgfile="$BACKUP_DIR/configs/.claude-config-${n}-${email}.json"
        if [[ -z "${creds//[[:space:]]/}" || ! -s "$cfgfile" ]]; then
            echo "  Account-$n  백업 없음 — 재로그인 후 --add-account 필요"; skip=$((skip+1)); continue
        fi
        if refresh_revoked "$creds"; then
            echo "  Account-$n  refresh 토큰이 이미 죽음(지난 갱신 실패) — ccswitch.sh --relogin $n 필요, 건너뜀"
            skip=$((skip+1)); continue
        fi
        old_exp=$(jq -r '.claudeAiOauth.expiresAt // 0' <<<"$creds" 2>/dev/null || echo 0)
        # 터칭 모드(cold 예열)는 토큰이 멀쩡해도 건드린다 — 목적이 갱신이 아니라
        # claude 를 한 번 돌려 5h 창을 시작하는 것이다.
        if [[ "${CCSWITCH_REFRESH_TOUCH:-0}" != 1 ]] && (( old_exp > now_ms + 300000 )); then
            echo "  Account-$n  아직 유효 — 건너뜀"; skip=$((skip+1)); continue
        fi
        if [[ "${CCSWITCH_REFRESH_TOUCH:-0}" == 1 ]] && cache_saturated "$n"; then
            echo "  Account-$n  포화(캐시 기준 5h/7d 100%) — 건너뜀 (깨우면 MTD 과금)"
            skip=$((skip+1)); continue
        fi
        uuid=$(jq -r --arg n "$n" '.accounts[$n].uuid // ""' "$SEQUENCE_FILE")
        org=$(jq -r --arg n "$n" '.accounts[$n].organizationUuid // ""' "$SEQUENCE_FILE")

        # tick 은 set -e 가 꺼진 자리에서 부른다 — 빈 폴더 이름으로 나아가지 않게.
        D=$(mktemp -d "$BACKUP_DIR/refresh.XXXXXX") || { echo "  Account-$n  ❌ 임시 폴더를 만들지 못함"; fail=$((fail+1)); continue; }
        echo "$n $email" > "$D/account"
        REFRESH_TMP="$D"
        svc=$(dir_keychain_service "$D")
        cp "$cfgfile" "$D/.claude.json"
        chmod 600 "$D/.claude.json"
        # Claude Code 와 같은 규칙: 키체인이 되면 키체인, 잠겼으면 파일.
        if ! keychain_put "$svc" "$creds"; then
            printf '%s' "$creds" > "$D/.credentials.json"
            chmod 600 "$D/.credentials.json"
        fi
        # 실패(갱신 불가 등)해도 set -e 로 스크립트가 죽지 않게 rc 를 따로 받는다.
        rc=0
        # tick 안에서도 돌아 그동안 긴급 판정이 밀리므로 짧게 끊는다(doctor 단독 실측 약 0.7초).
        local tmo=30 run=(doctor)
        (( deadline > 0 && left < tmo )) && tmo=$left
        [[ "${CCSWITCH_REFRESH_TOUCH:-0}" == 1 ]] && run=(-p --model haiku "ok")
        out=$(cd "$D" && perl -e 'alarm shift; exec @ARGV' "$tmo" \
            env CLAUDE_CONFIG_DIR="$D" "$bin" "${run[@]}" </dev/null 2>&1) || rc=$?
        new=$(read_temp_credential "$D")

        new_exp=$(jq -r '.claudeAiOauth.expiresAt // 0' <<<"$new" 2>/dev/null || echo 0)
        [[ "$new_exp" =~ ^[0-9]+$ ]] || new_exp=0
        # doctor 는 모델을 부르지 않아 5h 창이 안 열린다. 일반 갱신까지 표시하면 5h 제한이 있는
        # 계정도 다음 조회의 five_hour null 로 「제한 없음」 판정된다.
        if [[ "${CCSWITCH_REFRESH_TOUCH:-0}" == 1 ]] && (( rc == 0 )); then
            mark_five_hour_touched "$n" "$email"
        fi
        owner=""
        if (( new_exp > old_exp )); then
            owner=$(creds_owner "$new")
            if [[ -z "$owner" ]]; then
                sleep 1
                owner=$(creds_owner "$new")
            fi
        fi
        # 주인 조회가 실패(빈 값 — 429·네트워크)해도 저장한다. doctor 는 이 칸의 refresh token
        # 으로 갱신했으므로 주인이 바뀔 수 없고, 갱신 순간 옛 refresh token 은 회전돼 죽는다.
        # 버리면 그 계정은 /login 후 --add-account 말고는 복구 불가. uuid 를 적지 않던 때의 옛 칸도 견줄 수 없으니 저장한다.
        if (( new_exp > old_exp )) && [[ -z "$owner" || -z "$uuid" || "$owner" == "$uuid"$'\t'"$org" ]] \
           && ! write_account_credentials "$n" "$email" "$new"; then
            echo "  Account-$n  ❌ 새 토큰을 저장하지 못함 — $D 에 남겨 두고 다음 갱신 때 다시 담는다 ($email)"
            REFRESH_TMP=""
            fail=$((fail+1)); continue
        elif (( new_exp > old_exp )) && [[ -z "$owner" || -z "$uuid" || "$owner" == "$uuid"$'\t'"$org" ]]; then
            note=""
            [[ -z "$owner" ]] && note=" — 주인 확인 실패(조회 불가), 이 칸에 저장함"
            echo "  Account-$n  ✅ 갱신 ($email, 만료 $(fmt_epoch $((new_exp / 1000)) '+%m-%d %H:%M'))$note"
            ok=$((ok+1))
        elif [[ "${CCSWITCH_REFRESH_TOUCH:-0}" == 1 ]] && (( rc == 0 )) && (( new_exp <= old_exp )); then
            # 토큰은 그대로(아직 유효해 갱신할 필요가 없었다)지만 claude 가 한 번
            # 돌았으니 5h 창은 시작됐다. 터칭의 목적은 이것이라 성공이다.
            echo "  Account-$n  ✅ 터칭 — 5h 클럭 시작 ($email)"
            ok=$((ok+1))
        else
            first=$( { echo "$out" | grep -v '^Warning: no stdin' || true; } | head -1 | cut -c1-70 )
            # doctor 는 refresh 가 거절되면 아무 문구 없이 rc=0 으로 끝나고 자격증명의 토큰을
            # 빈 문자열로 비움(2.1.314 실측). 타임아웃·doctor 동작 변경으로 갱신을 못 한
            # 경우는 토큰이 원래 값 그대로 남아 이것과 구별됨.
            if [[ -n "${new//[[:space:]]/}" && -z "$(jq -r '.claudeAiOauth.refreshToken // ""' <<<"$new" 2>/dev/null)" ]]; then
                reason="refresh 토큰이 이미 죽음(Claude Code 가 자격증명을 비움) — ccswitch.sh --relogin $n 필요"
                first=""
                mark_refresh_dead "$n" "$creds"
            elif [[ "$out" == *"could not be refreshed"* || "$out" == *"/login"* ]]; then
                reason="refresh 토큰이 이미 죽음 — ccswitch.sh --relogin $n 필요"
                # 표·전환 후보가 알도록 남긴다. 「/login」만 보인 경우는 다른 실패일 수 있어 남기지 않는다.
                [[ "$out" == *"could not be refreshed"* ]] && mark_refresh_dead "$n" "$creds"
            elif (( new_exp <= old_exp )); then
                reason="토큰이 갱신되지 않음"
            else
                reason="갱신된 토큰의 주인이 이 계정이 아님 — 저장 안 함"
                rm -f "$D/account"   # 치울 때 칸에 담지 않게
            fi
            echo "  Account-$n  ❌ $reason ($email; rc=$rc; ${first:-출력 없음})"
            fail=$((fail+1))
        fi
        # 칸에 담은 뒤에만 지운다.
        drop_temp_login "$D" || true
        REFRESH_TMP=""
        sleep 1
    done
    [[ -z "$REFRESH_HELD" ]] || acct_unlock "$REFRESH_HELD"
    trap - EXIT TERM INT HUP
    echo
    if [[ "${CCSWITCH_REFRESH_TOUCH:-0}" == 1 ]]; then
        echo "터칭 $ok · 실패 $fail · 건너뜀 $skip"
    else
        echo "갱신 $ok · 실패 $fail · 건너뜀 $skip"
    fi
    # 터칭 모드는 성공 여부를 종료 코드로 돌려준다 — 부른 쪽이 「건드렸으니
    # cold 가 아니다」와 「못 건드렸으니 후보에서 뺀다」를 가른다.
    if [[ "${CCSWITCH_REFRESH_TOUCH:-0}" == 1 ]]; then
        (( ok > 0 ))
    fi
}

# 전환하지 않고 그 계정만 다시 로그인한다(--relogin <num>). refresh 가 죽은 계정
# (--list 의 「refresh 만료」)은 예전엔 그 계정으로 /login → --add-account 를 해야 해서
# 그동안 세션들이 그 계정으로 옮겨졌다. 여기서는 --refresh 처럼 임시 CLAUDE_CONFIG_DIR
# 에서 `claude auth login` 을 돌려(브라우저 로그인) 나온 토큰을, 주인이 그 계정일 때만
# 백업 칸에 쓴다. 세션들이 쓰는 live 로그인은 건드리지 않는다.
cmd_relogin() {
    [[ -f "$SEQUENCE_FILE" ]] || { echo "Error: No accounts are managed yet"; exit 1; }
    local n="${1:-}" email uuid org cfgfile bin D new rc=0 p stale
    [[ "$n" =~ ^[0-9]+$ ]] || { echo "Usage: $0 --relogin <num>"; exit 1; }
    email=$(jq -r --arg n "$n" '.accounts[$n].email // ""' "$SEQUENCE_FILE")
    [[ -n "$email" ]] || { echo "Error: Account-$n 은 없는 계정이다."; exit 1; }
    for p in $(pool_names); do
        if [[ "$(pool_current_account "$p" 2>/dev/null || true)" == "$n" ]]; then
            echo "Error: Account-$n 은 지금 쓰는 계정이다 — 그 세션에서 /login 한다."
            exit 1
        fi
    done
    cfgfile="$BACKUP_DIR/configs/.claude-config-${n}-${email}.json"
    [[ -s "$cfgfile" ]] || { echo "Error: Account-$n 의 설정 백업이 없다 — 그 계정으로 /login 후 --add-account."; exit 1; }
    uuid=$(jq -r --arg n "$n" '.accounts[$n].uuid // ""' "$SEQUENCE_FILE")
    org=$(jq -r --arg n "$n" '.accounts[$n].organizationUuid // ""' "$SEQUENCE_FILE")
    bin=$(command -v claude || echo "$HOME/.local/bin/claude")

    # 이름을 refresh.* 와 가른다 — 30분마다 도는 --refresh 가 찌꺼기로 보고 로그인 도중에 지우지 않게.
    # 한 시간 넘은 것만 — 다른 터미널의 --relogin·--add-login 이 브라우저 로그인을 기다리는 중일 수 있다.
    for stale in "$BACKUP_DIR"/relogin.*; do
        [[ -d "$stale" && -n "$(/usr/bin/find "$stale" -maxdepth 0 -mmin +60 2>/dev/null)" ]] || continue
        drop_temp_login "$stale" || true
    done
    D=$(mktemp -d "$BACKUP_DIR/relogin.XXXXXX")
    REFRESH_TMP="$D"
    trap 'drop_temp_login "$REFRESH_TMP"' EXIT
    cp "$cfgfile" "$D/.claude.json"
    chmod 600 "$D/.claude.json"

    echo "Account-$n ($email) 로 로그인한다 — 브라우저에서 이 계정으로 들어가야 한다."
    (cd "$D" && env CLAUDE_CONFIG_DIR="$D" "$bin" auth login --email "$email") || rc=$?
    new=$(read_temp_credential "$D")
    relogin_store "$n" "$email" "$uuid" "$org" "$new" "$rc" || exit 1
}

# 새 계정을 지금 계정은 그대로 둔 채 추가한다(--add-login <email>). --relogin 과 같은 임시
# CLAUDE_CONFIG_DIR 에서 로그인하고, 나온 토큰·oauthAccount 를 새 번호로 등록한다. 지금 세션에서
# /login 으로 계정을 바꾼 뒤 --add-account 하면 그 /login 이 원래 계정의 refresh token 을 폐기해
# 백업 칸에 죽은 토큰이 남는다(2026-11-27 Windows: 전환하자마자 모든 세션 「Login expired」).
cmd_add_login() {
    setup_directories
    init_sequence_file
    local want="${1:-}" bin D svc new rc=0 cfg email uuid org oname n label
    [[ "$want" == *@* ]] || { echo "Usage: $0 --add-login <email>"; exit 1; }
    bin=$(command -v claude || echo "$HOME/.local/bin/claude")
    D=$(mktemp -d "$BACKUP_DIR/relogin.XXXXXX")
    REFRESH_TMP="$D"
    trap 'drop_temp_login "$REFRESH_TMP"' EXIT
    svc=$(dir_keychain_service "$D")
    echo '{}' > "$D/.claude.json"
    chmod 600 "$D/.claude.json"

    echo "$want 로 로그인한다 — 브라우저에서 이 계정으로 들어가야 한다. 지금 계정·세션은 그대로다."
    (cd "$D" && env CLAUDE_CONFIG_DIR="$D" "$bin" auth login --email "$want") || rc=$?
    new=$(security find-generic-password -s "$svc" -a "$USER" -w 2>/dev/null || true)
    [[ -z "$new" && -f "$D/.credentials.json" ]] && new=$(cat "$D/.credentials.json")
    cfg=$(jq '{oauthAccount}' "$D/.claude.json" 2>/dev/null || true)
    security delete-generic-password -s "$svc" -a "$USER" >/dev/null 2>&1 || true
    rm -rf "$D"
    REFRESH_TMP=""
    trap - EXIT

    IFS=$'\t' read -r email uuid org oname < <(jq -r '[.oauthAccount.emailAddress // "", .oauthAccount.accountUuid // "",
        .oauthAccount.organizationUuid // "", .oauthAccount.organizationName // ""] | @tsv' <<<"$cfg" 2>/dev/null || printf '\t\t\t\n')
    if [[ -z "${new//[[:space:]]/}" || -z "$email" || -z "$uuid" ]]; then
        echo "❌ 로그인 결과를 받지 못했다 (rc=$rc)."; exit 1
    fi
    # 브라우저에서 다른 계정으로 들어가면 그 계정이 대신 등록된다 — 적은 메일과 다르면 저장하지 않는다.
    if [[ "$(tr '[:upper:]' '[:lower:]' <<<"$email")" != "$(tr '[:upper:]' '[:lower:]' <<<"$want")" ]]; then
        echo "❌ 브라우저에서 $want 가 아닌 $email 로 로그인했다 — 저장하지 않았다. 브라우저에서 계정을 바꿔 다시 한다."; exit 1
    fi
    if [[ "$(creds_owner "$new")" != "$uuid"$'\t'"$org" ]]; then
        echo "❌ 받은 토큰의 주인이 $email 이 아니다 — 저장하지 않았다."; exit 1
    fi
    if account_exists "$email" "$org"; then
        echo "$email 은 이미 등록된 계정이다 — 토큰만 새로 하려면 --relogin <번호>."; exit 1
    fi
    n=$(get_next_account_number)
    write_account_credentials "$n" "$email" "$new" || exit 1
    write_account_config "$n" "$email" "$cfg"
    seq_update --arg num "$n" --arg email "$email" --arg uuid "$uuid" --arg ou "$org" --arg on "$oname" \
        --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
        .accounts[$num] = {email: $email, uuid: $uuid, organizationUuid: $ou, organizationName: $on, added: $now} |
        .sequence += [$num | tonumber] | .lastUpdated = $now'
    label=$(format_org_label "$oname" "$org" "$email")
    echo "✅ Added Account $n: $email ($label) — 지금 계정은 그대로다."
}

# 다시 로그인해 받은 토큰을 확인하고 백업 칸에 저장한다(--relogin · 텔레그램 공용).
# 토큰 주인이 그 계정일 때만 쓰고, 받은 토큰으로 사용량도 바로 받는다. 실패면 1.
relogin_store() {
    local n="$1" email="$2" uuid="$3" org="$4" new="$5" rc="$6" owner
    if [[ -z "${new//[[:space:]]/}" ]]; then
        echo "❌ 로그인 토큰을 받지 못했다 (rc=$rc)."
        return 1
    fi
    # 프로필 조회는 잠깐 막히기도 한다(429·네트워크) — 방금 한 로그인을 그것 때문에 버리지 않게 몇 번 묻는다.
    local try
    for try in 1 2 3 4; do
        owner=$(creds_owner "$new")
        [[ -n "$owner" ]] && break
        sleep $(( try * 2 ))
    done
    if [[ -z "$owner" ]]; then
        echo "❌ 토큰 주인을 확인하지 못했다(프로필 조회 실패) — 저장하지 않았다. 잠시 뒤 다시 로그인한다."
        return 1
    fi
    if [[ "$owner" != "$uuid"$'\t'"$org" ]]; then
        echo "❌ 로그인한 계정이 Account-$n ($email) 이 아니다 — 저장하지 않았다. 브라우저에서 계정을 바꿔 다시 한다."
        return 1
    fi
    # 도는 갱신이 끝나기를 기다려, 옛 토큰을 갱신한 값이 이 로그인을 덮지 않게 한다. 못 잡아도 저장은 한다.
    local locked=0
    acct_lock "$n" 60 && locked=1
    if ! write_account_credentials "$n" "$email" "$new"; then
        (( locked == 0 )) || acct_unlock "$n"
        echo "❌ Account-$n ($email) 의 토큰을 저장하지 못했다 — 디스크와 키체인을 확인하고 다시 로그인한다."
        return 1
    fi
    (( locked == 0 )) || acct_unlock "$n"
    rm -f "$LOGIN_EXPIRY_DIR/account-$n"   # 옛 로그인의 만료 시각 — 다음 조회가 새것으로 채운다
    echo "✅ Account-$n ($email) 다시 로그인됨 — 백업 칸에 저장. 지금 세션들은 그대로다."
    # 받은 토큰으로 사용량도 바로 받는다 — 캐시에 들어가 표·picker 가 정각 조회를 기다리지 않는다.
    local u f s fr sr five_txt seven_txt
    if u=$(fetch_account_utilization "$n" "$email" "$new" 2>/dev/null); then
        read -r f s fr sr _ <<<"$u"
        five_txt="5h 창 없음"
        (( fr > 0 )) && five_txt="5h ${f}% (리셋 $(fmt_epoch "$fr" '+%H:%M'))"
        seven_txt="7d ${s}%"
        (( sr > 0 )) && seven_txt+=" (리셋 $(fmt_epoch "$sr" '+%m-%d %H:%M'))"
        echo "   사용량: $five_txt · $seven_txt"
    else
        echo "   사용량은 받지 못했다 — 다음 조회 때 채워진다."
    fi
}

# ── 텔레그램으로 다시 로그인 (선택) ──────────────────────────────────────────
# 로그인(refresh)은 28일마다 다시 해야 한다(써도 늘지 않는다). 맥 앞에 앉아 --relogin 을 치는
# 대신, 그 맥이 로그인을 띄워 둔 채 링크를 텔레그램으로 보내고, 폰에서 로그인해 받은 코드를
# 답장하면 그 로그인에 넣는다. 코드는 그 로그인(PKCE)에만 맞고 한 번 쓰면 끝이라 텔레그램에
# 남아도 다른 곳에서 못 쓴다. 토큰 주인이 그 계정인지는 relogin_store 가 다시 확인한다.
#   켜기: sequence.json .settings.telegram = {"name": "<이 맥 이름>"}
#         답장을 받는 맥 하나(봇 하나에 받는 곳은 하나여야 한다)는 "hub": {"<맥 이름>": "<ssh 주소>"} 도 적는다.
#   봇:   환경변수 CCSWITCH_TELEGRAM_BOT_TOKEN · CCSWITCH_TELEGRAM_CHAT_ID (이름은 .settings.telegram 의
#         tokenVar·chatVar 로 바꿀 수 있다). 환경에 없으면 ~/.envrc 를 읽는다(LaunchAgent 는 envrc 를 안 읽는다).
#         값을 다른 파일에 옮겨 적지 않는다.
# 계정마다 기다리는 로그인은 하나 — 폴더 relogin-tg.<번호>, tmux 세션 ccswitch-relogin-<번호>.
# 이름을 relogin.* 와 가른다: cmd_relogin 의 찌꺼기 청소가 기다리는 로그인을 지우지 않게.
readonly RELOGIN_TG_PREFIX="$BACKUP_DIR/relogin-tg."
# 답이 없으면 이만큼 뒤 닫고 다시 보낸다.
readonly RELOGIN_TG_MAX_AGE=$(( 12 * 3600 ))
# 만료 이만큼 전부터 링크를 보낸다 — 표·알림의 경고(RELOGIN_WARN_HOURS, 24)보다 일찍. 같으면 매시 점검을
# 기다리는 동안 경고가 먼저 보였다(2026-12-01 m3 6번: 23h36m 남았다는 경고를 봤는데 링크는 아직).
readonly RELOGIN_TG_AHEAD_HOURS=48

tg_enabled() {
    [[ -f "$SEQUENCE_FILE" ]] && jq -e '.settings.telegram | type == "object"' "$SEQUENCE_FILE" >/dev/null 2>&1
}

tg_name() {
    local name
    name=$(jq -r '.settings.telegram.name // empty' "$SEQUENCE_FILE" 2>/dev/null || true)
    echo "${name:-$(hostname -s)}"
}

TG_TOKEN="" TG_CHAT=""
tg_load() {
    [[ -n "$TG_TOKEN" && -n "$TG_CHAT" ]] && return 0
    local tv cv pair
    tv=$(jq -r '.settings.telegram.tokenVar // "CCSWITCH_TELEGRAM_BOT_TOKEN"' "$SEQUENCE_FILE" 2>/dev/null || echo CCSWITCH_TELEGRAM_BOT_TOKEN)
    cv=$(jq -r '.settings.telegram.chatVar // "CCSWITCH_TELEGRAM_CHAT_ID"' "$SEQUENCE_FILE" 2>/dev/null || echo CCSWITCH_TELEGRAM_CHAT_ID)
    [[ "$tv" =~ ^[A-Za-z_][A-Za-z0-9_]*$ && "$cv" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    TG_TOKEN="${!tv:-}"
    TG_CHAT="${!cv:-}"
    if [[ -z "$TG_TOKEN" || -z "$TG_CHAT" ]] && [[ -f "$HOME/.envrc" ]]; then
        pair=$(set +eu; source "$HOME/.envrc" >/dev/null 2>&1; printf '%s\x1f%s' "${!tv:-}" "${!cv:-}")
        TG_TOKEN="${pair%%$'\x1f'*}"
        TG_CHAT="${pair#*$'\x1f'}"
    fi
    [[ -n "$TG_TOKEN" && -n "$TG_CHAT" ]]
}

# 토큰이 명령줄(ps)에 드러나지 않게 주소를 curl 설정으로 stdin 에 넘긴다. 나머지 인자는 curl 로.
tg_api() {
    local method="$1"
    shift
    tg_load || return 1
    printf 'url = "https://api.telegram.org/bot%s/%s"\n' "$TG_TOKEN" "$method" | curl -sS -m 40 -K - "$@"
}

# $1 = 글, $2 = 답장할 message_id(선택). 보낸 message_id 를 찍는다.
tg_send() {
    tg_load || return 1
    local args=(--data-urlencode "chat_id=$TG_CHAT" --data-urlencode "text=$1" --data-urlencode "disable_web_page_preview=true")
    [[ -n "${2:-}" ]] && args+=(--data-urlencode "reply_to_message_id=$2")
    # 텔레그램은 거절(429·400)할 때도 JSON 으로 답한다 — 글 번호가 없으면 실패로 친다.
    local mid
    mid=$(tg_api sendMessage "${args[@]}" | jq -r '.result.message_id // empty') || return 1
    [[ -n "$mid" ]] && echo "$mid"
}

# 메시지에 이모지 반응을 단다(바꾼다). 봇이 쓸 수 있는 반응 이모지만 된다(👀 👍 👎 …).
tg_react() {
    [[ "${1:-}" =~ ^[0-9]+$ ]] || return 0
    tg_load || return 1
    tg_api setMessageReaction --data-urlencode "chat_id=$TG_CHAT" --data-urlencode "message_id=$1" \
        --data-urlencode "reaction=[{\"type\":\"emoji\",\"emoji\":\"$2\"}]" >/dev/null 2>&1 || true
}

find_tmux() {
    local t
    for t in "$(command -v tmux 2>/dev/null || true)" "/etc/profiles/per-user/$USER/bin/tmux" \
             /run/current-system/sw/bin/tmux "$HOME/.nix-profile/bin/tmux" /opt/homebrew/bin/tmux /usr/local/bin/tmux; do
        [[ -n "$t" && -x "$t" ]] && { echo "$t"; return 0; }
    done
    return 1
}

relogin_tg_session() { echo "ccswitch-relogin-$1"; }

# 계정 N 의 로그인이 아직 코드를 기다리나.
relogin_tg_alive() {
    local T
    [[ -p "${RELOGIN_TG_PREFIX}$1/in" ]] || return 1
    T=$(find_tmux) || return 1
    "$T" has-session -t "=$(relogin_tg_session "$1")" 2>/dev/null
}

# $2 = keep-session 이면 tmux 세션은 두고 폴더·임시 키체인만 지운다 — 세션 안에서 부를 때(자기 세션을 닫으면 그 자리에서 죽는다).
relogin_tg_cleanup() {
    local n="$1" D="${RELOGIN_TG_PREFIX}$1" T
    if [[ "${2:-}" != "keep-session" ]]; then
        T=$(find_tmux 2>/dev/null) && "$T" kill-session -t "=$(relogin_tg_session "$n")" >/dev/null 2>&1 || true
    fi
    security delete-generic-password -s "$(dir_keychain_service "$D")" -a "$USER" >/dev/null 2>&1 || true
    rm -rf "$D"
}

# 계정 N 의 로그인을 tmux 안에 띄우고(코드를 기다린다) 로그인 링크를 찍는다. 화면이 있는 맥에서
# 탭이 뜨지 않게 가짜 open 을 PATH 앞에 둔다 — 그러면 claude 는 「브라우저가 안 열렸으면」 링크를
# 찍는데, 그 링크는 로그인 뒤 코드를 보여 주는 쪽이라 폰에서 열면 된다.
# tmux 인 까닭: tick(LaunchAgent)이 끝나도 로그인이 살아 있어야 하고, 키체인을 쓸 수 있는 화면
# 세션 쪽 서버에서 돌아야 한다(ssh 로 부를 때도 이미 떠 있는 그 서버에 붙는다).
relogin_tg_start() {
    local n="$1" email cfgfile D T url i
    email=$(jq -r --arg n "$n" '.accounts[$n].email // ""' "$SEQUENCE_FILE")
    [[ -n "$email" ]] || { echo "Account-$n 은 없는 계정이다." >&2; return 1; }
    cfgfile="$BACKUP_DIR/configs/.claude-config-${n}-${email}.json"
    [[ -s "$cfgfile" ]] || { echo "Account-$n 의 설정 백업이 없다." >&2; return 1; }
    T=$(find_tmux) || { echo "tmux 가 없다." >&2; return 1; }
    D="${RELOGIN_TG_PREFIX}$n"
    relogin_tg_cleanup "$n"
    mkdir -p "$D/bin" && chmod 700 "$D"
    cp "$cfgfile" "$D/.claude.json"
    chmod 600 "$D/.claude.json"
    printf '#!/bin/sh\nexit 0\n' > "$D/bin/open"
    chmod +x "$D/bin/open"
    mkfifo "$D/in"
    date +%s > "$D/started"
    "$T" new-session -d -s "$(relogin_tg_session "$n")" \
        "$(printf '%q ' "$(resolve_modern_bash)" "$(cron_script_path)" --relogin-tg-run "$n")"
    for i in $(seq 1 40); do
        url=$(grep -aoE 'https://[^[:space:][:cntrl:]]+' "$D/out" 2>/dev/null | head -1 || true)
        [[ -n "$url" ]] && break
        sleep 0.5
    done
    if [[ -z "$url" ]]; then
        echo "로그인 링크를 받지 못했다." >&2
        relogin_tg_cleanup "$n"
        return 1
    fi
    echo "$url"
}

# tmux 안에서 돈다(--relogin-tg-run). 코드가 FIFO 로 들어오면 로그인이 끝나고, 결과를 파일에 남긴다 —
# 코드를 넣은 쪽(--relogin-tg-code)이 그 결과를 읽어 hub 로 돌려준다. 이 맥은 봇을 몰라도 된다.
cmd_relogin_tg_run() {
    local n="$1" D="${RELOGIN_TG_PREFIX}$1" email uuid org bin rc=0 new msg svc
    email=$(jq -r --arg n "$n" '.accounts[$n].email // ""' "$SEQUENCE_FILE")
    uuid=$(jq -r --arg n "$n" '.accounts[$n].uuid // ""' "$SEQUENCE_FILE")
    org=$(jq -r --arg n "$n" '.accounts[$n].organizationUuid // ""' "$SEQUENCE_FILE")
    bin=$(command -v claude || echo "$HOME/.local/bin/claude")
    svc=$(dir_keychain_service "$D")
    # 읽기·쓰기로 열어 둔다 — 코드를 넣기 전에 EOF 가 되지 않고, 넣는 쪽도 막히지 않는다.
    exec 3<>"$D/in"
    (cd "$D" && env PATH="$D/bin:$PATH" CLAUDE_CONFIG_DIR="$D" "$bin" auth login --email "$email") <&3 > "$D/out" 2>&1 || rc=$?
    # 코드를 받은 적이 없으면 claude 가 스스로 끝난 것(시간 초과 등)이다 — 조용히 닫고 다음 점검이 다시 보낸다.
    if [[ -f "$D/code-sent" ]]; then
        new=$(security find-generic-password -s "$svc" -a "$USER" -w 2>/dev/null || true)
        [[ -z "$new" && -f "$D/.credentials.json" ]] && new=$(cat "$D/.credentials.json")
        msg=$(relogin_store "$n" "$email" "$uuid" "$org" "$new" "$rc" 2>&1) || true
        printf '%s\n' "$msg" > "${RELOGIN_TG_PREFIX}result.$n"
        # tmux 세션의 출력은 남지 않으니 결과를 파일에 적는다(토큰·코드는 적지 않는다).
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Account-$n ${msg%%$'\n'*}" >> "$BACKUP_DIR/relogin-tg.log"
    fi
    relogin_tg_cleanup "$n" keep-session
}

# 계정 N 의 조직을 「개인/단체 — 「이름」」으로. 같은 메일이 개인·단체 두 조직에 있을 수 있어서
# (예: me@example.com 이 개인 Max 와 회사 단체 둘 다) 로그인 때 고를 조직을 밝힌다.
# 종류(organizationType)가 비어 있는 설정이 있어 그때는 이름이 「메일's Organization」인지로 가른다.
account_org_kind() {
    local n="$1" email="$2" name type
    name=$(jq -r --arg n "$n" '.accounts[$n].organizationName // ""' "$SEQUENCE_FILE")
    type=$(jq -r '.oauthAccount.organizationType // ""' "$BACKUP_DIR/configs/.claude-config-${n}-${email}.json" 2>/dev/null || true)
    case "$type" in
        *team*|*enterprise*) echo "단체 — 「${name:-?}」" ;;
        claude_max|claude_pro) echo "개인 — 「${name:-$email}」" ;;
        *)
            if [[ -z "$name" || "$name" == "$email's Organization" ]]; then echo "개인 — 「${name:-$email}」"
            else echo "단체 — 「$name」"; fi
            ;;
    esac
}

# 이 맥의 계정 가운데 다시 로그인 링크를 텔레그램 말고 다른 도구(슬랙 봇 등)가 보내는 계정인가.
# 이 맥의 sequence.json .settings.reloginElsewhere 에 메일 꼴(glob)을 적는다. 예: ["*@example.com"].
# hub 가 부르는 기본 --relogin-tg-prepare·--relogin-tg-pending 은 이 계정을 건너뛰고, --elsewhere 를 붙이면 이 계정만 본다.
# 그래서 한 계정이 두 길로 가지 않는다. 설정이 없으면 예전과 같다(모두 텔레그램 쪽).
relogin_elsewhere() {
    local email="$1" g
    while IFS= read -r g; do
        [[ -n "$g" && "$email" == $g ]] && return 0
    done < <(jq -r '.settings.reloginElsewhere // [] | .[]? | strings' "$SEQUENCE_FILE" 2>/dev/null)
    return 1
}

# 이 맥에서 다시 로그인이 필요한 계정의 로그인을 띄우고, 계정마다 한 줄씩 찍는다(--relogin-tg-prepare [번호] [--elsewhere]).
#   번호<US>메일<US>조직<US>상태<US>링크      — hub 가 이것으로 메시지를 만든다.
# 번호를 주면 그 계정만(이미 기다리는 로그인이 있어도 새로 띄운다). 안 주면 RELOGIN_TG_AHEAD_HOURS 안에 만료되거나 죽은
# 로그인(지금 쓰는 계정 제외 — 그 로그인은 세션이 쓰는 중이라, 죽으면 tick 이 옮기고 그 뒤에 잡힌다)을
# 찾되, 기다리는 로그인이 살아 있거나 같은 토큰에 RELOGIN_TG_MAX_AGE 안에 보낸 계정은 건너뛴다.
# 로그인은 키체인을 쓸 수 있는 화면 세션의 tmux 서버에서 돌아야 한다 — ssh 로 불렸는데 tmux 서버가
# 없으면(새로 띄우면 ssh 세션 쪽이라 키체인이 잠김) 아무것도 하지 않는다.
cmd_relogin_tg_prepare() {
    local only="" elsewhere=0 n email cred refresh_ms live=" " p sent_hash sent_at started now url state when T
    while (( $# )); do
        case "$1" in
            --elsewhere) elsewhere=1 ;;
            "") ;;
            *) only="$1" ;;
        esac
        shift
    done
    T=$(find_tmux) || { echo "tmux 가 없다." >&2; return 1; }
    if [[ -n "${SSH_CONNECTION:-}" ]] && ! "$T" ls >/dev/null 2>&1; then
        echo "화면 세션의 tmux 서버가 없다 — 키체인을 못 쓰므로 건너뛴다." >&2
        return 1
    fi
    now=$(date +%s)
    for p in $(pool_names); do live+="$(pool_current_account "$p" 2>/dev/null || true) "; done
    for n in $(jq -r '.accounts | keys | map(tonumber) | sort | .[]' "$SEQUENCE_FILE"); do
        [[ -n "$only" && "$n" != "$only" ]] && continue
        email=$(jq -r --arg n "$n" '.accounts[$n].email // ""' "$SEQUENCE_FILE")
        [[ -s "$BACKUP_DIR/configs/.claude-config-${n}-${email}.json" ]] || continue
        if relogin_elsewhere "$email"; then
            if [[ "$elsewhere" != 1 ]]; then
                [[ -n "$only" ]] && echo "계정 $n 은 .settings.reloginElsewhere 라 다른 도구가 보낸다 — 건너뛴다." >&2
                continue
            fi
        elif [[ "$elsewhere" == 1 ]]; then
            continue
        fi
        cred=$(read_account_credentials "$n" "$email")
        refresh_ms=$(jq -r '.claudeAiOauth.refreshTokenExpiresAt // 0' <<<"$cred" 2>/dev/null || echo 0)
        [[ "$refresh_ms" =~ ^[0-9]+$ ]] || refresh_ms=0
        if [[ -z "$only" ]]; then
            [[ "$live" == *" $n "* ]] && continue
            if ! refresh_revoked "$cred" && ! (( refresh_ms > 0 && refresh_ms / 1000 - now <= RELOGIN_TG_AHEAD_HOURS * 3600 )); then
                continue
            fi
            if relogin_tg_alive "$n"; then
                read -r started < "${RELOGIN_TG_PREFIX}$n/started" 2>/dev/null || started=0
                (( now - started < RELOGIN_TG_MAX_AGE )) && continue
            fi
            sent_hash="" sent_at=0
            [[ -f "$BACKUP_DIR/relogin-tg-sent/account-$n" ]] && read -r sent_hash sent_at < "$BACKUP_DIR/relogin-tg-sent/account-$n"
            [[ "$sent_hash" == "$(refresh_token_hash "$cred")" && "$sent_at" =~ ^[0-9]+$ ]] \
                && (( now - sent_at < RELOGIN_TG_MAX_AGE )) && continue
        fi
        url=$(relogin_tg_start "$n") || continue
        if refresh_revoked "$cred"; then
            state="로그인이 무효가 되었습니다."
        elif (( refresh_ms > 0 )); then
            when=$(fmt_epoch "$(( refresh_ms / 1000 ))" '+%m-%d %H:%M')
            if (( refresh_ms / 1000 <= now )); then state="로그인이 $when 에 만료되었습니다."
            else state="로그인이 $when 에 만료됩니다."; fi
        else
            state="다시 로그인이 필요합니다."
        fi
        mkdir -p "$BACKUP_DIR/relogin-tg-sent"
        echo "$(refresh_token_hash "$cred") $now" > "$BACKUP_DIR/relogin-tg-sent/account-$n"
        printf '%s\x1f%s\x1f%s\x1f%s\x1f%s\n' "$n" "$email" "$(account_org_kind "$n" "$email")" "$state" "$url"
    done
}

# hub: 이 계정의 다시 로그인을 다른 도구가 메일 코드로 스스로 끝내는가(hub 의 .settings.telegram.autoRelogin 메일 꼴, glob).
# 그런 계정은 링크 대신 「자동으로 다시 로그인하겠습니다」 한 줄만 보낸다 — 그 도구가 같은 로그인(relogin-tg.<번호>/out 의 링크)을
# 끝내고 이 글에 결과를 답글로 단다(실패하면 그 답글에 링크를 붙인다). 설정이 없으면 예전과 같다.
relogin_tg_auto() {
    local email="$1" g
    while IFS= read -r g; do
        [[ -n "$g" && "$email" == $g ]] && return 0
    done < <(jq -r '.settings.telegram.autoRelogin // [] | .[]? | strings' "$SEQUENCE_FILE" 2>/dev/null)
    return 1
}

# hub: 맥 이름의 다시 로그인을 띄우고 링크를 텔레그램으로 보낸다. $2 = 번호(없으면 그 맥의 필요한 계정 전부).
relogin_tg_send() {
    local name="$1" only="${2:-}" host lines n email org state url mid text
    tg_load || { echo "텔레그램 봇 설정이 없다(.settings.telegram 의 tokenVar·chatVar 변수)." >&2; return 1; }
    host=$(relogin_tg_host "$name")
    if [[ "$name" != "$(tg_name)" && -z "$host" ]]; then
        echo "[$name] 은 hub 에 없는 맥이다." >&2
        return 1
    fi
    lines=$(relogin_tg_on "$host" --relogin-tg-prepare $only </dev/null 2>/dev/null) || return 1
    while IFS=$'\x1f' read -r n email org state url; do
        [[ "$n" =~ ^[0-9]+$ && -n "$url" ]] || continue
        if relogin_tg_auto "$email"; then
            text="🔑 [$name · $n] $email
$state 자동으로 다시 로그인하겠습니다."
        else
            text="🔑 [$name · $n] $email
조직: $org
$state
① 아래 링크를 열어 이 계정으로 로그인해 주세요. 조직을 고르라고 하면 위 조직을 고르세요.
② 나온 코드를 복사해 이 메시지에 답장으로 보내 주세요.
$url"
        fi
        mid=$(tg_send "$text") || true
        if [[ -n "$mid" ]]; then
            # 답장이 아닌 코드가 와도 그 링크 메시지에 반응을 달 수 있게 번호를 남긴다.
            mkdir -p "$BACKUP_DIR/relogin-tg-msg"
            echo "$mid" > "$BACKUP_DIR/relogin-tg-msg/$name-$n"
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] relogin link → [$name · $n] $email"
        fi
    done <<<"$lines"
}

# stdin 의 코드를 계정 N 의 기다리는 로그인에 넣고(--relogin-tg-code <번호> [--elsewhere]), 로그인이 끝나 결과가 나오면 찍는다.
# 기다리는 로그인이 없으면 1, 코드는 넣었는데 결과가 RELOGIN_TG_RESULT_WAIT 안에 안 나오면 2.
# reloginElsewhere 계정은 --elsewhere 로만 넣는다 — 기본(hub)으로 오면 3. 텔레그램에 남은 옛 링크에 답한 코드가
# 다른 도구가 띄운 로그인을 깨뜨리지 않게. 반대로 --elsewhere 인데 그 계정이 아니면 1.
readonly RELOGIN_TG_RESULT_WAIT=90
cmd_relogin_tg_code() {
    local n="$1" D="${RELOGIN_TG_PREFIX}$1" R="${RELOGIN_TG_PREFIX}result.$1" code w i email mine=0
    email=$(jq -r --arg n "$n" '.accounts[$n].email // ""' "$SEQUENCE_FILE" 2>/dev/null || true)
    if relogin_elsewhere "$email"; then mine=1; fi
    if [[ "${2:-}" == --elsewhere ]]; then
        [[ "$mine" == 1 ]] || return 1
    elif [[ "$mine" == 1 ]]; then
        return 3
    fi
    IFS= read -r code || true
    [[ -n "$code" ]] || return 1
    relogin_tg_alive "$n" || return 1
    rm -f "$R"
    touch "$D/code-sent"
    ( printf '%s\n' "$code" > "$D/in" ) &
    w=$!
    for i in $(seq 1 10); do
        kill -0 "$w" 2>/dev/null || break
        sleep 0.5
    done
    if kill -0 "$w" 2>/dev/null; then
        kill "$w" 2>/dev/null || true
        rm -f "$D/code-sent"
        return 1
    fi
    for i in $(seq 1 $(( RELOGIN_TG_RESULT_WAIT * 2 ))); do
        if [[ -s "$R" ]]; then
            cat "$R"
            rm -f "$R"
            return 0
        fi
        sleep 0.5
    done
    return 2
}

# 코드를 기다리는 계정 번호들(--relogin-tg-pending [--elsewhere]). reloginElsewhere 계정은 --elsewhere 일 때만.
relogin_tg_pending() {
    local d n email mine want=0
    [[ "${1:-}" == --elsewhere ]] && want=1
    for d in "${RELOGIN_TG_PREFIX}"*; do
        [[ -d "$d" ]] || continue
        n="${d##*.}"
        email=$(jq -r --arg n "$n" '.accounts[$n].email // ""' "$SEQUENCE_FILE" 2>/dev/null || true)
        mine=0
        if relogin_elsewhere "$email"; then mine=1; fi
        [[ "$mine" == "$want" ]] || continue
        relogin_tg_alive "$n" && echo "$n"
    done
    return 0
}

tg_is_hub() {
    tg_enabled && jq -e '.settings.telegram.hub | type == "object"' "$SEQUENCE_FILE" >/dev/null 2>&1
}

# hub 의 맥 이름들(자기 자신 먼저).
tg_machines() {
    tg_name
    jq -r '.settings.telegram.hub | keys[]' "$SEQUENCE_FILE" 2>/dev/null || true
}

# hub, 매시: 모든 맥(닿는 것만)에서 다시 로그인이 필요한 계정의 링크를 보낸다.
relogin_tg_scan() {
    tg_is_hub && tg_load || return 0
    local m
    for m in $(tg_machines); do
        relogin_tg_send "$m" || true
        [[ "$m" == "$(tg_name)" ]] || reset_claims_forward "$m" || true
    done
}

# hub: 그 맥이 쓴 초기화권 기록(아직 안 알린 것)을 텔레그램으로 보낸다. 자기 것은 매분, 다른 맥은 매시.
reset_claims_forward() {
    local name="$1" host lines line
    host=$(relogin_tg_host "$name")
    if [[ -z "$host" ]]; then
        lines=$(reset_claims_new 2>/dev/null) || return 0
    else
        lines=$(relogin_tg_on "$host" --reset-claims-new </dev/null 2>/dev/null) || return 0
    fi
    # 부르는 순간 「알림」 으로 표시되므로, 못 보낸 것은 적어 두었다가 다음 분에 다시 보낸다.
    local queue="$BACKUP_DIR/reset-claims.unsent" waiting="" unsent=""
    [[ -s "$queue" ]] && waiting=$(cat "$queue")
    [[ -n "$waiting$lines" ]] || return 0
    [[ -n "$lines" ]] && lines=$(sed "s/^/[$name] /" <<<"$lines")
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        tg_send "$line" >/dev/null || unsent+="$line"$'\n'
    done <<<"$waiting"$'\n'"$lines"
    printf '%s' "$unsent" > "$queue"
}

# hub 에서만: 텔레그램 답장을 읽어 코드를 그 맥의 기다리는 로그인에 넣는다.
# 답장이 아니어도 기다리는 로그인이 하나뿐이면 그쪽으로 간다. $1 = 오래 기다리기(초).
# 다른 도구가 이 봇으로 물어 둔 것이 있으면(tg-ask/open 파일) 그 대화에 온 글을 원문 그대로 tg-ask/replies.jsonl 에 남기고 👀 를 단다.
# getUpdates 는 한 곳에서만 부를 수 있어, 여기서 남기지 않으면 답을 읽을 길이 없다. 로그인 코드 꼴(긴 한 덩어리)은 남기지 않는다.
# 파일이 없으면 아무것도 하지 않는다.
tg_ask_keep() {
    local dir="$BACKUP_DIR/tg-ask" lines line
    [[ -f "$dir/open" ]] || return 0
    lines=$(jq -c --arg chat "$TG_CHAT" '.result[]? | .message | select((.chat.id | tostring) == $chat)
        | select((.text // "") | gsub("\\s"; "") | test("^[A-Za-z0-9_#.-]{20,}$") | not)
        | {id: .message_id, date, reply_to: (.reply_to_message.message_id // null), text: (.text // .caption // "(글이 아닌 것)")}' <<<"$1" 2>/dev/null) || return 0
    [[ -n "$lines" ]] || return 0
    ( umask 077; printf '%s\n' "$lines" >> "$dir/replies.jsonl" )
    while IFS= read -r line; do tg_react "$(jq -r .id <<<"$line")" "👀"; done <<<"$lines"
}

relogin_tg_poll() {
    tg_is_hub && tg_load || return 0
    local off_file="$BACKUP_DIR/telegram-offset" off=0 resp uid chat mid text rmid rtext
    [[ -f "$off_file" ]] && read -r off < "$off_file"
    [[ "$off" =~ ^[0-9]+$ ]] || off=0
    # 텔레그램은 한 주 넘게 새 글이 없으면 번호를 아무 데서나 다시 매긴다 — 옛 번호로 물으면 그보다 작은 새 글을 읽지도 않고
    # 지운다. 마지막으로 받은 지 엿새가 넘었으면 처음부터 묻는다(이미 받은 글은 텔레그램이 다시 주지 않는다).
    [[ -z "$(/usr/bin/find "$off_file" -mmin +8640 2>/dev/null)" ]] || off=0
    resp=$(tg_api getUpdates --data-urlencode "offset=$(( off + 1 ))" --data-urlencode "timeout=${1:-0}" \
        --data-urlencode 'allowed_updates=["message"]') || return 0
    tg_ask_keep "$resp" || true
    while IFS=$'\x1f' read -r uid chat mid text rmid rtext; do
        [[ "$uid" =~ ^[0-9]+$ ]] || continue
        echo "$uid" > "$off_file"
        [[ "$chat" == "$TG_CHAT" ]] || continue
        relogin_tg_route "$mid" "$text" "$rtext" "$rmid"
    done < <(jq -r '.result[]? | [.update_id, .message.chat.id, .message.message_id, (.message.text // ""),
                    (.message.reply_to_message.message_id // ""), (.message.reply_to_message.text // "")]
                    | map(tostring | gsub("[\u001f\n\r]"; " ")) | join("\u001f")' <<<"$resp" 2>/dev/null)
}

# 이름 → ssh 주소. 이 맥이면 빈 값.
relogin_tg_host() {
    [[ "$1" == "$(tg_name)" ]] && return 0
    jq -r --arg m "$1" '.settings.telegram.hub[$m] // empty' "$SEQUENCE_FILE"
}

# 그 맥에서 ccswitch 를 부른다. stdin 은 그대로 넘긴다.
relogin_tg_on() {
    local host="$1"
    shift
    if [[ -z "$host" ]]; then
        "$(resolve_modern_bash)" "$(cron_script_path)" "$@"
    else
        # 붙은 뒤에 그 맥이 멈추면 ssh 는 몇 시간을 기다리고, 그동안 이 맥의 tick(긴급 전환까지)이 통째로 멈춘다. 가장 긴 일은
        # 코드 넣기(90초)라 150초에서 끊는다. 망만 끊긴 것은 30초에 알아챈다.
        perl -e 'alarm shift; exec @ARGV' "${CCSWITCH_SSH_LIMIT:-150}" \
            ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=10 -o ServerAliveCountMax=3 "$host" "~/.local/bin/ccswitch.sh $*"
    fi
}

relogin_tg_route() {
    local mid="$1" code text="$2" rtext="$3" link="${4:-}" name="" n="" host m p hits="" out rc=0
    code=$(printf '%s' "$text" | tr -d '[:space:]')
    # 코드 꼴(긴 한 덩어리)이 아니면 다른 글이다 — 건드리지 않는다.
    [[ "$code" =~ ^[A-Za-z0-9_#.-]{20,}$ ]] || return 0
    if [[ "$rtext" =~ \[([^]·]+)\ ·\ ([0-9]+)\] ]]; then
        name="${BASH_REMATCH[1]}"
        n="${BASH_REMATCH[2]}"
    else
        # 답장이 아니면: 기다리는 로그인이 하나뿐일 때만 그쪽으로.
        for m in $(tg_machines); do
            host=$(relogin_tg_host "$m")
            for p in $(relogin_tg_on "$host" --relogin-tg-pending 2>/dev/null </dev/null); do hits+="$m $p"$'\n'; done
        done
        if [[ $(printf '%s' "$hits" | grep -c .) -ne 1 ]]; then
            tg_send "어느 계정의 코드인지 모르겠습니다 — 링크 메시지에 답장으로 보내 주세요." "$mid" >/dev/null || true
            return 0
        fi
        read -r name n <<<"$hits"
    fi
    host=$(relogin_tg_host "$name")
    if [[ "$name" != "$(tg_name)" && -z "$host" ]]; then
        tg_send "[$name] 은 이 봇이 모르는 맥입니다." "$mid" >/dev/null || true
        return 0
    fi
    # 원래 링크 메시지에 반응: 받으면 👀, 저장되면 👍, 안 되면 👎. 답장이 아니면 보낼 때 남긴 번호로.
    [[ -z "$link" && -f "$BACKUP_DIR/relogin-tg-msg/$name-$n" ]] && read -r link < "$BACKUP_DIR/relogin-tg-msg/$name-$n"
    tg_react "$link" "👀"
    out=$(printf '%s\n' "$code" | relogin_tg_on "$host" --relogin-tg-code "$n" 2>/dev/null) || rc=$?
    case "$rc" in
        0)  if [[ "$out" == "✅"* ]]; then tg_react "$link" "👍"; else tg_react "$link" "👎"; fi
            tg_send "[$name · $n] $out" "$mid" >/dev/null || true
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] relogin code → [$name · $n] ${out%%$'\n'*}" ;;
        2)  tg_send "[$name · $n] 코드는 넣었는데 결과가 늦습니다 — 잠시 뒤 표(Login 칸)로 확인해 주세요." "$mid" >/dev/null || true ;;
        3)  tg_react "$link" "👎"
            tg_send "[$name · $n] 이 계정은 그 맥 설정(reloginElsewhere)에 따라 다른 곳으로 다시 로그인 링크를 받습니다 — 그쪽 링크로 해 주세요." "$mid" >/dev/null || true ;;
        *)  tg_react "$link" "👎"
            tg_send "[$name · $n] 그 로그인은 이미 닫혔습니다 — 새 링크를 보냅니다." "$mid" >/dev/null || true
            relogin_tg_send "$name" "$n" || true ;;
    esac
}

cmd_sync_current() {
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        echo "Error: No accounts are managed yet"
        exit 1
    fi

    local current_email current_account_uuid current_org_uuid current_org_name
    IFS=$'\t' read -r current_email current_account_uuid current_org_uuid current_org_name < <(get_current_account_full)

    if [[ -z "$current_email" || -z "$current_account_uuid" || -z "$current_org_uuid" ]]; then
        echo "Error: Cannot read a valid live session from $(get_claude_config_path)"
        exit 1
    fi

    local current_account
    current_account=$(jq -r --arg uuid "$current_account_uuid" --arg ou "$current_org_uuid" \
        '.accounts | to_entries[] | select(.value.uuid == $uuid and (.value.organizationUuid // "") == $ou) | .key' \
        "$SEQUENCE_FILE" 2>/dev/null | head -n1)

    if [[ -z "$current_account" ]]; then
        echo "Error: Current live session is not managed."
        echo "       email=$current_email organizationUuid=$current_org_uuid"
        echo "       Run '$0 --add-account' to register it first."
        exit 1
    fi

    local current_config
    current_config=$(cat "$(get_claude_config_path)")

    backup_live_credentials
    write_account_config "$current_account" "$current_email" "$current_config"

    local label
    label=$(format_org_label "$current_org_name" "$current_org_uuid" "$current_email")
    echo "Synced Account-$current_account backup: $current_email ($label)"
}

# Resolve this script's absolute path so cron entries don't depend on $PATH/cwd.
cron_script_path() {
    local raw="${BASH_SOURCE[0]}"
    if [[ "$raw" != /* ]]; then
        raw="$(cd "$(dirname "$raw")" 2>/dev/null && pwd)/$(basename "$raw")"
    fi
    echo "$raw"
}

# Pick an absolute bash binary meeting the 3.2+ requirement. Cron's default
# PATH does not include Homebrew, so we must hard-code the full path in
# the cron entry. `which bash` in the installing shell is preferred, then
# common homebrew locations, then /bin/bash (3.2 — 이제 기준이 3.2 라 받아들인다).
resolve_modern_bash() {
    local candidates=() b ver
    local which_bash
    which_bash=$(command -v bash 2>/dev/null || true)
    [[ -n "$which_bash" ]] && candidates+=("$which_bash")
    candidates+=("/opt/homebrew/bin/bash" "/usr/local/bin/bash" "/bin/bash")

    for b in "${candidates[@]}"; do
        [[ -x "$b" ]] || continue
        ver=$("$b" -c 'printf "%s.%s" "${BASH_VERSINFO[0]}" "${BASH_VERSINFO[1]}"' 2>/dev/null || true)
        if awk -v v="$ver" 'BEGIN { exit (v >= 3.2 ? 0 : 1) }' 2>/dev/null; then
            echo "$b"
            return 0
        fi
    done
    return 1
}

cron_entry_line() {
    local path bash_path
    path=$(cron_script_path)
    if ! bash_path=$(resolve_modern_bash); then
        bash_path="bash"
    fi
    echo "$CRON_SCHEDULE $bash_path $path $CRON_COMMAND >> $CRON_LOG 2>&1 $CRON_MARKER"
}

# Read current user's crontab; tolerate "no crontab" exit status under set -e.
# 「없음」 과 「못 읽음」 을 가른다 — 못 읽은 것을 빈 것으로 보면, 다시 쓸 때 남의 줄까지 사라진다.
cron_list_current() {
    local out
    if out=$(crontab -l 2>&1); then
        [[ -z "$out" ]] || printf '%s\n' "$out"
    elif [[ "$out" != *"no crontab for"* ]]; then
        echo "Error: crontab 을 읽지 못했다(${out:-까닭 모름}) — 다른 줄을 잃지 않게 그만둔다." >&2
        return 1
    fi
}

cmd_cron_install() {
    local new_entry existing current_entry
    new_entry=$(cron_entry_line)
    existing=$(cron_list_current) || exit 1
    current_entry=$(printf '%s\n' "$existing" | grep -F "$CRON_MARKER" || true)

    if [[ -n "$current_entry" ]]; then
        if [[ "$current_entry" == "$new_entry" ]]; then
            echo "Cron entry already installed:"
            echo "  $current_entry"
            exit 0
        fi
        # Replace old ccswitch entry with the current expected one.
        local filtered
        filtered=$(printf '%s\n' "$existing" | grep -Fv "$CRON_MARKER" || true)
        if [[ -n "$filtered" ]]; then
            printf '%s\n%s\n' "$filtered" "$new_entry" | crontab -
        else
            printf '%s\n' "$new_entry" | crontab -
        fi
        echo "Updated cron entry:"
        echo "  was: $current_entry"
        echo "  now: $new_entry"
        exit 0
    fi

    if [[ -n "$existing" ]]; then
        printf '%s\n%s\n' "$existing" "$new_entry" | crontab -
    else
        printf '%s\n' "$new_entry" | crontab -
    fi

    echo "Installed auto-switch:"
    echo "  $new_entry"
    echo ""
    echo "Note: on macOS cron accesses the login keychain only while that"
    echo "      keychain is unlocked (typical during an active user session)."
}

cmd_cron_status() {
    local line
    line=$(cron_list_current | grep -F "$CRON_MARKER" || true)
    if [[ -z "$line" ]]; then
        echo "Not installed."
        exit 1
    fi
    echo "Installed:"
    echo "  $line"
}

# Tail the cron log. Useful when auto-switch does not seem to be happening.
cmd_cron_log() {
    if [[ ! -f "$CRON_LOG" ]]; then
        echo "No cron log yet at $CRON_LOG (cron has not produced any output)."
        return 0
    fi
    local lines="${1:-50}"
    if ! [[ "$lines" =~ ^[0-9]+$ ]]; then
        lines=50
    fi
    echo "=== $CRON_LOG (last $lines lines) ==="
    tail -n "$lines" "$CRON_LOG"
}

# --- LaunchAgent (macOS) ----------------------------------------------------

# macOS "Background Activity" displays ProgramArguments[0]'s basename as
# the job name. Handing launchd a bash path would show "bash", so we
# install a thin wrapper next to ccswitch.sh with a meaningful filename
# and point the plist at it.
agent_wrapper_path() {
    local script_dir
    script_dir=$(dirname "$(cron_script_path)")
    echo "$script_dir/agent-switch-lowest"
}

write_agent_wrapper() {
    local wrapper bash_path script_path
    wrapper=$(agent_wrapper_path)
    bash_path=$(resolve_modern_bash) || bash_path="/bin/bash"
    script_path=$(cron_script_path)

    cat > "$wrapper" <<EOF
#!${bash_path}
# Auto-generated wrapper so macOS Background Activity shows
# "agent-switch-lowest" instead of "bash". Re-run
# '$(basename "$script_path") --agent-install' to regenerate.
exec "${bash_path}" "${script_path}" ${CRON_COMMAND}
EOF
    chmod +x "$wrapper"
}

# Build the plist XML for the LaunchAgent. All paths are resolved fresh
# each time so re-installs upgrade schedule/paths correctly.
agent_plist_body() {
    local wrapper
    wrapper=$(agent_wrapper_path)
    cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${AGENT_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${wrapper}</string>
    </array>
    <key>StartInterval</key>
    <integer>60</integer>
    <key>RunAtLoad</key>
    <false/>
    <key>StandardOutPath</key>
    <string>${CRON_LOG}</string>
    <key>StandardErrorPath</key>
    <string>${CRON_LOG}</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    </dict>
</dict>
</plist>
EOF
}

agent_domain_target() {
    echo "gui/$(id -u)"
}

agent_service_target() {
    echo "$(agent_domain_target)/${AGENT_LABEL}"
}

# ── Windows(Git Bash): LaunchAgent 대신 작업 스케줄러 ─────────────────────────
# 매분 wscript 가 창 없이 Git Bash 로 wrapper(--tick)를 돌린다. 배터리에서도 돌고,
# 앞 tick 이 아직 돌고 있으면 새 tick 은 건너뛴다(IgnoreNew).
readonly WIN_TASK_NAME="ccswitch-tick"
readonly WIN_AGENT_VBS="$BACKUP_DIR/agent-tick.vbs"

is_windows() {
    case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) return 0 ;; esac
    return 1
}

# Windows: tick(매분 sync·30분 갱신·자동 전환)과 손으로 하는 전환이 겹치지 않게 하는 잠금.
# 겹치면 갱신이 회전시킨 토큰과 전환이 live 에 넣은 토큰이 엇갈려 「Login expired」가 난다.
# flock 이 없어 mkdir 로 잡는다. 잡은 프로세스가 죽었거나 15분이 넘은 잠금은 치운다.
readonly WIN_LOCK_DIR="$BACKUP_DIR/win-lock"
win_lock() {  # $1 = 기다릴 초. 잡으면 0.
    local wait="${1:-0}" start pid age
    start=$(date +%s)
    while ! mkdir "$WIN_LOCK_DIR" 2>/dev/null; do
        pid=$(cat "$WIN_LOCK_DIR/pid" 2>/dev/null || true)
        age=$(( $(date +%s) - $(stat -c %Y "$WIN_LOCK_DIR" 2>/dev/null || date +%s) ))
        if { [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; } || (( age > 900 )); then
            rm -rf "$WIN_LOCK_DIR"
            continue
        fi
        (( $(date +%s) - start >= wait )) && return 1
        sleep 2
    done
    echo $$ > "$WIN_LOCK_DIR/pid"
}

# 잠금을 잡고 명령을 돌린다. 명령이 exit 해도 풀리게 subshell 로 돌린다. 못 잡으면 75.
win_run_locked() {
    local wait="$1" rc=0
    shift
    win_lock "$wait" || return 75
    ( "$@" ) || rc=$?
    rm -rf "$WIN_LOCK_DIR"
    return "$rc"
}

# 손으로 하는 전환: tick 이 돌고 있으면 끝날 때까지(최대 5분) 기다렸다가 한다.
win_manual_switch() {
    local rc=0
    if ! is_windows; then "$@"; return; fi
    [[ -d "$WIN_LOCK_DIR" ]] && echo "정기 점검(tick)이 돌고 있어 끝나면 전환한다…"
    win_run_locked 300 "$@" || rc=$?
    (( rc == 75 )) && echo "Error: 정기 점검이 5분 넘게 끝나지 않아 전환하지 않았다. 잠시 뒤 다시 한다."
    return "$rc"
}

win_agent_install() {
    local wrapper git_bash vbs_win
    write_agent_wrapper
    wrapper=$(agent_wrapper_path)
    # usr/bin/bash.exe 가 아니라 Git 의 bin/bash.exe — PATH(/usr/bin 등)를 잡아 준다.
    git_bash="$(cygpath -w /)"
    git_bash="${git_bash%\\}\bin\bash.exe"
    [[ -f "$(cygpath -u "$git_bash")" ]] || git_bash=$(cygpath -w "$(command -v bash)")
    mkdir -p "$BACKUP_DIR"
    # VBS 문자열 안의 "" 는 따옴표 하나. 경로에 공백이 있어도 되게 bash 쪽은 '' 로 감싼다.
    cat > "$WIN_AGENT_VBS" <<EOF
CreateObject("WScript.Shell").Run """${git_bash}"" -c ""exec '${wrapper}' >> '${CRON_LOG}' 2>&1""", 0, False
EOF
    vbs_win=$(cygpath -w "$WIN_AGENT_VBS")
    if ! powershell.exe -NoProfile -NonInteractive -Command "
        \$a = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument '//B \"$vbs_win\"'
        \$t = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 1)
        \$s = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
        Register-ScheduledTask -TaskName '$WIN_TASK_NAME' -Action \$a -Trigger \$t -Settings \$s -Force | Out-Null
    "; then
        echo "Error: 작업 스케줄러 등록 실패."
        exit 1
    fi
    echo "Installed scheduled task: $WIN_TASK_NAME"
    echo "  schedule: every 60s (--tick): emergency switch if the active"
    echo "            account hits 5h ${EMERGENCY_FIVE}% / 7d ${EMERGENCY_SEVEN}%, plus the normal hourly switch at :$(printf '%02d' "$(sweep_minute)")"
    echo "  launcher: $WIN_AGENT_VBS"
    echo "  log:      $CRON_LOG"
    echo ""
    echo "To trigger immediately:  $0 --agent-kick"
}

win_agent_status() {
    # schtasks 는 시스템 코드페이지(CP949)로 내보내 깨지므로 PowerShell 을 UTF-8 로 쓴다.
    powershell.exe -NoProfile -NonInteractive -Command "
        [Console]::OutputEncoding = [Text.Encoding]::UTF8
        \$t = Get-ScheduledTask -TaskName '$WIN_TASK_NAME' -ErrorAction Stop
        \$i = \$t | Get-ScheduledTaskInfo
        'state:       ' + \$t.State
        'last run:    ' + \$i.LastRunTime.ToString('yyyy-MM-dd HH:mm:ss')
        'last result: ' + \$i.LastTaskResult
        'next run:    ' + \$i.NextRunTime.ToString('yyyy-MM-dd HH:mm:ss')
    " 2>/dev/null | tr -d '\r' || { echo "Not installed."; exit 1; }
}

win_agent_kick() {
    if MSYS_NO_PATHCONV=1 schtasks.exe /Run /TN "$WIN_TASK_NAME" >/dev/null 2>&1; then
        echo "Kicked $WIN_TASK_NAME"
    else
        echo "Error: 실행 실패 (설치됐는지 확인: --agent-install)"
        exit 1
    fi
}

win_agent_remove() {
    MSYS_NO_PATHCONV=1 schtasks.exe /Delete /TN "$WIN_TASK_NAME" /F >/dev/null 2>&1 || true
    rm -f "$WIN_AGENT_VBS" "$(agent_wrapper_path)"
    echo "Removed scheduled task $WIN_TASK_NAME"
}

cmd_agent_install() {
    if is_windows; then win_agent_install; return; fi
    if [[ "$(detect_platform)" != "macos" ]]; then
        echo "Error: --agent-install is macOS-only. Use --cron-install on Linux."
        exit 1
    fi

    mkdir -p "$(dirname "$AGENT_PLIST")"

    # If already loaded, bootout first so we re-register with the new plist.
    if launchctl print "$(agent_service_target)" >/dev/null 2>&1; then
        launchctl bootout "$(agent_service_target)" 2>/dev/null || true
    fi

    write_agent_wrapper
    agent_plist_body > "$AGENT_PLIST"
    chmod 644 "$AGENT_PLIST"

    if ! launchctl bootstrap "$(agent_domain_target)" "$AGENT_PLIST" 2>&1; then
        echo "Error: launchctl bootstrap failed."
        echo "Plist written to: $AGENT_PLIST (you can inspect / retry manually)."
        exit 1
    fi

    echo "Installed LaunchAgent: ${AGENT_LABEL}"
    echo "  plist:    $AGENT_PLIST"
    # echo "  schedule: every 60 seconds (StartInterval)"
    echo "  schedule: every 60s (--tick): emergency switch if the active"
    echo "            account hits 5h ${EMERGENCY_FIVE}% / 7d ${EMERGENCY_SEVEN}%, plus the normal hourly switch at :$(printf '%02d' "$(sweep_minute)")"
    echo "  log:      $CRON_LOG"
    echo ""
    echo "To trigger immediately:  launchctl kickstart $(agent_service_target)"
    if crontab -l 2>/dev/null | grep -Fq "$CRON_MARKER"; then
        echo ""
        echo "Note: a legacy cron entry is still installed. Remove it with:"
        echo "      $0 --cron-remove"
    fi
}

cmd_agent_status() {
    if is_windows; then win_agent_status; return; fi
    if [[ "$(detect_platform)" != "macos" ]]; then
        echo "macOS-only."
        exit 1
    fi
    local target
    target=$(agent_service_target)
    if launchctl print "$target" 2>/dev/null | /usr/bin/grep -E 'state|last exit code|program|next run' | head -20; then
        :
    else
        echo "Not loaded."
        exit 1
    fi
}

cmd_agent_kick() {
    if is_windows; then win_agent_kick; return; fi
    if [[ "$(detect_platform)" != "macos" ]]; then
        echo "macOS-only."
        exit 1
    fi
    local target
    target=$(agent_service_target)
    if launchctl kickstart "$target" 2>&1; then
        echo "Kicked $target"
    else
        echo "Error: kickstart failed (is the agent loaded? run --agent-install)"
        exit 1
    fi
}

cmd_agent_remove() {
    if is_windows; then win_agent_remove; return; fi
    if [[ "$(detect_platform)" != "macos" ]]; then
        echo "macOS-only."
        exit 1
    fi
    local target
    target=$(agent_service_target)
    launchctl bootout "$target" 2>/dev/null || true
    if [[ -f "$AGENT_PLIST" ]]; then
        rm -f "$AGENT_PLIST"
    fi
    local wrapper
    wrapper=$(agent_wrapper_path)
    if [[ -f "$wrapper" ]]; then
        rm -f "$wrapper"
    fi
    echo "Removed LaunchAgent ${AGENT_LABEL}"
}

# --- /LaunchAgent -----------------------------------------------------------

cmd_cron_remove() {
    local existing filtered
    existing=$(cron_list_current) || exit 1
    if ! grep -Fq "$CRON_MARKER" <<<"$existing"; then
        echo "No ccswitch cron entry found."
        exit 0
    fi

    filtered=$(grep -Fv "$CRON_MARKER" <<<"$existing" || true)

    if [[ -z "$filtered" ]]; then
        crontab -r 2>/dev/null || true
    else
        printf '%s\n' "$filtered" | crontab -
    fi

    echo "Removed ccswitch cron entry."
}

# Show usage
# ── 풀 명령 ─────────────────────────────────────────────────────────────────

# 풀 폴더로 claude 를 띄운다. 인자는 claude 에 그대로 넘긴다.
# default 풀(~/.claude)은 CLAUDE_CONFIG_DIR 를 비운 채 띄운다(명시하면 키체인 이름이 달라진다).
# 셸의 `claude` 를 이 명령으로 감싸도 되게, 풀을 안 쓰는 맥에서는 그냥 claude 를 실행한다.
cmd_claude() {
    local bin dir
    bin=$(command -v claude || echo "$HOME/.local/bin/claude")
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        exec "$bin" "$@"
    fi
    pool_exists "$POOL" || { echo "Error: 풀 '$POOL' 이 없다 (--pool-list)" >&2; exit 1; }
    dir=$(pool_dir)
    if is_default_dir "$dir"; then
        exec env -u CLAUDE_CONFIG_DIR "$bin" "$@"
    fi
    echo "[ccswitch] pool $POOL · $dir" >&2
    exec env CLAUDE_CONFIG_DIR="$dir" "$bin" "$@"
}

cmd_pool_list() {
    local p cur email
    for p in $(pool_names); do
        cur=$(pool_current_account "$p")
        email=$([[ -n "$cur" ]] && jq -r --arg n "$cur" '.accounts[$n].email' "$SEQUENCE_FILE")
        printf '%s %-10s %-22s 계정 [%s]  지금: %s\n' \
            "$([[ "$p" == "$POOL" ]] && echo '*' || echo ' ')" "$p" "$(pool_dir "$p" | sed "s|^$HOME|~|")" \
            "$(pool_accounts "$p" | tr '\n' ' ' | sed 's/ $//')" "$([[ -n "$cur" ]] && echo "Account-$cur $email" || echo -)"
    done
}

# 새 풀 폴더가 ~/.claude 와 나눠 쓸 것(설정·스킬·플러그인·대화 기록). 로그인·계정 상태
# (.credentials.json·.claude.json)만 폴더마다 따로다.
readonly POOL_SHARED=(settings.json CLAUDE.md skills agents commands hooks output-styles plugins projects history.jsonl keybindings.json)

# 풀의 계정 목록을 정한다. default 도 된다(정하지 않으면 등록된 전부).
cmd_pool_set() {
    local name="${1:-}"
    [[ $# -ge 2 ]] || { echo "Usage: $0 --pool-set <이름> <번호…>"; exit 1; }
    shift
    pool_exists "$name" || { echo "Error: 풀 '$name' 이 없다"; exit 1; }
    local n nums=()
    for n in "$@"; do
        jq -e --arg n "$n" '.accounts[$n]' "$SEQUENCE_FILE" >/dev/null || { echo "Error: Account-$n 이 없다"; exit 1; }
        nums+=("$n")
    done
    seq_update --arg p "$name" --argjson a "$(printf '%s\n' "${nums[@]}" | jq -s 'map(tonumber)')" \
        '.pools[$p] = ((.pools[$p] // {}) + {accounts: $a})'
    echo "풀 '$name' 계정: ${nums[*]}"
}

# 풀을 더한다: 폴더를 만들고(공유 항목은 ~/.claude 로 링크), 쓸 수 있는 첫 계정으로 전환한다.
cmd_pool_add() {
    local name="${1:-}" dir="${2:-}"
    if [[ -z "$name" || -z "$dir" || $# -lt 3 ]]; then
        echo "Usage: $0 --pool-add <이름> <폴더> <번호…>   예) $0 --pool-add work ~/.claude-work 2 3"
        exit 1
    fi
    shift 2
    [[ "$name" =~ ^[A-Za-z0-9_-]+$ && "$name" != "default" ]] || { echo "Error: 풀 이름은 영문·숫자·-_ 이고 default 는 안 된다"; exit 1; }
    pool_exists "$name" && { echo "Error: 풀 '$name' 이 이미 있다"; exit 1; }
    dir="${dir/#\~/$HOME}"; dir="${dir%/}"
    [[ "$dir" == /* ]] || dir="$PWD/$dir"
    is_default_dir "$dir" && { echo "Error: ~/.claude 는 default 풀의 폴더다"; exit 1; }
    local p
    for p in $(pool_names); do
        [[ "$(pool_dir "$p")" == "$dir" ]] && { echo "Error: $dir 는 풀 '$p' 가 쓰고 있다"; exit 1; }
    done

    # 계정 번호를 먼저 확인한다. 예전엔 cmd_pool_set 이(= write_json 뒤에)
    # 검증해서, 번호가 틀리면 에러는 나는데 accounts: [] 인 풀과 빈 폴더가
    # 그대로 남았다(2026-10 보고).
    local acct
    for acct in "$@"; do
        [[ "$acct" =~ ^[0-9]+$ ]] || { echo "Error: 계정 번호가 숫자가 아니다: $acct"; exit 1; }
        jq -e --arg n "$acct" '.accounts[$n]' "$SEQUENCE_FILE" >/dev/null 2>&1 \
            || { echo "Error: Account-$acct 이 없다 ($0 --list 로 확인)"; exit 1; }
    done

    mkdir -p "$dir"
    chmod 700 "$dir"
    local it
    for it in "${POOL_SHARED[@]}"; do
        [[ -e "$HOME/.claude/$it" ]] || continue
        if [[ -e "$dir/$it" && ! -L "$dir/$it" ]]; then
            mv "$dir/$it" "$dir/$it.pre-pool"
            echo "  옮김: $dir/$it → $it.pre-pool"
        fi
        ln -sfn "$HOME/.claude/$it" "$dir/$it"
    done
    # 사용자 범위 MCP 서버는 .claude.json 안에 있어 링크할 수 없으므로 복사한다.
    local mcp
    mcp=$(jq -c '.mcpServers // {}' "$HOME/.claude.json" 2>/dev/null || echo '{}')
    if [[ -f "$dir/.claude.json" ]]; then
        jq --argjson m "$mcp" '.mcpServers = $m' "$dir/.claude.json" > "$dir/.claude.json.tmp" && mv "$dir/.claude.json.tmp" "$dir/.claude.json"
    else
        jq -n --argjson m "$mcp" '{mcpServers: $m, hasCompletedOnboarding: true}' > "$dir/.claude.json"
    fi
    chmod 600 "$dir/.claude.json"

    # bash 3.2 는 치환부의 \~ 에서 역슬래시를 그대로 남겨 «\~/…» 로 저장한다
    # (4.x 는 ~ 만 남긴다). 그러면 상대 경로가 되어 풀 폴더를 못 찾는다.
    # 변수로 넘기면 두 버전 모두 ~ 하나만 들어간다(2026-10 보고).
    local tilde='~'
    local rel="${dir/#$HOME/$tilde}"
    seq_update --arg p "$name" --arg d "$rel" '.pools[$p] = {dir: $d, accounts: []}'
    cmd_pool_set "$name" "$@"

    # 쓸 수 있는 첫 계정(다른 풀이 안 쓰고 백업이 있는 것)으로 전환해 폴더에 로그인 정보를 넣는다.
    local n email
    for n in "$@"; do
        email=$(jq -r --arg n "$n" '.accounts[$n].email' "$SEQUENCE_FILE")
        if ( POOL="$name"; pool_eligible "$n" ) && account_has_backup "$n" "$email"; then
            ( POOL="$name"; perform_switch "$n" >/dev/null )
            echo "풀 '$name' ($rel) 을 만들고 Account-$n ($email) 으로 맞췄다."
            echo "띄우기: $0 --pool $name claude"
            return 0
        fi
    done
    echo "풀 '$name' 을 만들었지만 지금 쓸 수 있는 계정이 없다(모두 다른 풀이 쓰는 중이거나 백업이 없다)."
    echo "다른 풀을 전환해 계정을 비운 뒤: $0 --pool $name --switch-to <번호>"
}

# 풀을 지운다(default 는 못 지움). 폴더의 로그인 정보는 백업 칸으로 되돌린 뒤 폴더에서 지운다 —
# 남겨 두면 그 계정이 다른 풀에서 쓰일 때 같은 토큰이 두 곳에 있게 된다. 폴더 자체는 남긴다.
cmd_pool_remove() {
    local name="${1:-}"
    [[ -n "$name" && "$name" != "default" ]] || { echo "Usage: $0 --pool-remove <이름> (default 제외)"; exit 1; }
    pool_exists "$name" || { echo "Error: 풀 '$name' 이 없다"; exit 1; }
    local dir
    dir=$(pool_dir "$name")
    local unsaved
    unsaved=$( POOL="$name"; backup_live_credentials >/dev/null; echo "$BACKUP_UNSAVED" )
    if [[ "$unsaved" != "0" ]]; then
        echo "Error: 풀 '$name' 폴더의 토큰을 백업 칸에 저장하지 못해 지우지 않았다(지우면 그 계정 로그인을 잃는다)."
        echo "  그 풀로 claude 를 한 번 띄워 토큰을 갱신한 뒤 다시 시도: $0 --pool $name claude"
        exit 1
    fi
    security delete-generic-password -s "$(dir_keychain_service "$dir")" -a "$USER" >/dev/null 2>&1 || true
    rm -f "$dir/.credentials.json"
    seq_update --arg p "$name" 'del(.pools[$p])'
    echo "풀 '$name' 을 지웠다. 로그인 정보는 백업 칸으로 옮기고 $dir 에서는 지웠다(폴더는 남김)."
}

# ── TUI ─────────────────────────────────────────────────────────────────────
# 인자 없이 `ccswitch.sh`(또는 --tui). 풀별 사용량 표를 보여 주고 키로 전환·실행·설정한다.
# 사용량은 CCSWITCH_TUI_INTERVAL 초(기본 60)마다만 새로 받는다 — 자주 부르면 429 가 난다.
# 동작은 전부 기존 명령 함수를 서브셸로 부른다(오류 exit 이 TUI 를 죽이지 않게).

tui_restore() {
    printf '\e[?25h\e[?1049l'
}

# 키 하나를 읽어 이름으로: UP DOWN ENTER TIMEOUT 또는 그 글자.
tui_read_key() {
    local k rest
    if ! IFS= read -rsn1 -t "$1" k; then
        echo TIMEOUT
        return
    fi
    if [[ "$k" == $'\e' ]]; then
        rest=""
        IFS= read -rsn2 -t 1 rest || true
        case "$rest" in
            '[A') echo UP ;;
            '[B') echo DOWN ;;
            *)    echo ESC ;;
        esac
        return
    fi
    [[ -z "$k" ]] && { echo ENTER; return; }
    echo "$k"
}

# 화면에서 무거운 부분(현재 계정 기준 표·picker·풀 줄)을 한 번 만들어 둔다.
# 화살표는 선택 줄만 바꾸므로 이걸 다시 만들 필요가 없다. 예전엔 키 하나에
# 이 전부와 현재 계정·풀 검사까지 다시 계산해 약 0.3초씩 걸렸고, 누르고 있으면
# 입력이 밀려 끊겼다.
tui_build_view() {
    local data="$1" cur="$2"
    local fable agent pnext next
    fable=$(jq -r 'if .settings.fablePriority then "켬" else "끔" end' "$SEQUENCE_FILE" 2>/dev/null)
    if [[ -f "$AGENT_PLIST" ]]; then agent="켬"; else agent="끔"; fi
    TUI_HEAD=$(printf '\e[1mccswitch\e[0m  풀: \e[1m%s\e[0m (%s)   Fable 우선: %s   자동 전환: %s   사용량: ' \
        "$POOL" "$(pool_dir | sed "s|^$HOME|~|")" "$fable" "$agent")
    TUI_TABLE=$(echo "$data" | render_usage_table "$cur")
    # picker 결과를 그대로 보여 주지 않고, 실제 전환 규칙까지 거친 예측을 보여 준다.
    next=$(echo "$data" | filter_pool_rows "$cur" | predict_next_target "$cur" 2>/dev/null || true)
    [[ $(pool_names | wc -l) -gt 1 ]] && pnext="  p 다음 풀" || pnext=""
    TUI_TAIL=$(
        print_pools_line
        echo
        [[ -n "$next" ]] && echo "자동 전환 판단: ${next#Next target: }"
        printf '\n\e[2m↑↓/번호 선택  Enter 전환  c claude 띄우기%s  r 새로고침  h handicap  f Fable 우선  a 자동 전환  q 끝\e[0m' "$pnext"
    )
    return 0
}

# 만들어 둔 화면에 선택 줄 강조만 입혀 그린다(가벼움).
tui_draw() {
    local sel="$1" status="$2" age="$3" eligible="$4" frame
    frame=$(
        printf '%s%s초 전\n\n' "$TUI_HEAD" "$age"
        # 선택한 줄은 반전, 이 풀에서 못 쓰는 계정은 흐리게.
        printf '%s\n' "$TUI_TABLE" | awk -v sel="$sel" -v ok=" $eligible " '
            NR == 1 { print; next }
            {
                n = ($1 == "*") ? $2 : $1
                line = $0
                if (index(ok, " " n " ") == 0) line = "\033[2m" line "  (이 풀 밖·다른 풀 사용 중)\033[0m"
                if (n == sel) line = "\033[7m" line "\033[0m"
                print line
            }'
        printf '%s\n' "$TUI_TAIL"
        [[ -n "$status" ]] && printf '\n%s\n' "$status"
        true
    )
    # 화면 전체를 지우지(\e[2J) 않고 커서를 맨 위로 옮겨 덮어쓴 뒤, 줄 끝(\e[K)과
    # 화면 끝(\e[J)의 남은 글자만 지운다. 한 번에 써서 깜빡이지 않는다.
    printf '\e[H%s\e[J' "$(printf '%s\n' "$frame" | sed $'s/$/\e[K/')"
    return 0
}

cmd_tui() {
    if [[ ! -t 0 || ! -t 1 ]]; then
        show_usage
        return
    fi
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        cmd_list
        return
    fi
    local interval="${CCSWITCH_TUI_INTERVAL:-60}"
    local data="" fetched=0 now cur sel="" status="" key nums=() eligible n i out v script names view_dirty=1 use_cache=1
    printf '\e[?1049h\e[?25l'
    trap 'tui_restore' EXIT
    trap 'tui_restore; exit 130' INT TERM
    while true; do
        now=$(date +%s)
        if [[ -z "$data" ]] || (( now - fetched >= interval )); then
            printf '\e[H\e[2J사용량을 받는 중…\n'
            data=$(CCSWITCH_USE_CACHE=$use_cache gather_all_usage 2>/dev/null) || true
            use_cache=1
            fetched=$(date +%s)
            view_dirty=1
        fi
        if (( view_dirty )); then
            cur=$(identify_current_account)
            # 표는 계정 번호 순(4,5,…,14)인데 pool_accounts 는 jq keys 라 문자열 순
            # (10,11,…,4,…,9)이다. 그대로 쓰면 화살표가 표와 다른 순서로 움직인다
            # (9 에서 ↓ 가 안 먹고 ↑ 가 8 로 감). 화면과 같은 숫자 순으로 맞춘다.
            nums=($(pool_accounts | sort -n))
            eligible=""
            # bash 3.2 는 set -u 에서 빈 배열의 "${arr[@]}" 를 unbound 로 본다
            # (4.4+ 는 허용). 계정 없는 풀에서 TUI 가 죽던 원인(2026-10 보고).
            for n in ${nums[@]+"${nums[@]}"}; do
                if [[ "$n" == "$cur" ]] || pool_eligible "$n"; then eligible+="$n "; fi
            done
            [[ -z "$sel" ]] && sel="${cur:-${nums[0]:-}}"
            tui_build_view "$data" "$cur"
            view_dirty=0
        fi
        tui_draw "$sel" "$status" "$(( $(date +%s) - fetched ))" "$eligible"
        key=$(tui_read_key 5)
        # 5초간 입력 없음: 자동 전환 등으로 계정이 바뀌었을 수 있으니 다음에 다시 계산.
        [[ "$key" == TIMEOUT ]] && { view_dirty=1; continue; }
        status=""
        # 기본은 다시 계산. 선택만 바꾸는 키(화살표·번호)는 아래에서 0 으로 되돌린다.
        view_dirty=1
        case "$key" in
            q|Q)
                break
                ;;
            UP|k|DOWN|j)
                for i in "${!nums[@]}"; do [[ "${nums[i]}" == "$sel" ]] && break; done
                if [[ "$key" == UP || "$key" == k ]]; then
                    (( i > 0 )) && sel="${nums[i-1]}"
                else
                    (( i + 1 < ${#nums[@]} )) && sel="${nums[i+1]}"
                fi
                view_dirty=0
                ;;
            [0-9])
                for n in ${nums[@]+"${nums[@]}"}; do [[ "$n" == "$key" ]] && sel="$key"; done
                view_dirty=0
                ;;
            ENTER|s)
                if [[ "$sel" == "$cur" ]]; then
                    status="Account-$sel 은 이미 이 풀의 계정이다."
                else
                    printf '\e[H\e[2JAccount-%s 으로 전환 중…\n' "$sel"
                    out=$( (perform_switch "$sel") 2>&1 ) || true
                    status=$(echo "$out" | grep -E '^(Switched|Error)' | head -1)
                    [[ "$status" == Switched* ]] && status="$status — 이 풀의 떠 있는 세션도 다음 토큰 갱신 때 바뀐다."
                fi
                ;;
            c|C)
                script=$(cron_script_path)
                if [[ -n "${TMUX:-}" ]]; then
                    tmux new-window -n "claude:$POOL" "CCSWITCH_POOL='$POOL' '$script' claude" \
                        && status="tmux 새 창에서 claude 를 띄웠다 (풀 $POOL)." \
                        || status="tmux 새 창을 못 열었다."
                else
                    tui_restore
                    trap - EXIT INT TERM
                    cmd_claude
                fi
                ;;
            p|P)
                names=($(pool_names))
                for i in "${!names[@]}"; do [[ "${names[i]}" == "$POOL" ]] && break; done
                POOL="${names[$(( (i + 1) % ${#names[@]} ))]}"
                sel=""
                ;;
            r|R)
                # 직접 누른 새로고침은 캐시를 건너뛰고 API 에서 새로 받는다.
                data=""
                use_cache=0
                ;;
            h|H)
                printf '\e[?25h'
                read -r -p "Account-$sel handicap (0-100): " v || true
                printf '\e[?25l'
                if [[ -n "$v" ]]; then
                    out=$( (cmd_set_handicap "$sel" "$v") 2>&1 ) || true
                    status=$(echo "$out" | tail -1)
                    data=""
                fi
                ;;
            f|F)
                if [[ "$(jq -r '.settings.fablePriority // false' "$SEQUENCE_FILE")" == "true" ]]; then v=off; else v=on; fi
                out=$( (cmd_fable_priority "$v") 2>&1 ) || true
                status="Fable 우선: $v"
                data=""
                ;;
            a|A)
                if [[ -f "$AGENT_PLIST" ]]; then
                    out=$( (cmd_agent_remove) 2>&1 ) || true
                    status="자동 전환을 껐다."
                else
                    out=$( (cmd_agent_install) 2>&1 ) || true
                    status="자동 전환을 켰다 (매분 tick, 매시 $(sweep_minute)분에 전환)."
                fi
                ;;
        esac
    done
    tui_restore
    trap - EXIT INT TERM
}

show_usage() {
    echo "Multi-Account Switcher for Claude Code"
    echo "Usage: $0 [COMMAND]"
    echo ""
    echo "Commands:"
    echo "  --pool <name> <command>                    그 풀에 명령 적용 (기본 default = ~/.claude; CCSWITCH_POOL 도 됨)"
    echo "  (인자 없음) | --tui                         계정 관리판(TUI): 사용량 표·전환·claude 띄우기·설정"
    echo "  claude [claude args]                       풀 폴더로 claude 실행 (default 풀은 CLAUDE_CONFIG_DIR 없이)"
    echo "  --pool-list                                풀 목록·폴더·계정·지금 계정"
    echo "  --pool-add <name> <dir> <num...>           풀 추가 (공유 항목은 ~/.claude 로 링크, 쓸 수 있는 첫 계정으로 전환)"
    echo "  --pool-set <name> <num...>                 풀의 계정 목록 변경 (default 도 가능)"
    echo "  --pool-remove <name>                       풀 삭제 (로그인 정보는 백업 칸으로 되돌림)"
    echo "  --add-account                              Add current account to managed accounts"
    echo "  --remove-account <num>                     Remove account (number only, see --list)"
    echo "  --list                                     List all managed accounts (with token expiry)"
    echo "  --switch                                   Rotate to next account in sequence"
    echo "  --switch-to <num|email|\"email (org)\">       Switch to specific account"
    echo "  --switch-lowest                            Switch to the account with lowest adjusted utilization"
    echo "  --tick                                     LaunchAgent tick: emergency switch if active account is 100%, else hourly switch (per-machine minute)"
    echo "  --unstick                                  Close Claude Code limit dialogs in tmux panes (Stop only) and nudge them; tick does this every minute when \$BACKUP_DIR/unstick-on exists"
    echo "  --show-usage                               Print per-account 5h/7d utilization + handicap table"
    echo "  --set-handicap <num> <percent>             Set per-account handicap (0-100); higher = picked less often"
    echo "  --why <command>                            Print picker reasoning to stderr (no API/LLM; e.g. --why --show-usage)"
    echo "  --fable-priority [on|off]                  Prefer accounts with Fable quota left (default: off; no arg = show status)"
    echo "  --set-fable-handicap <num> <percent>       Per-account Fable handicap (0-100); 100 = use that account's Fable last"
    echo "  --sync-current                             Refresh current account's backup from live state"
    echo "  --refresh [num...]                         만료된 백업 토큰을 claude doctor 로 갱신 (지금 쓰는 계정 제외, 모델 호출 없음)"
    echo "  --relogin <num>                            전환하지 않고 그 계정만 다시 로그인 (refresh 만료 계정용, 브라우저 로그인)"
    echo "  --add-login <email>                        지금 계정은 그대로 두고 새 계정을 로그인해 추가 (브라우저 로그인)"
    echo "  --relogin-tg <num> [맥]                    (hub 맥) 그 맥·계정 로그인 링크를 텔레그램으로 보내고, 답장한 코드로 다시 로그인"
    echo "  --relogin-tg-prepare [num] [--elsewhere]   다시 로그인을 띄우고 링크를 찍는다. --elsewhere 는 .settings.reloginElsewhere 계정만(다른 도구용)"
    echo "  --agent-install                            Install/update the macOS LaunchAgent (recommended on macOS)"
    echo "  --agent-status                             Show LaunchAgent state (launchctl print)"
    echo "  --agent-kick                               Trigger the LaunchAgent now (launchctl kickstart)"
    echo "  --agent-remove                             Remove the LaunchAgent"
    echo "  --cron-install                             [Linux/legacy] Install cron entry (*/10 min)"
    echo "  --cron-status                              [Linux/legacy] Show cron entry"
    echo "  --cron-log [lines]                         Tail cron.log (default 50 lines) — works for both"
    echo "  --cron-remove                              [Linux/legacy] Remove cron entry"
    echo "  --help                                     Show this help message"
    echo ""
    echo "Identifier forms:"
    echo "  <num>                  Account number shown by --list"
    echo "  <email>                Email (must be unique across managed accounts)"
    echo "  \"<email> (<org>)\"      Email with org label when the same email appears in multiple orgs"
    echo ""
    echo "Examples:"
    echo "  $0 --add-account"
    echo "  $0 --list"
    echo "  $0 --switch"
    echo "  $0 --switch-to 2"
    echo "  $0 --switch-to user@example.com"
    echo "  $0 --switch-to \"user@example.com (Acme)\""
    echo "  $0 --remove-account 2"
}

# Main script logic
main() {
    # Basic checks - allow root execution in containers
    if [[ $EUID -eq 0 ]] && ! is_running_in_container; then
        echo "Error: Do not run this script as root (unless running in a container)"
        exit 1
    fi
    
    check_bash_version
    check_dependencies

    # 모든 명령 앞에 `--pool <이름>` 과 `--why` 를 붙일 수 있다(순서 무관).
    #   --pool <이름> : 해당 풀로 동작
    #   --why         : picker 판단 근거를 stderr 로 출력 (LLM·API 없음)
    while [[ "${1:-}" == "--pool" || "${1:-}" == "--why" ]]; do
        if [[ "$1" == "--why" ]]; then
            CCSWITCH_WHY=1
            export CCSWITCH_WHY
            shift
            continue
        fi
        [[ -n "${2:-}" ]] || { echo "Usage: $0 --pool <name> <command>"; exit 1; }
        POOL="$2"
        shift 2
        if [[ -f "$SEQUENCE_FILE" ]] && ! pool_exists "$POOL"; then
            echo "Error: 풀 '$POOL' 이 없다 (--pool-list)"
            exit 1
        fi
    done

    case "${1:-}" in
        --add-account)
            cmd_add_account
            ;;
        --remove-account)
            shift
            cmd_remove_account "$@"
            ;;
        --list)
            cmd_list
            ;;
        --switch)
            win_manual_switch cmd_switch
            ;;
        --switch-to)
            shift
            win_manual_switch cmd_switch_to "$@"
            ;;
        --switch-lowest)
            win_manual_switch cmd_switch_lowest
            ;;
        --tick)
            # Windows: 손으로 하는 전환이 돌고 있으면 이번 분은 건너뛴다.
            if is_windows; then win_run_locked 0 cmd_tick || true; else cmd_tick; fi
            ;;
        --unstick)
            cmd_unstick
            ;;
        --show-usage)
            cmd_show_usage
            ;;
        --set-handicap)
            shift
            cmd_set_handicap "$@"
            ;;
        --fable-priority)
            shift
            cmd_fable_priority "${1:-}"
            ;;
        --set-fable-handicap)
            shift
            cmd_set_fable_handicap "$@"
            ;;
        --refresh)
            shift
            cmd_refresh "$@"
            ;;
        --relogin-tg)
            shift
            [[ "${1:-}" =~ ^[0-9]+$ ]] || { echo "Usage: $0 --relogin-tg <num> [맥 이름]   (hub 맥에서)"; exit 1; }
            tg_is_hub || { echo "Error: --relogin-tg 는 hub 맥(.settings.telegram.hub)에서 부른다."; exit 1; }
            relogin_tg_send "${2:-$(tg_name)}" "$1"
            ;;
        --reset-claims-new)
            reset_claims_new
            ;;
        --relogin-tg-prepare)
            shift
            cmd_relogin_tg_prepare "$@"
            ;;
        --relogin-tg-run)
            shift
            cmd_relogin_tg_run "$1"
            ;;
        --relogin-tg-code)
            shift
            cmd_relogin_tg_code "$@"
            ;;
        --relogin-tg-pending)
            shift
            relogin_tg_pending "${1:-}"
            ;;
        --relogin-tg-scan)
            relogin_tg_scan
            ;;
        --relogin-tg-poll)
            shift
            relogin_tg_poll "${1:-0}"
            ;;
        --relogin)
            shift
            cmd_relogin "$@"
            ;;
        --add-login)
            shift
            cmd_add_login "$@"
            ;;
        --sync-current)
            cmd_sync_current
            ;;
        --agent-install)
            cmd_agent_install
            ;;
        --agent-status)
            cmd_agent_status
            ;;
        --agent-kick)
            cmd_agent_kick
            ;;
        --agent-remove)
            cmd_agent_remove
            ;;
        --cron-install)
            cmd_cron_install
            ;;
        --cron-status)
            cmd_cron_status
            ;;
        --cron-log)
            shift
            cmd_cron_log "${1:-}"
            ;;
        --cron-remove)
            cmd_cron_remove
            ;;
        claude)
            shift
            cmd_claude "$@"
            ;;
        --pool-list)
            cmd_pool_list
            ;;
        --pool-add)
            shift
            cmd_pool_add "$@"
            ;;
        --pool-set)
            shift
            cmd_pool_set "$@"
            ;;
        --pool-remove)
            shift
            cmd_pool_remove "$@"
            ;;
        --help)
            show_usage
            ;;
        ""|--tui)
            cmd_tui
            ;;
        *)
            echo "Error: Unknown command '$1'"
            show_usage
            exit 1
            ;;
    esac
}

# Check if script is being sourced or executed
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
