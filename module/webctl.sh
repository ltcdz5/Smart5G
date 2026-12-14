#!/system/bin/sh
MODDIR=${0%/*}
[ "$MODDIR" != "$0" ] || MODDIR=.
. "$MODDIR/bin/common.sh" || exit 1
. "$MODDIR/bin/radio.sh" || exit 1

fail() { printf '%s\n' "$*" >&2; exit 1; }

save_config() {
    local pair key value seen=' ' apply_mode=
    [ "$#" -gt 0 ] || fail '没有要保存的参数'
    radio_lock || fail '无线操作正忙，请稍后重试'
    load_config
    for pair do
        case "$pair" in *=*) ;; *) fail '参数格式应为 key=value' ;; esac
        key=${pair%%=*} value=${pair#*=}
        valid_value "$key" "$value" && [ "$value" != -0 ] || fail "无效参数：$key"
        case "$seen" in *" $key "*) fail "参数重复：$key" ;; esac
        seen="$seen$key "
        export "cfg_$key=$value"
        [ "$key" = netmode ] && apply_mode=$value
    done
    for key in $CONFIG_KEYS; do
        valid_value "$key" "$(config_value "$key")" || fail "参数超出范围：$key"
    done
    config_relations || fail '降温阈值须低于对应高温阈值；启用信号判断时，好信号阈值须高于加严后的弱信号阈值'
    write_config || fail '写入配置失败'
    if [ -n "$apply_mode" ]; then
        . "$MODDIR/bin/policy.sh"
        trap 'stop_radio_operation' HUP INT TERM
        if ! { [ ! -e "$MODDIR/disable" ] && [ ! -e "$MODDIR/remove" ] &&
            boot_id=$(cat /proc/sys/kernel/random/boot_id) && decide mode; }; then
            printf 'saved-deferred\n'
            return 0
        fi
    fi
    radio_unlock
    printf 'saved\n'
}

status_json() {
    local map data row slot='' sim='' network='' nr=unknown all mask sample
    load_config
    all=$(getprop gsm.network.type 2>/dev/null)
    if data=$(data_sub) && map=$(subscriptions); then
        row=$(printf '%s\n' "$map" | awk -v want="$data" '
            $1==want { count++; slot=$2; sub(/^[0-9]+ [0-9]+ [^ ]+ */, ""); row=slot " " $0 }
            END { if (count==1) print row }')
        IFS=' ' read -r slot sim <<EOF
$row
EOF
        if uint "$slot"; then
            network=$(slot_type_display "$slot" "$all")
            case "$network" in LTE|LTE_CA)
                if sample=$(telephony_snapshot "$slot"); then
                    set -- $sample
                    [ "$2" != 1 ] || network=NR_NSA
                fi ;;
            esac
            if mask=$(read_mask "$slot" "$map"); then nr=$(( (mask & NR_BIT) != 0 )); fi
        fi
    fi
    read_battery
    export network="${network:-unknown}" all_slots="$all" data_slot="$slot" data_sim="$sim"
    export nr_allowed="$nr" temp cap charging
    tail -n 12 "$LOG" 2>/dev/null | LC_ALL=C awk -v config="$CONFIG_KEYS" '
        function quote(text,    out,pos,ch) {
            out="\""
            for (pos=1;pos<=length(text);pos++) {
                ch=substr(text,pos,1); out=out ((ch in esc) ? esc[ch] : ch)
            }
            return out "\""
        }
        function field(key,value) { printf "%s:%s,", quote(key), quote(value) }
        BEGIN {
            for (num=0;num<32;num++) esc[sprintf("%c",num)]=sprintf("\\u%04x",num)
            esc["\""]="\\\""; esc["\\"]="\\\\"
            printf "{"
            count=split("network all_slots data_slot data_sim nr_allowed charging temp cap", keys, " ")
            for (idx=1;idx<=count;idx++) field(keys[idx],ENVIRON[keys[idx]])
            count=split(config,keys," ")
            for (idx=1;idx<=count;idx++) field(keys[idx],ENVIRON["cfg_" keys[idx]])
        }
        { logtext=logtext (NR==1 ? "" : "\n") $0 }
        END { print "\"log\":" quote(logtext) "}" }'
}

case "$1" in
    save) shift; save_config "$@" ;;
    json) status_json ;;
    4g|5g|refresh|status) exec sh "$MODDIR/bin/netmode.sh" "$1" ;;
    *) fail 'usage: webctl.sh json|save key=value...|4g|5g|refresh|status' ;;
esac
