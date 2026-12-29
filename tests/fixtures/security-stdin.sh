# 가짜 security 가 맨 앞에서 source 한다. security -i 로 온 한 줄을 풀어 예전 인자 꼴(-w 값)로 돌려놓는다.
if [ "$1" = -i ]; then
    IFS= read -r line || exit 0
    eval "set -- $line"
    args=()
    while [ $# -gt 0 ]; do
        if [ "$1" = -X ]; then
            [ -n "${2:-}" ] || exit 2   # 진짜 security 처럼 값이 없으면 쓰지 않는다
            args+=(-w "$(printf "$(printf '%s' "$2" | sed 's/../\\x&/g')")"); shift 2
        else args+=("$1"); shift; fi
    done
    set -- "${args[@]}"
elif [ "$1" = add-generic-password ] && [ -n "${CC_ARG_LEAK:-}" ]; then
    echo "$3 $4" >> "$CC_ARG_LEAK"
fi
