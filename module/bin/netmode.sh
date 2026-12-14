#!/system/bin/sh
MODDIR=${0%/*}/..
. "$MODDIR/bin/common.sh"
. "$MODDIR/bin/radio.sh"

fail() { printf '%s\n' "$1" >&2; exit 1; }
action=${1:-status}
[ "$#" = 0 ] || shift
slot_arg= all=0
case "$action" in 4g-all|5g-all) all=1; action=${action%-all} ;; esac
while [ "$#" -gt 0 ]; do
    case "$1" in
        -s) [ "$#" -ge 2 ] && uint "$2" || fail invalid-slot; slot_arg=$2; shift 2 ;;
        all) all=1; shift ;;
        *) fail invalid-argument ;;
    esac
done
case "$action" in status|get|refresh|4g|5g) ;; *) fail invalid-action ;; esac
if [ "$all" = 1 ]; then
    case "$action" in 4g|5g) ;; *) fail invalid-action ;; esac
    [ -z "$slot_arg" ] || fail ambiguous-target
fi
case "$action" in
    4g|5g|refresh)
        [ ! -e "$MODDIR/disable" ] && [ ! -e "$MODDIR/remove" ] || fail disabled
        radio_lock || fail busy
        trap 'stop_radio_operation' HUP INT TERM
        cleanup_radio || fail recovery-pending ;;
esac
map=$(subscriptions) && [ -n "$map" ] || fail no-active-sim
sub=$(data_sub) || sub=
require_data=0
if [ "$all" = 1 ]; then
    slots=$(printf '%s\n' "$map" | awk '{print $2}' | sort -nu)
elif [ -n "$slot_arg" ]; then slots=$slot_arg
else
    slots=$(sub_slot "$map" "$sub") || fail no-data-sim
    require_data=1
fi
types=$(getprop gsm.network.type)
case "$action" in
    get) slot_type_display "$slots" "$types"; exit $? ;;
    status)
        printf '数据卡 = slot%s（%s）\n' "$slots" "$(slot_type_display "$slots" "$types")"
        printf '%s\n' "$map" | while read -r row_sub row_slot row_mask name; do
            mask=$(read_mask "$row_slot" "$map") || { echo "slot$row_slot: unknown"; continue; }
            allowed=NR关闭; [ "$((mask & NR_BIT))" = 0 ] || allowed=NR允许
            printf '  slot%s: %s %s %s\n' "$row_slot" "$(slot_type_display "$row_slot" "$types")" "$allowed" "$name"
        done
        exit $? ;;
esac

wait_nr() {
    local attempt=0 current_map
    while [ "$attempt" -lt "$2" ]; do
        sleep 3
        if nr_registered "$1"; then
            current_map=$(subscriptions) && [ "$(slot_sub "$current_map" "$1")" = "$3" ] &&
                { [ "$require_data" = 0 ] || [ "$(data_sub)" = "$3" ]; } && return 0
            return 1
        fi
        attempt=$((attempt + 1))
    done
    return 1
}

manual_refresh() {
    local slot="$1" sub="$2" mask="$3" current_map wifi
    load_config
    [ "$cfg_netmode" != 4g ] && [ "$((mask & NR_BIT))" -ne 0 ] || fail nr-disabled
    if nr_registered "$slot"; then echo already-nr; return 0; fi
    refresh_mask "$sub" "$slot" "$mask" "$require_data" || fail refresh-deferred
    if wait_nr "$slot" 6 "$sub"; then echo refresh-ok-toggle; return 0; fi
    [ "$cfg_refresh_airplane" = 1 ] || fail refresh-fail
    current_map=$(subscriptions) && [ "$(slot_sub "$current_map" "$slot")" = "$sub" ] &&
        [ "$(read_mask "$slot")" = "$mask" ] &&
        { [ "$require_data" = 0 ] || [ "$(data_sub)" = "$sub" ]; } &&
        airplane_off && calls_idle || fail refresh-deferred
    wifi=$(timeout 3 settings get global wifi_on 2>/dev/null)
    printf '%s\n' "$wifi" > "$RUN/airplane.pending" || fail refresh-fail
    if ! timeout 5 cmd connectivity airplane-mode enable >/dev/null 2>&1; then finish_airplane; fail refresh-fail; fi
    sleep 4
    finish_airplane || fail recovery-pending
    if wait_nr "$slot" 10 "$sub"; then echo refresh-ok-airplane; else fail refresh-fail; fi
}

for slot in $slots; do
    target_sub=$(slot_sub "$map" "$slot") || fail ambiguous-slot
    if [ "$require_data" = 1 ]; then [ "$sub" = "$target_sub" ] || fail changed-subscription; fi
    current=$(read_mask "$slot" "$map") || fail unknown-mask
    if [ "$action" = refresh ]; then manual_refresh "$slot" "$target_sub" "$current"; exit $?; fi
    if [ "$action" = 4g ]; then wanted=$((current & ~NR_BIT)); else wanted=$((current | NR_BIT)); fi
    if [ "$wanted" != "$current" ]; then
        write_mask "$target_sub" "$slot" "$current" "$wanted" "$require_data" || fail switch-failed
    fi
    rm -f "$STATE/$target_sub" || fail state-error
done
echo "$action-ok"
