#!/system/bin/sh
MODDIR=${0%/*}
. "$MODDIR/bin/common.sh"
. "$MODDIR/bin/radio.sh"
attempt=0
until radio_lock; do
    attempt=$((attempt + 1))
    [ "$attempt" -lt 10 ] || { log '卸载恢复延后：无线电操作仍在进行'; exit 1; }
    sleep 1
done
if ! cleanup_radio; then
    log '卸载时清理无线电状态失败'
    exit 1
fi
if ! restore_all; then
    log '卸载时未能恢复所有订阅，请检查系统网络设置'
    exit 1
fi
radio_unlock
