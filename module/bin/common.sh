CONF=/data/adb/smart5g.conf
LOG=/data/adb/smart5g.log
STATE=/data/adb/.smart5g-state
RUN=/dev/.smart5g
BATTERY=/sys/class/power_supply/battery

umask 077
mkdir -p "$RUN" || exit 1

uint() {
    case "$1" in ''|*[!0-9]*|0[0-9]*) return 1 ;; esac
    [ "${#1}" -le 10 ]
}

integer_in() {
    [ "$1" != -0 ] && uint "${1#-}" && [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
}

valid_value() {
    case "$1" in
        netmode) case "$2" in auto|4g|5g) return 0 ;; esac ;;
        interval) integer_in "$2" 30 600; return ;;
        temp_high|temp_low|temp_critical|temp_low_chg) integer_in "$2" 20 70; return ;;
        sig_thres) [ "$2" = 0 ] || integer_in "$2" -140 -60; return ;;
        sig_good) integer_in "$2" -140 -50; return ;;
        lowbat) integer_in "$2" 0 96; return ;;
        cooldown|probe_interval) integer_in "$2" 60 3600; return ;;
        probe_window) integer_in "$2" 5 120; return ;;
        lowbat_enable|n78_aggr|skip_charging|refresh_airplane)
            [ "$2" = 0 ] || [ "$2" = 1 ]; return ;;
    esac
    return 1
}

read_config() {
    local line key value
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%%#*}
        case "$line" in *=*) ;; *) continue ;; esac
        set -f
        set -- $line
        set +f
        [ "$#" -eq 1 ] || continue
        key=${1%%=*} value=${1#*=}
        if valid_value "$key" "$value"; then export "cfg_$key=$value"; fi
    done < "$1"
}

config_relations() {
    [ "$cfg_temp_low" -lt "$cfg_temp_high" ] &&
        [ "$cfg_temp_low_chg" -lt "$cfg_temp_critical" ] &&
        { [ "$cfg_sig_thres" = 0 ] || [ "$cfg_sig_good" -gt "$((cfg_sig_thres + cfg_n78_aggr * 3))" ]; }
}

load_config() {
    read_config "$MODDIR/smart5g.conf.template" || :
    if [ -r "$CONF" ]; then read_config "$CONF"; fi
    if ! config_relations; then
        if [ "$cfg_temp_low" -ge "$cfg_temp_high" ]; then cfg_temp_low=36; cfg_temp_high=40; fi
        if [ "$cfg_temp_low_chg" -ge "$cfg_temp_critical" ]; then cfg_temp_low_chg=42; cfg_temp_critical=45; fi
        if [ "$cfg_sig_thres" != 0 ] && [ "$cfg_sig_good" -le "$((cfg_sig_thres + cfg_n78_aggr * 3))" ]; then
            cfg_sig_good=$((cfg_sig_thres + cfg_n78_aggr * 3 + 1))
        fi
    fi
}

CONFIG_KEYS='netmode interval temp_high temp_low temp_critical temp_low_chg sig_thres sig_good lowbat lowbat_enable n78_aggr skip_charging cooldown probe_interval probe_window refresh_airplane'

config_value() {
    case "$1" in
        netmode)         printf '%s' "$cfg_netmode" ;;
        interval)        printf '%s' "$cfg_interval" ;;
        temp_high)       printf '%s' "$cfg_temp_high" ;;
        temp_low)        printf '%s' "$cfg_temp_low" ;;
        temp_critical)   printf '%s' "$cfg_temp_critical" ;;
        temp_low_chg)    printf '%s' "$cfg_temp_low_chg" ;;
        sig_thres)       printf '%s' "$cfg_sig_thres" ;;
        sig_good)        printf '%s' "$cfg_sig_good" ;;
        lowbat)          printf '%s' "$cfg_lowbat" ;;
        lowbat_enable)   printf '%s' "$cfg_lowbat_enable" ;;
        n78_aggr)        printf '%s' "$cfg_n78_aggr" ;;
        skip_charging)   printf '%s' "$cfg_skip_charging" ;;
        cooldown)        printf '%s' "$cfg_cooldown" ;;
        probe_interval)  printf '%s' "$cfg_probe_interval" ;;
        probe_window)    printf '%s' "$cfg_probe_window" ;;
        refresh_airplane) printf '%s' "$cfg_refresh_airplane" ;;
        *)               return 1 ;;
    esac
}

write_config() {
    local key temp
    temp=$(mktemp "$CONF.XXXXXX") || return 1
    {
        for key in $CONFIG_KEYS; do printf '%s=%s\n' "$key" "$(config_value "$key")"; done
    } > "$temp" && mv -f "$temp" "$CONF" && return 0
    rm -f "$temp"
    return 1
}

log() {
    local size
    if [ -f "$LOG" ]; then
        size=$(stat -c %s "$LOG" 2>/dev/null) || size=0
        if [ "$size" -ge 65536 ]; then
            tail -n 40 "$LOG" > "$LOG.tmp" && mv -f "$LOG.tmp" "$LOG"
        fi
    fi
    printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOG"
}

radio_lock() {
    exec 9>"$RUN/radio.lock" || return 1
    flock -n 0 <&9
}

radio_unlock() {
    exec 9>&-
}

uptime_seconds() {
    local uptime rest
    IFS=' ' read -r uptime rest < /proc/uptime || return 1
    printf '%s\n' "${uptime%%.*}"
}

read_battery() {
    temp= cap= charging=unknown
    if read -r temp 2>/dev/null < "$BATTERY/temp" && integer_in "$temp" -500 1500; then
        temp=$((temp / 10))
    else
        temp=
    fi
    if ! { read -r cap 2>/dev/null < "$BATTERY/capacity" && integer_in "$cap" 0 100; }; then cap=; fi
    local status
    if read -r status 2>/dev/null < "$BATTERY/status"; then
        case "$status" in
            Charging|Full) charging=1 ;;
            Discharging|'Not charging') charging=0 ;;
        esac
    fi
}

dump_fields() {
    local snapshot_file status
    snapshot_file=$(mktemp "$RUN/$2.XXXXXX") || return 1
    if timeout "$1" dumpsys "$2" 2>/dev/null > "$snapshot_file"; then
        shift 2
        awk "$@" "$snapshot_file"
        status=$?
    else
        status=1
    fi
    rm -f "$snapshot_file"
    return "$status"
}

subscriptions() {
    dump_fields 4 isub '
        /SubscriptionInfoInternal/ {
            if (!match($0, /(^|[,{[:space:]])id=[0-9]+/)) next
            id=substr($0, RSTART, RLENGTH); sub(/.*id=/,"",id)
            if (!match($0, /simSlotIndex=[0-9]+/)) next
            slot=substr($0, RSTART+13, RLENGTH-13)
            name=""
            if (match($0, /displayName=/)) {
                name=substr($0,RSTART+RLENGTH); sub(/[[:space:]]+[[:alnum:]_]+=.*/,"",name); sub(/[,}].*$/,"",name)
            }
            mask="-"
            if (match($0, /allowedNetworkTypesForReasons=[^[:space:]]+/)) {
                reasons=substr($0,RSTART,RLENGTH); sub(/^[^=]*=/,"",reasons)
                if (match(reasons, /(^|,)user=[0-9]+(,|]|}|$)/)) {
                    mask=substr(reasons,RSTART,RLENGTH); sub(/.*=/,"",mask); sub(/[^0-9]$/,"",mask)
                }
            }
            if (!seen[id,slot]++) print id, slot, mask, name
        }'
}

data_sub() {
    local sub
    sub=$(timeout 3 settings get global multi_sim_data_call 2>/dev/null) && uint "$sub" || return 1
    printf '%s\n' "$sub"
}

sub_slot() {
    printf '%s\n' "$1" | awk -v want="$2" '$1==want {slot=$2; count++} END {if(count==1) print slot; else exit 1}'
}

slot_sub() {
    printf '%s\n' "$1" | awk -v slot="$2" '$2==slot {subid=$1; count++} END {if(count==1) print subid; else exit 1}'
}

slot_type() {
    local types="$2" slot="$1" last=""
    [ -n "$types" ] || return 1
    while [ "$slot" -gt 0 ]; do
        case "$types" in *,*) types=${types#*,} ;; *) return 1 ;; esac
        slot=$((slot - 1))
    done
    last=${types%%,*}
    [ -n "$last" ] || return 1
    printf '%s\n' "$last"
}

slot_type_display() {
    slot_type "$1" "$2" && return 0
    local types="$2" slot="$1"
    [ -n "$types" ] || return 1
    while [ "$slot" -gt 0 ]; do
        case "$types" in *,*) types=${types#*,} ;; *) break ;; esac
        slot=$((slot - 1))
    done
    types=${types%%,*}
    [ -n "$types" ] || return 1
    printf '%s\n' "$types"
}

telephony_snapshot() {
    dump_fields 3 telephony.registry -v want="$1" '
        /^[[:space:]]*Phone Id=[0-9]+[[:space:]]*$/ {
            phone=$0; sub(/.*=/,"",phone); phone+=0; active=1; seen[phone]=1; next
        }
        /^[[:space:]]*(local logs|registrations|listen logs)[ :]/ {active=0}
        active && /^[[:space:]]*mCallState=[012][[:space:]]*$/ {
            call=$0; sub(/.*=/,"",call); calls[phone]=1; if (call+0) busy=1
        }
        active && phone==want && /^[[:space:]]*mServiceState=/ {
            if ($0 ~ /[nN][rR][sS]tate[ =:]+CONNECTED([^[:alnum:]_]|$)/) nr=1
            if ($0 ~ /domain=PS [^{}]*registrationState=(HOME|ROAMING) [^{}]*accessNetworkTechnology=NR([ ,}]|$)/) nr=1
            if ($0 ~ /CellIdentityNr[^}]*mBands[ =]+\[([0-9 ]+,)*[ ]*78[ ]*[,\]]/) n78=1
        }
        active && phone==want && /^[[:space:]]*mTelephonyDisplayInfo=/ {
            if ($0 ~ /overrideNetwork=NR_(NSA|ADVANCED|NSA_MMWAVE)([ ,}]|$)/) nr=1
        }
        active && phone==want && /^[[:space:]]*mSignalStrength=/ && /CellSignalStrengthNr/ {
            if (match($0, /ssRsrp[[:space:]]*=[[:space:]]*-[0-9]+/)) {
                value=substr($0,RSTART,RLENGTH); sub(/.*=/,"",value)
                if (value+0 >= -156 && value+0 <= -30) rsrp=value+0
            }
        }
        active && phone==want && /^[[:space:]]*mPhysicalChannelConfigs=/ {
            line=$0
            while (match(line, /\{[^{}]+\}/)) {
                channel=substr(line,RSTART,RLENGTH); line=substr(line,RSTART+RLENGTH)
                if (channel ~ /mNetworkType[ =:]+(NR|20)([, }]|$)/ &&
                    channel ~ /mBand(s)?[ =:]+(78([, }]|$)|\[([0-9 ]+,)*[ ]*78([ ]*,|[ ]*\]))/) n78=1
            }
        }
        END {
            count=0; unknown=0
            for (id in seen) {count++; if (!(id in calls)) unknown=1}
            if (busy) callstate="busy"; else if (count && !unknown) callstate="idle"; else callstate="unknown"
            printf "%s %d %d %d\n", callstate, nr, rsrp, n78
        }'
}

audio_idle() {
    local mode
    mode=$(dump_fields 3 audio '/Actual mode/ {print $NF; exit}') || return 1
    case "$mode" in MODE_NORMAL|0) return 0 ;; esac
    return 1
}

calls_idle() {
    local sample
    sample=$(telephony_snapshot -1) || return 1
    [ "${sample%% *}" = idle ] && audio_idle
}
