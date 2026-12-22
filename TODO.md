# TODO

풀 구조(`--pool`, `--pool-add` …) 다음 단계. (2026-09-26 기록)

## 1. TUI — 완료(2026-09-26). 남은 것

- Fable handicap(`--set-fable-handicap`)·풀 추가/삭제는 아직 TUI 에 없다(명령으로).
- 범위 밖: 원격 접속은 `ssh m5 -t ccswitch.sh` 로 하고, Claude 창들의 상태판은 tmux 훅으로 따로 둔다.

## 2. 모델에 따라 고르기 — `--switch-lowest --model fable|opus`

- 사용량 API(`/api/oauth/usage`)의 모델별 한도는 **Fable 하나뿐**이다(`limits[]` 의 `weekly_scoped`,
  `scope.model.display_name == "Fable"`). `seven_day_opus`·`seven_day_sonnet` 은 null —
  Opus·Sonnet 은 전체 주간 한도(`weekly_all`)와 5시간 한도(`session`)에만 걸린다(2026-09-26 실측).
- 그러므로 풀마다 「이 풀은 Fable 일을 한다 / Opus 일을 한다」를 정해 두고 picker 기준을 바꾼다.
  - fable 풀: Fable 여유 → 5h·7d 순. Fable 이 찬 계정은 제외.
  - opus 풀: 5h·7d 만. Fable 이 남은 계정은 가능하면 fable 풀에 양보한다.
- 지금의 `fablePriority` 는 전역 설정이다 → 풀별 설정(`.pools[이름].model`)으로 옮긴다.

## 3. Claude 플러그인 — 세션 안에서 보는 창구 (선택)

- claude-hud 처럼 상태줄에 「풀 · 지금 계정 · 5h/7d 사용량」 표시.
- `/ccswitch` 슬래시 명령: 표 보기, 이 풀 전환.
- 계정을 바꾸는 방법은 ccswitch 와 같다(풀 저장소의 토큰 교체). 플러그인은 보여 주고 부르는 층일 뿐이다.

## 4. 캐시를 아끼는 전환

- 실측: 계정이 바뀌면 프롬프트 캐시를 못 쓴다(캐시는 계정·조직마다 따로). 7만 토큰 대화를 다른 계정이
  이어 받으면 첫 호출에 68,917 토큰을 새로 캐시에 쓰고, 같은 계정이면 76,396 토큰을 캐시에서 읽었다.
- 풀 전환은 그 폴더의 모든 세션을 옮기므로, 긴 대화가 많은 풀일수록 전환 한 번의 값이 크다.
  hysteresis(기본 10%p)를 풀별로 둘 수 있게 하고, 긴 작업 풀은 크게 잡는다.

## 5. 남은 정리

- [x] `.credentials.json` 이 남아 전환이 세션에 안 닿는 것을 감지해 알리기 (2026-12-22, `leftover_credentials_file`)
- [x] `--switch-lowest` 의 음수 문구 — 「N%p higher than current」 로 말한다
- [x] m5 에도 같은 구성, m6(회사)도 (2026-11)

## 6. 다음에 볼 것 (2026-12-22)

- **PR #3 합치기** — `claude doctor` 로 모델 호출 없이 토큰을 갱신한다. 합치면 포화 계정을 깨워도 과금이 없고,
  dot-files 의 30분짜리 `ccswitch-refresh` 작업이 필요 없어진다(tick 이 sweep 1분 전에 한다).
- **지금 계정 사용량을 API 없이 보기** — `/api/oauth/usage` 는 계정마다 몇 번만 받아 주고 429 를 준다(2026-12-22 실측: 연달아
  4~5번이면 막히고, 세션이 많을 때는 1~2분에 한 번 성공). Claude Code 는 상태줄 스크립트에
  `rate_limits.seven_day.{used_percentage,resets_at}` 를 응답마다 넘겨 준다 — 리셋 시각으로 어느 계정 것인지 가려진다.
  상태줄이 이것을 파일로 적고 tick 이 읽으면 조회 없이 거의 바로 안다. 지금은 조회로 충분해 하지 않았다.
- 메뉴바 위젯(`ccswitch-statusbar`)에 초기화권 칸, 5h 제한이 없을 때 5h 칸 빼기(표는 이미 그렇다).
