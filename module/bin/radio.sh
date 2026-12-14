NR_BIT=524288

read_mask() {
    local names name mask=0 bit rest
    local exact map="${2:-}"
    [ -n "$map" ] || map=$(subscriptions) || map=''
    exact=$(printf '%s\n' "$map" | awk -v slot="$1" '$2==slot {mask=$3; count++} END {if(count>1) exit 1; print mask}') || return 1
    if [ -n "$exact" ] && [ "$exact" != - ]; then
        integer_in "$exact" 1 2097151 || return 1
        printf '%s\n' "$exact"
        return 0
    fi
    names=$(timeout 4 cmd phone get-allowed-network-types-for-users -s "$1" 2>/dev/null) || return 1
    rest=$names
    while :; do
        name=${rest%%\|*}
        case "$name" in
            GPRS) bit=0 ;; EDGE) bit=1 ;; UMTS) bit=2 ;; CDMA) bit=3 ;;
            'CDMA - EvDo rev. 0'|EVDO_0) bit=4 ;;
            'CDMA - EvDo rev. A'|EVDO_A) bit=5 ;;
            'CDMA - 1xRTT'|1xRTT) bit=6 ;;
            HSDPA) bit=7 ;; HSUPA) bit=8 ;; HSPA) bit=9 ;; iDEN|IDEN) bit=10 ;;
            'CDMA - EvDo rev. B'|EVDO_B) bit=11 ;;
            LTE) bit=12 ;; 'CDMA - eHRPD'|EHRPD) bit=13 ;; HSPA+) bit=14 ;;
            GSM) bit=15 ;; TD_SCDMA) bit=16 ;; IWLAN) bit=17 ;; LTE_CA) bit=18 ;;
            NR) bit=19 ;; NB_IOT_NTN) bit=20 ;;
            *) return 1 ;;
        esac
        mask=$((mask | (1 << bit)))
        case "$rest" in *'|'*) rest=${rest#*\|} ;; *) break ;; esac
    done
    printf '%s\n' "$mask"
}

mask_binary() {
    local mask="$1" binary=
    while [ "$mask" -gt 0 ]; do
        binary="$((mask & 1))$binary"
        mask=$((mask >> 1))
    done
    printf '%s\n' "${binary:-0}"
}

airplane_off() {
    [ "$(timeout 3 settings get global airplane_mode_on 2>/dev/null)" = 0 ]
}

write_mask() {
    local sub="$1" slot="$2" expected="$3" wanted="$4" require_data="$5"
    local map current result attempt=0
    [ "$wanted" -ne 0 ] || return 1
    airplane_off && calls_idle || return 2
    map=$(subscriptions) || return 1
    [ "$(slot_sub "$map" "$slot")" = "$sub" ] || return 1
    if [ "$require_data" = 1 ]; then [ "$(data_sub)" = "$sub" ] || return 1; fi
    current=$(read_mask "$slot" "$map") && [ "$current" = "$expected" ] || return 1
    [ "$current" != "$wanted" ] || return 0
    result=$(timeout 5 cmd phone set-allowed-network-types-for-users -s "$slot" "$(mask_binary "$wanted")" 2>/dev/null) || return 1
    case "$result" in *failed*|*Failed*) return 1 ;; esac
    while [ "$attempt" -lt 3 ]; do
        current=$(read_mask "$slot") && [ "$current" = "$wanted" ] && return 0
        attempt=$((attempt + 1))
        [ "$attempt" -ge 3 ] || sleep 1
    done
    return 1
}

save_state() {
    local sub="$1" tmp
    shift
    mkdir -p "$STATE" || return 1
    tmp=$(mktemp "$STATE/$sub.XXXXXX") || return 1
    printf '%s\n' "$*" > "$tmp" && mv -f "$tmp" "$STATE/$sub" && return 0
    rm -f "$tmp"
    return 1
}

read_state() {
    IFS=' ' read -r original applied reason phase deadline backoff state_boot extra < "$STATE/$1" || return 1
    [ -z "$extra" ] && integer_in "$original" 1 2097151 && integer_in "$applied" 1 2097151 &&
        uint "$deadline" && integer_in "$backoff" 0 3600 || return 1
    case "$reason:$phase" in
        hot:blocked|lowbat:blocked|weak:blocked|weak:probe|hot:observe|lowbat:observe|weak:observe|force4g:blocked|force5g:blocked) ;;
        *) return 1 ;;
    esac
    if [ "$state_boot" != "$boot_id" ]; then deadline=0; fi
}

restore_state() {
    local sub="$1" slot="$2" current
    read_state "$sub" || return 1
    current=$(read_mask "$slot") || return 1
    if [ "$current" = "$applied" ] && [ "$current" != "$original" ]; then
        write_mask "$sub" "$slot" "$current" "$original" 0 || return 1
        log "恢复订阅 $sub 的原始网络掩码"
    fi
    rm -f "$STATE/$sub"
}

restore_all() {
    local map path sub slot status=0
    map=$(subscriptions) || return 1
    for path in "$STATE"/*; do
        [ -f "$path" ] || continue
        sub=${path##*/}
        uint "$sub" || continue
        slot=$(sub_slot "$map" "$sub") && restore_state "$sub" "$slot" || status=1
    done
    return "$status"
}

finish_airplane() {
    [ -f "$RUN/airplane.pending" ] || return 0
    local wifi
    read -r wifi < "$RUN/airplane.pending" || wifi=unknown
    timeout 5 cmd connectivity airplane-mode disable >/dev/null 2>&1 || return 1
    local attempt=0
    while [ "$attempt" -lt 3 ]; do
        if airplane_off; then
            if [ "$wifi" = 1 ] && [ "$(timeout 3 settings get global wifi_on 2>/dev/null)" = 0 ]; then
                timeout 4 svc wifi enable >/dev/null 2>&1 || return 1
            fi
            rm -f "$RUN/airplane.pending"; return
        fi
        attempt=$((attempt + 1))
        [ "$attempt" -ge 3 ] || sleep 1
    done
    return 1
}

finish_refresh_mask() {
    [ -f "$RUN/refresh.pending" ] || return 0
    local sub slot before during map current
    IFS=' ' read -r sub before during < "$RUN/refresh.pending" || return 1
    uint "$sub" && integer_in "$before" 1 2097151 && integer_in "$during" 1 2097151 || return 1
    map=$(subscriptions) && slot=$(sub_slot "$map" "$sub") || return 1
    current=$(read_mask "$slot") || return 1
    if [ "$current" = "$during" ]; then write_mask "$sub" "$slot" "$during" "$before" 0 || return 1; fi
    rm -f "$RUN/refresh.pending"
}

cleanup_radio() {
    finish_airplane && finish_refresh_mask
}

stop_radio_operation() {
    cleanup_radio
    radio_unlock
    exit 1
}

nr_registered() {
    local type sample
    type=$(slot_type "$1" "$(getprop gsm.network.type)")
    case "$type" in NR|NR_*) return 0 ;; esac
    sample=$(telephony_snapshot "$1") || return 1
    set -- $sample
    [ "$2" = 1 ]
}

refresh_mask() {
    local sub="$1" slot="$2" before="$3" require_data="$4" during pending
    during=$((before & ~NR_BIT))
    [ "$during" -gt 0 ] && [ "$before" != "$during" ] || return 1
    pending="$RUN/refresh.pending"
    printf '%s %s %s\n' "$sub" "$before" "$during" > "$pending.tmp" && mv -f "$pending.tmp" "$pending" || return 1
    if ! write_mask "$sub" "$slot" "$before" "$during" "$require_data"; then
        finish_refresh_mask
        return 1
    fi
    sleep 3
    finish_refresh_mask
}
