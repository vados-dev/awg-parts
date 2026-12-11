#!/usr/bin/env bash

set -o pipefail

#-> Colors:
_c() { [ $# == 0 ] && printf "\e[0m" || printf "$1" | sed 's/\(.\)/\1;/g;s/\([SDIUFNHT]\)/2\1/g;s/\([KRGYBMCW]\)/3\1/g;s/\([krgybmcw]\)/4\1/g;y/SDIUFNHTsdiufnhtKRGYBMCWkrgybmcw/12345789123457890123456701234567/;s/^\(.*\);$/\\e[\1m/g'; }
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then cecho() { printf "$(_c "$1")%b\033[0m\n" "$2"; }; ok_color() { cecho Gs "$*"; }; err_color() { cecho Rs "$*"; }; else cecho() { printf '%b\n' "$2"; }; ok_color() { echo "$*"; }; err_color() { echo "$*"; }; fi
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then cprintf() { printf "$(_c "$1")%b" "$2"; }; else cprintf() { printf '%b' "$2"; }; fi

#-> Dynamic vars:
SELF="$(readlink -f "${BASH_SOURCE[0]}")"
SELF_DIR="$(dirname "${SELF}")"
PARENT_DIR="$(dirname "${SELF_DIR}")"

ME_SELF="${SELF##*/}"
ME_CLEAN="${ME_SELF%.*}"

me_name="${0##*/}"
ARGS=( "$@" )

### Переменные для NetworkManager Command Line Interface (nmcli):
#################################################################
NM_IF="${1:-awg-tun0}"

NMCONF="${VPN_CONFIGS:-/etc/VPN/configs}/nmcli"
NMIMPORT="${NMCONF}/import/${NM_IF}.conf"

#-> Static vars:
PROGRAM="nmcli-manager"
# Выводить отладочные сообщения
dbg=1

LINE='━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
hdr() { cecho sB ${LINE}; cecho sW "  $*"; cecho sB ${LINE}; }
ok_box() { cecho sG ${LINE}; cecho sW "  $*"; cecho sG ${LINE}; }
cmd() { cecho sY "[✨]#: $(printf '%q ' "$@")" >&2; }
answer_box() { cecho sY " ⚡ $*"; }
ok() { local rc="$?" m="${1:-}"; [ -z "$m" ] && m="rc=${rc}"; [ "$rc" -eq 0 ] && ok_color " √ $m" || err_color " ✘ $m"; return "$rc"; }
log()  { cecho sB " 📋 INFO: [$me_name] - $*."; }
warn() { cprintf sY " ⚡ WARN:" >&2; cprintf sW " [$me_name] - $*." >&2; printf '\n' >&2; }
err()  { cprintf R  " ⚫ ERROR:" >&2; cprintf sW " [$me_name] - $*!" >&2; printf '\n' >&2; }
die()  { cprintf sR " ❌ CRITICAL: [$me_name] - $*!" >&2; printf '\n' >&2; exit 1; }
prompt_yn() { local d="${2,,}"; [ "$d" = "y" ] && cprintf sW "$1 [Y/n]: " || cprintf sW "$1 [y/N]: "; }

ask() { local a d="${2:-Y}"; if [ -t 0 ]; then read -r -p "$(prompt_yn "${1:-Продолжить?}" "$d")" a < /dev/tty; a="${a:-$d}"; case "${a,,}" in y|yes) return 0;; *) return 1;; esac; else tg_ask "$1"; fi; }
overlay_cmd() { local fork="$1"; shift; [ "$1" = "--" ] && shift; local out rc v msg; out="$("$@")"; rc=$?; RC=$rc; OUT="$out"; if [ "$fork" = "--" ]; then if [ "$rc" -eq 0 ] && [[ "$out" =~ (${DEF_OK_RE}) ]]; then v=0; msg="$out"; elif [ "$rc" -eq 0 ] && [ -z "$out" ]; then v=0; msg="успех без вывода"; elif [[ "$out" =~ (${DEF_FAIL_RE}) ]] || [ "$rc" -ne 0 ]; then v=1; msg="$out"; else [ "$dbg" -eq 1 ] && answer_box "Неожиданный вывод: ${out:-пусто}"; [ "${TG_NOTIFY:-0}" = 1 ] && tg_notify "${me_name}: неожиданный вывод: ${out:-пусто}"; v=1; msg=""; fi; [ "$v" -eq 0 ]; ok "$msg"; return "$v"; fi; [[ "$(declare -p "$fork" 2>/dev/null)" == "declare -A"* ]] || die "overlay_cmd: '$fork' — не ассоциативный массив"; local tk="${fork}[true]" fk="${fork}[false]" ak="${fork}[answer]"; local ok_re="${!tk}" fail_re="${!fk}" ans_re="${!ak}"; if [ "$rc" -eq 0 ] && [ -n "$ok_re" ] && [[ "$out" =~ ($ok_re) ]]; then v=0; elif [ -n "$fail_re" ] && [[ "$out" =~ ($fail_re) ]]; then v=1; elif [ "$rc" -ne 0 ]; then v=1; else v=2; fi; return "$v"; }
input_cmd()   { [ "$dbg" -eq 1 ] && cmd "${@:3}"; overlay_cmd "$@"; }
run_cmd()     { [ "$dbg" -eq 1 ] && cmd "$@"; "$@"; }

confirm() { local a; [ "${AUTO_MODE:-0}" = "1" ] && { log "Автоподтверждение: -y"; return 0; }; [ -t 0 ] || [ -t 1 ] || die "Нет интерактивного терминала — используйте -y"; read -r -p "$(prompt_yn "${1:-Уверены?}" "${2:-n}")" a < /dev/tty || die "Поток ввода закрыт — используйте -y"; a="${a:-${2:-n}}"; case "${a,,}" in y|yes) return 0;; *) warn "Отменено пользователем"; exit 0;; esac; }

#
source "${SELF_DIR}/.menu-env"

### Функции подменю "NetworkManager"
####################################
#nmcli_show_conn() {
#nm_show_conn=$(nmcli -c yes con show | awk '{print "    " $0}')
#printf "\n    List connections:${nc}\n%s${nc}\n" "${nm_show_conn}";
#}

nmcli_show_devices() {
nm_show_dev=$(nmcli d show | awk '{print "    " $0}')
printf "${bnc}\n    List connections:\n%s${nc}\n" "${nm_show_dev}";
}

nmcli_import_con() {
ask "Импортировать конфиг из файла:[${nc}${NMCLI_DEF_CONF}${bnc}]?" "" iconf;
[[ -z "$iconf" ]] && iconf="$NMCLI_DEF_CONF"
_imp=$(nmcli c import type amneziawg file ${iconf} | awk '{print "    " $0}')
printf "\n    Импорт конфига $iconf:${byel}\n%s\n${nc}" "${_imp}";
_conName=$(nmcli -c yes con modify ${NMCLI_DEF_IFACE} connection.interface-name ${NMCLI_DEF_IFACE} | awk '{print "    " $0}')
printf "\n    Применяю имя соединения ${NMCLI_DEF_IFACE}:${bgrn} %s\n${nc}" "${_conName}";
nmcli_add2zone
nmcli_up
}

nmcli_create_con() {
nmcli_show_conn
ask "Создать соединение:[${nc}${NMCLI_DEF_IFACE}${bnc}]?" "" cname;
[[ -z "$cname" ]] && cname="$NMCLI_DEF_IFACE"
_add=$(nmcli c add type vpn ifname '*' vpn-type amneziawg con-name ${cname} | awk '{print "    " $0}')
printf "\n    Создание соединения $cname:${bgrn}\n%s\n${nc}" "${_add}";
}

nmcli_remove_con() {
ask "Удалить соединение:[${nc}${NMCLI_DEF_IFACE}${bnc}]?" "" rmname;
[[ -z "$rmname" ]] && rmname="$NMCLI_DEF_IFACE"
_del=$(nmcli c del ${rmname} | awk '{print "    " $0}')
printf "\n    Удаление соединения $rmname:${bred}\n%s\n${nc}" "${_del}";
}

# Set interface private key
#nmcli c modify ${NAME} vpn.data "local-private-key=YAnL1JqN5iMHW2kHbNfT9xLqX5vBz1mQWc8p3Kf9R0E="

# Set peer public key
#nmcli c modify ${NAME} vpn.data "peer-1-public-key=XbK2mPw8nR4tY6vLqZ9hF1cJ3sA5gD7eB9uG2pK0M="

# Set peer endpoint
#nmcli c modify ${NAME} vpn.data "peer-1-endpoint='${ENDPOINT}:${ENDPOINT_PORT}'"

# Set peer allowed IPs
#nmcli c modify ${NAME} vpn.data "peer-1-allowed-ips='${ALLOWED_IPS}'"

# Activate the connection
nmcli_up() {
nmcli_show_conn
ask "  Поднять соединение:[${nc}${NMCLI_DEF_IFACE}|n${bnc}]?" "" upname;
[[ "$upname" == "n" ]] && return 0;
[[ -z "$upname" ]] && upname="$NMCLI_DEF_IFACE"
_up=$(nmcli -c yes con up ${upname} | awk '{print "    " $0}')
printf "\n    Поднимаю соединение $upname:${bgrn}\n%s\n${nc}" "${_up}";
local auto=""

ask_yn "  Добавить соединение ${byel}${upname}${bnc} в автозагрузку?" "y" auto
if [[ "$auto" != "yes" ]]; then
    return 0
else
    on_auto=$(nmcli connection modify ${upname} connection.autoconnect yes | awk '{print "    " $0}')
    local -i priority=-905
    priority_auto=$(nmcli connection modify ${upname} connection.autoconnect-priority ${priority} | awk '{print "    " $0}')
    local retries=15
    retries_auto=$(nmcli connection modify ${upname} connection.autoconnect-retries ${retries} | awk '{print "    " $0}')
    printf "\n    Соединение $upname:${bgrn} %s\n${nc}" "добавлено в автозагрузку $on_auto";
    printf "\n    Для соединения $upname, выставлен приоритет:${bgrn}%d %s\n${nc}" ${priority} "$priority_auto";
    printf "\n    Для соединения $upname, установлено ${bgrn}%d неудачных попыток подключения %s\n${nc}" ${retries} "$retries_auto";
fi
}

# Deactivate the connection
nmcli_down() {
nmcli_show_conn
ask "  Погасить соединение: [${nc}${NMCLI_DEF_IFACE}|n${bnc}]?" "" downname;
[[ "$downname" == "n" ]] && return 0;
[[ -z "$downname" ]] && downname="$NMCLI_DEF_IFACE"
_down=$(nmcli -c yes con down ${downname} | awk '{print "    " $0}')
printf "\n    Гашу соединение $downname:${bred}\n%s\n${nc}" "${_down}";
off_auto=$(nmcli connection modify ${downname} connection.autoconnect no | awk '{print "    " $0}')
printf "\n    Соединение $downname:${bred} %s\n${nc}" "удалено из автозагрузки $off_auto";
}

nm_restart() {
_nm_restart="$(systemctl restart NetworkManager.service | awk '{print "    " $0}')"
printf "\n    Перезапуск NetworkManager:${bgrn} %s\n${nc}" ${_nm_restart};
}

# add connection to zone
nmcli_add2zone() {
ask "    Добавить соединение ${NMCLI_DEF_IFACE} в зону: [${nc}${NMCLI_DEF_ZONE}|n${bnc}]?" "${NMCLI_DEF_ZONE}" add2zone;
[[ "$add2zone" == "n" ]] && return 0;
[[ -z "$zonename" ]] && add2zone=${NMCLI_DEF_ZONE}
_add2zone=$(nmcli -c yes con modify ${NMCLI_DEF_IFACE} connection.zone ${add2zone} | awk '{print "    " $0}')
printf "\n    Добавляю соединение ${NMCLI_DEF_IFACE}:${bgrn} %s\n${nc}" "${_add2zone}";
nm_restart
fwreload
nmcli_up
}

# remove connection from zone
nmcli_delFromZone() {
ask_yn "  Удалить соединение ${byel}${NMCLI_DEF_IFACE}${bnc} из зоны: [${nc}${NMCLI_DEF_ZONE}?" "y" delzone
if [[ "$delzone" != "yes" ]]; then
    return 0
else
_delzone=$(nmcli -c yes con modify ${NMCLI_DEF_IFACE} connection.zone "" | awk '{print "    " $0}')
printf "\n    Удаляю соединение ${NMCLI_DEF_IFACE} из зоны ${bred} %s\n${nc}" "${_delzone}";
nm_restart
fwreload
nmcli_up
fi
}

declare menuItems=(
    "1. Просмотр соединений"
    "2. Просмотр девайсов"
    "3. NetworkManager User Interface"
    "4. Импорт соединения"
    "5. Создать соединение"
    "6. Удалить соединение"
    "7. Поднять соединение"
    "8. Погасить соединение"
    "9. Добавить соединение в зону"
    "10. Удалить соединение из зоны"
    "11. Просмотр Окружения"
)
declare menuActions=(
    nmls
    nmcli_show_devices
    nmtui
    nmcli_import_con
    nmcli_create_con
    nmcli_remove_con
    nmcli_up
    nmcli_down
    nmcli_add2zone
    nmcli_delFromZone
    nmcli_show_env
)
declare menuTitle=" Меню NetworkManager"
declare menuFooter=" Enter=Выбор, навигация Up/Down/First number/letter"
declare menuWidth=79
declare menuLeft=25
declare menuHighlight="$(_c Ys)"

menu_show

exit 0
