# Shared by the Bash entry points. Keep redirected output free of terminal controls.
log_accent='' log_success='' log_reset='' log_interactive=''
if [[ -t 1 && -t 2 && ${TERM:-dumb} != dumb && -z ${CI:-} ]]; then
    log_interactive=1
    if [[ -z ${NO_COLOR:-} ]]; then
        log_accent=$'\033[1;36m'
        log_success=$'\033[32m'
        log_reset=$'\033[0m'
    fi
fi

log_header() {
    printf '%s◆ Koro%s  ·  %s  ·  %s\n' "$log_accent" "$log_reset" "$1" "$2"
}

log_info() {
    printf '  → %s\n' "$1"
}

log_done() {
    local elapsed=$((SECONDS - $2))
    printf '  %s✓%s %s  ·  %dm %02ds\n' "$log_success" "$log_reset" "$1" "$((elapsed / 60))" "$((elapsed % 60))"
}

# Link the artifact label to its containing folder using OSC 8.
log_artifact() {
    local label=$1 folder="$PWD/${1%/*}/" uri='' byte i
    if [[ -n $log_interactive ]]; then
        # Percent-encode UTF-8 one byte at a time.
        local LC_ALL=C
        for ((i = 0; i < ${#folder}; i++)); do
            byte=${folder:i:1}
            case $byte in
                [a-zA-Z0-9._~/-]) uri+=$byte ;;
                *)
                    printf -v byte '%d' "'$byte"
                    printf -v byte '%%%02X' "$((byte & 255))"
                    uri+=$byte
                    ;;
            esac
        done
        printf -v label '\033]8;;file://%s\033\\%s\033]8;;\033\\' "$uri" "$label"
    fi
    log_done "$label" "$2"
}

# Only animate line-oriented commands. Downloads and interactive tools keep their TTY.
log_spin() (
    local label=$1 started=$SECONDS frame=0 elapsed
    shift
    if [[ -z $log_interactive ]]; then
        log_info "$label"
        "$@"
        exit $?
    fi

    local frames=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
    while true; do
        elapsed=$((SECONDS - started))
        printf '\r  %s%s%s %s  ·  %dm %02ds' \
            "$log_accent" "${frames[frame]}" "$log_reset" "$label" "$((elapsed / 60))" "$((elapsed % 60))"
        frame=$(((frame + 1) % ${#frames[@]}))
        sleep 0.12
    done &
    local spinner=$!
    trap 'kill "$spinner" 2>/dev/null || :
          wait "$spinner" 2>/dev/null || :
          printf "\r\033[K"' EXIT

    set -o pipefail
    "$@" 2>&1 | while IFS= read -r line || [[ -n $line ]]; do
        printf '\r\033[K%s\n' "$line" >&2
    done
)

log_step() (
    local mode=$1 label=$2 started=$SECONDS result=0
    shift 2
    if [[ $mode == spin ]]; then
        log_spin "$label" "$@" || result=$?
    else
        log_info "$label"
        "$@" || result=$?
    fi
    if (( result != 0 )); then
        printf '  ✗ %s failed (exit %d)\n' "$label" "$result" >&2
        exit "$result"
    fi
    log_done "$label" "$started"
)
