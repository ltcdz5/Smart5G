#!/system/bin/sh
MODDIR=${0%/*}
. "$MODDIR/bin/common.sh"
. "$MODDIR/bin/radio.sh"
. "$MODDIR/bin/policy.sh"

exec 8>"$RUN/service.lock" || exit 1
flock -n 0 <&8 || exit 0

sleep_pid=
holding_radio=0
stop_service() {
    trap '' INT TERM HUP
    if [ -n "$sleep_pid" ]; then kill "$sleep_pid" 2>/dev/null; wait "$sleep_pid" 2>/dev/null; fi
    if [ "$holding_radio" = 1 ]; then cleanup_radio; radio_unlock; fi
    exit 0
}
trap stop_service INT TERM HUP

pause() {
    sleep "$1" 8>&- &
    sleep_pid=$!
    wait "$sleep_pid"
    sleep_pid=
}

attempt=0
while [ "$(getprop sys.boot_completed)" != 1 ]; do
    [ "$attempt" -lt 120 ] || exit 1
    pause 1
    attempt=$((attempt + 1))
done

boot_id=$(cat /proc/sys/kernel/random/boot_id) || exit 1
log 'Smart5G 守护已启动'

while :; do
    if radio_lock; then
        holding_radio=1
        load_config
        if [ ! -e "$CONF" ]; then write_config || log '无法初始化配置'; fi
        decide
        radio_unlock
        holding_radio=0
    fi
    pause "${cfg_interval:-120}"
done
