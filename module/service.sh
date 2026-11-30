#!/system/bin/sh
MODDIR=${0%/*}
. "$MODDIR/bin/common.sh"
. "$MODDIR/bin/radio.sh"

exec 8>"$RUN/service.lock" || exit 1
flock -n 8 || exit 0

sleep_pid=
holding_radio=0
stop_service() {
    trap '' INT TERM HUP
    if [ -n "$sleep_pid" ]; then kill "$sleep_pid" 2>/dev/null; wait "$sleep_pid" 2>/dev/null; fi
    if [ "$holding_radio" = 1 ]; then cleanup_radio; fi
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

update_mask() {
    local wanted="$1" why="$2" next_phase="$3" next_time="$4" next_backoff="$5"
    save_state "$sub" "$original" "$wanted" "$why" "$next_phase" "$next_time" "$next_backoff" "$boot_id" || return 1
    local result=0
    write_mask "$sub" "$slot" "$mask" "$wanted" 1 || result=$?
    if [ "$result" = 0 ]; then
        printf '%s\n' "$now" > "$RUN/last.$sub"
        log "订阅 $sub / slot $slot 更新 NR 许可 ($why/$next_phase)"
        return 0
    fi
    if [ "$(read_mask "$slot")" = "$mask" ]; then
        if [ "$owned" = 1 ]; then
            save_state "$sub" "$original" "$applied" "$reason" "$phase" "$deadline" "$backoff" "$boot_id"
        else
            rm -f "$STATE/$sub"
        fi
    fi
    [ "$result" = 2 ] || log "订阅 $sub / slot $slot 更新 NR 许可失败或已延后"
    return 1
}

restore_other_subs() {
    local path old_sub old_slot
    for path in "$STATE"/*; do
        [ -f "$path" ] || continue
        old_sub=${path##*/}
        uint "$old_sub" && [ "$old_sub" != "$sub" ] || continue
        old_slot=$(sub_slot "$map" "$old_sub") || continue
        restore_state "$old_sub" "$old_slot"
    done
}

decide() {
    cleanup_radio || return
    if [ -e "$MODDIR/disable" ] || [ -e "$MODDIR/remove" ]; then
        restore_all
        return
    fi
    local sub slot map mask now owned original applied reason phase deadline backoff state_boot extra
    local temp cap charging hot_at cool_at hot=0 low=0 sample call_state nr rsrp band weak=0 threshold target last=0 reason_to_apply
    sub=$(data_sub) && map=$(subscriptions) && slot=$(sub_slot "$map" "$sub") || return
    [ "$(slot_sub "$map" "$slot")" = "$sub" ] || return
    restore_other_subs
    mask=$(read_mask "$slot") && now=$(uptime_seconds) || return
    owned=0
    if [ -f "$STATE/$sub" ]; then
        if read_state "$sub" && [ "$mask" = "$applied" ]; then
            owned=1
        else
            rm -f "$STATE/$sub"
        fi
    fi

    if [ "$cfg_netmode" != auto ]; then
        target=$((mask & ~NR_BIT))
        if [ "$cfg_netmode" = 5g ]; then target=$((mask | NR_BIT)); fi
        [ "$target" -ne "$mask" ] && [ "$target" -ne 0 ] || return
        [ "$owned" = 1 ] || original=$mask
        update_mask "$target" "force$cfg_netmode" blocked 0 0
        return
    fi

    if [ "$owned" = 1 ]; then
        case "$reason" in force*) restore_state "$sub" "$slot"; return ;; esac
    elif [ "$((mask & NR_BIT))" -eq 0 ]; then
        return
    fi
    if [ -f "$RUN/last.$sub" ]; then
        read -r last < "$RUN/last.$sub" && uint "$last" || last=0
        if [ "$((now - last))" -lt "$cfg_cooldown" ] && [ "$phase" != observe ]; then return; fi
    fi

    read_battery
    [ -n "$temp" ] && [ "$charging" != unknown ] || return
    if [ "$cfg_lowbat_enable" = 1 ] && [ "$charging" = 0 ] && [ -z "$cap" ]; then return; fi
    hot_at=$cfg_temp_high cool_at=$cfg_temp_low
    if [ "$charging" = 1 ]; then hot_at=$cfg_temp_critical cool_at=$cfg_temp_low_chg; fi
    [ "$temp" -lt "$hot_at" ] || hot=1
    if [ "$cfg_lowbat_enable" = 1 ] && [ "$charging" = 0 ] && [ "$cap" -le "$cfg_lowbat" ]; then low=1; fi

    if [ "$owned" = 1 ] && [ "$phase" = blocked ]; then
        if [ "$reason" = hot ] && [ "$temp" -gt "$cool_at" ]; then return; fi
        if [ "$reason" = lowbat ] && [ "$cfg_lowbat_enable" = 1 ] && [ "$charging" = 0 ] &&
            [ "$cap" -le "$((cfg_lowbat + 3))" ]; then return; fi
        [ "$hot$low" = 00 ] || return
        if [ "$reason" = weak ] && { [ "$cfg_sig_thres" = 0 ] || { [ "$charging" = 1 ] && [ "$cfg_skip_charging" = 1 ]; }; }; then
            restore_state "$sub" "$slot"
        elif [ "$now" -ge "$deadline" ]; then
            if [ "$reason" = weak ]; then
                update_mask "$original" weak probe "$((now + 90 + cfg_probe_window))" "$backoff"
            else
                update_mask "$original" "$reason" observe "$((now + 90))" 0
            fi
        fi
        return
    fi

    if [ "$hot" = 1 ] || [ "$low" = 1 ]; then
        nr_registered "$slot" || return
        [ "$owned" = 1 ] || original=$mask
        reason_to_apply=lowbat
        [ "$hot" = 0 ] || reason_to_apply=hot
        target=$((mask & ~NR_BIT))
        [ "$target" -ne 0 ] || return
        update_mask "$target" "$reason_to_apply" blocked "$((now + cfg_cooldown))" 0
        return
    fi

    if [ "$owned" = 1 ] && [ "$phase" = observe ]; then
        [ "$now" -ge "$deadline" ] || return
        if ! nr_registered "$slot"; then
            calls_idle && airplane_off || return
            rm -f "$STATE/$sub" || return
            if refresh_mask "$sub" "$slot" "$mask" 1; then
                log "订阅 $sub 放开 NR 后未注册，已尝试一次掩码刷新"
            fi
        else
            rm -f "$STATE/$sub"
        fi
        return
    fi
    if [ "$cfg_sig_thres" = 0 ] || { [ "$charging" = 1 ] && [ "$cfg_skip_charging" = 1 ]; }; then
        if [ "$owned" = 1 ]; then rm -f "$STATE/$sub"; fi
        return
    fi
    if [ "$owned" = 1 ] && [ "$now" -lt "$deadline" ]; then return; fi
    sample=$(telephony_snapshot "$slot") || return
    read -r call_state nr rsrp band <<EOF
$sample
EOF
    [ "$call_state" = idle ] || return
    case "$(slot_type "$slot" "$(getprop gsm.network.type)")" in NR|NR_*) nr=1 ;; esac
    threshold=$((cfg_sig_thres + cfg_n78_aggr * band * 3))
    if [ "$owned" = 1 ]; then
        if [ "$nr" = 1 ] && [ "$rsrp" -ne 0 ] && [ "$rsrp" -lt "$cfg_sig_good" ]; then
            backoff=$((backoff * 2))
            [ "$backoff" -le 3600 ] || backoff=3600
            weak=1
        elif [ "$nr" = 0 ]; then
            save_state "$sub" "$original" "$applied" weak observe "$now" "$backoff" "$boot_id"
        else
            rm -f "$STATE/$sub"
        fi
    elif [ "$nr" = 1 ] && [ "$rsrp" -ne 0 ] && [ "$rsrp" -lt "$threshold" ]; then
        original=$mask
        backoff=$cfg_probe_interval
        weak=1
    fi
    [ "$weak" = 1 ] || return
    target=$((mask & ~NR_BIT))
    [ "$target" -ne 0 ] || return
    [ "$backoff" -ge "$cfg_cooldown" ] || backoff=$cfg_cooldown
    update_mask "$target" weak blocked "$((now + backoff))" "$backoff"
}

while :; do
    if radio_lock; then
        holding_radio=1
        load_config
        if [ ! -e "$CONF" ]; then write_config || log '无法初始化配置'; fi
        decide
        holding_radio=0
    fi
    exec 9>&-
    pause "${cfg_interval:-120}"
done
