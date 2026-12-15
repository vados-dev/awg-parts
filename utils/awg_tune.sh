#!/usr/bin/env bash

#### awg-tune — sysctl-тюнинг для AmneziaWG/WireGuard site-to-site
###########################################
#-> HELP:
#-> Использование:
#    --------------
#    "./awg-tune.sh"..................Пошагово: предпроверка → sysctl-шаги
#                                       (каждый с подтверждением) → применение
#                                       → проверка фактических значений.
#    "./awg-tune.sh 1"................AUTO=1: все шаги без вопросов, тихий прогон.
#    "./awg-tune.sh 0"................AUTO=0: обычный интерактивный режим.
#
#    Что делает (шаги, каждый можно пропустить отказом):
#     - форвардинг (ipv4/ipv6)
#     - conntrack: nf_conntrack_max, UDP-таймауты (NAT-маппинг живёт дольше,
#       чем пауза между хендшейками), tcp_established
#     - буферы: rmem/wmem_max, netdev_max_backlog
#     - misc: tcp_mtu_probing, swappiness, rp_filter (all/default)
#     - rp_filter на живом интерфейсе (runtime, sysctl -w)
#     - применить очередь в SYSCTL_FILE и sysctl -p
#     - показать фактические значения ядра после применения
#
#    Все значения — в Static vars ниже, правьте под машину там.
#    SYSCTL_FILE пишется ТОЛЬКО из одобренных шагов; ничего не одобрено —
#    файл не трогается, система остаётся как была.
#-> END-HELP:

set -o pipefail

### Colors:
###########
_c() { [ $# == 0 ] && printf "\e[0m" || printf "$1" | sed 's/\(.\)/\1;/g;s/\([SDIUFNHT]\)/2\1/g;s/\([KRGYBMCW]\)/3\1/g;s/\([krgybmcw]\)/4\1/g;y/SDIUFNHTsdiufnhtKRGYBMCWkrgybmcw/12345789123457890123456701234567/;s/^\(.*\);$/\\e[\1m/g'; }
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then cecho() { printf "$(_c "$1")%b\033[0m\n" "$2"; }; ok_color() { cecho Gs "$*"; }; err_color() { cecho Rs "$*"; }; else cecho() { printf '%b\n' "$2"; }; ok_color() { echo "$*"; }; err_color() { echo "$*"; }; fi
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then cprintf() { printf "$(_c "$1")%b\033[0m" "$2"; }; else cprintf() { printf '%b' "$2"; }; fi

#-> Dynamic vars:
SELF="$(readlink -f "${BASH_SOURCE[0]}")"
SELF_DIR="$(dirname "${SELF}")"
PARENT_DIR="$(dirname "${SELF_DIR}")"

ME_SELF="${SELF##*/}"
ME_CLEAN="${ME_SELF%.*}"

me_name="${0##*/}"
ARGS=( "$@" )

#-> Static vars:
# Выводить отладочные сообщения
dbg=1
VERSION="v0.1.0"
PROGRAM="${me_name}"
AUTO=0
DEF_OK_RE="true|success|^0$"
DEF_FAIL_RE="false|Error|^1$"
OUT=""      # вывод последней команды из overlay_cmd
RC=0        # реальный код последней команды из overlay_cmd

#-> Агенту: awg-tune — выдранный из amneziawg-install шаг sysctl, расширенный
#   до реального тюнинга. Оригинал писал только ip_forward/ipv6 forwarding.
#   Дополнено: conntrack (главный подозреваемый по "хендшейк живёт N минут
#   и умирает": nf_conntrack: table full, dropping packet — и туннель нем;
#   пересоздание сервера чистит таблицу вместе с машиной, поэтому «лечит»),
#   UDP-таймауты (дефолт 30 с: NAT-маппинг гибнет между хендшейками),
#   буферы, MTU probing. Контракт confirm: НИКОГДА не exit — только return;
#   решение (пропустить шаг / прервать) принимает вызывающий. AUTO=1
#   проходит все подтверждения насквозь. Одобренные шаги копят строки в
#   SYSCTL_TMP; apply инсталлирует очередь в SYSCTL_FILE и делает sysctl -p.
#   rp_filter: ядро берёт MAX(all, per-iface) — all=0 в файле НЕ переопределяет
#   rp_filter=1 на живом интерфейсе, поэтому живой правится отдельным
#   sysctl -w (шаг rpfilter_runtime), а в файл пишутся all/default для ребута.
#   net.ipv4.conf.<iface>.* в sysctl.d НЕ пишем: при загрузке интерфейса ещё
#   нет, строка будет отброшена.
#   Мой туннель: site-to-site, сети объединяются, в интернет НЕ используется.
#   Поэтому masquerade и 0.0.0.0/0 здесь не нужны, а ip_forward — обязателен.

AWG_IF="awg31"                        # имя интерфейса AWG (правьте под машину)
AWG_SERVICE="awg-quick@${AWG_IF}"
SYSCTL_FILE="/etc/sysctl.d/99-awg-tune.conf"

#-> Значения тюнинга:
IP_FORWARD=1                         # v4-форвардинг — site-to-site: обязателен
IP6_FORWARD=1
CT_MAX=262144                        # nf_conntrack_max (часто дефолт 65k)
CT_UDP_TIMEOUT=120                   # дефолт 30 с
CT_UDP_TIMEOUT_STREAM=300            # дефолт 180 с
CT_TCP_EST=7440                      # дефолт 5 суток — забивает таблицу
RMEM_MAX=16777216                    # UDP-буферы (дефолт 212992)
WMEM_MAX=16777216
NETDEV_BACKLOG=4096                  # дефолт 1000
MTU_PROBING=1                        # TCP через туннель с кривым MTU
SWAPPINESS=10
RP_FILTER=0                          # 0 = без strict reverse-path (асимметрия ломает WG)

#-> Telegram bot vars:
TG_NOTIFY=1
TG_CONFIG="/etc/awg-bot.conf"

[ "$TG_NOTIFY" = 1 ] && source "$TG_CONFIG"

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

#-> Агенту: tg_notify — одиночный sendMessage в чат ADMIN_ID из awg-bot.conf.
#   Молчит при отсутствии конфига/переменных? НЕТ: die — промолчать нельзя,
#   нечитаемая конфа проявится на первом же уведомлении молчанием.
tg_notify()   { [ -n "${BOT_TOKEN:-}" ] && [ -n "${ADMIN_ID:-}" ] || die "tg_notify: не заданы BOT_TOKEN/ADMIN_ID"; curl -s "https://api.telegram.org/bot${BOT_TOKEN}/sendMessage" -d chat_id="${ADMIN_ID}" -d text="$*" >/dev/null; }
tg_ask()      { [ -n "${BOT_TOKEN:-}" ] && [ -n "${ADMIN_ID:-}" ] || die "tg_ask: не заданы BOT_TOKEN/ADMIN_ID"; curl -s "https://api.telegram.org/bot${BOT_TOKEN}/sendMessage" -d chat_id="${ADMIN_ID}" -d text="${1:-Требуется подтверждение}" >/dev/null; die "tg_ask: ожидание ответа через getUpdates — не реализовано (заглушка)"; }

ask() { local a d="${2:-Y}"; if [ -t 0 ]; then read -r -p "$(prompt_yn "${1:-Продолжить?}" "$d")" a < /dev/tty; a="${a:-$d}"; case "${a,,}" in y|yes) return 0;; *) return 1;; esac; else tg_ask "$1"; fi; }
overlay_cmd() { local fork="$1"; shift; [ "$1" = "--" ] && shift; local out rc v msg; out="$("$@")"; rc=$?; RC=$rc; OUT="$out"; if [ "$fork" = "--" ]; then if [ "$rc" -eq 0 ] && [[ "$out" =~ (${DEF_OK_RE}) ]]; then v=0; msg="$out"; elif [ "$rc" -eq 0 ] && [ -z "$out" ]; then v=0; msg="успех без вывода"; elif [[ "$out" =~ (${DEF_FAIL_RE}) ]] || [ "$rc" -ne 0 ]; then v=1; msg="$out"; else [ "$dbg" -eq 1 ] && answer_box "Неожиданный вывод: ${out:-пусто}"; [ "${TG_NOTIFY:-0}" = 1 ] && tg_notify "${me_name}: неожиданный вывод: ${out:-пусто}"; v=1; msg=""; fi; [ "$v" -eq 0 ]; ok "$msg"; return "$v"; fi; [[ "$(declare -p "$fork" 2>/dev/null)" == "declare -A"* ]] || die "overlay_cmd: '$fork' — не ассоциативный массив"; local tk="${fork}[true]" fk="${fork}[false]" ak="${fork}[answer]"; local ok_re="${!tk}" fail_re="${!fk}" ans_re="${!ak}"; if [ "$rc" -eq 0 ] && [ -n "$ok_re" ] && [[ "$out" =~ ($ok_re) ]]; then v=0; elif [ -n "$fail_re" ] && [[ "$out" =~ ($fail_re) ]]; then v=1; elif [ "$rc" -ne 0 ]; then v=1; else v=2; fi; return "$v"; }
input_cmd()   { [ "$dbg" -eq 1 ] && cmd "${@:3}"; overlay_cmd "$@"; }
run_cmd()     { [ "$dbg" -eq 1 ] && cmd "$@"; "$@"; }

#-> Агенту: confirm — контракт: 0 = да, 1 = нет. НЕ exit ни при каком отказе.
#   AUTO=1 проходит насквозь; пустой Enter = дефолт; нет tty = die (здесь
#   законно: без -y и без терминала продолжать нечем). Вызывающий решает:
#   шаг — || warn "пропущен"; критичная точка — || { ...; exit 0; }.
confirm() { local a; [ "${AUTO:-0}" = "1" ] && { log "Автоподтверждение: -y"; return 0; }; [ -t 0 ] || [ -t 1 ] || die "Нет интерактивного терминала — используйте -y"; read -r -p "$(prompt_yn "${1:-Уверены?}" "${2:-n}")" a < /dev/tty || die "Поток ввода закрыт — используйте -y"; a="${a:-${2:-n}}"; case "${a,,}" in y|yes) return 0;; *) warn "Отказ: пропускаем"; return 1;; esac; }

SYSCTL_TMP="$(mktemp -t awg-tune-XXXXXX)"
trap 'rm -f "${SYSCTL_TMP:-}"' EXIT

step_pre() {
    hdr "Предпроверка"
    [ "$(id -u)" -eq 0 ] || die "Запускайте от root"
    ip link show "$AWG_IF" >/dev/null 2>&1 || warn "Интерфейс ${AWG_IF} не существует — продолжаем, но помним об этом"
    systemctl is-active --quiet "$AWG_SERVICE" || warn "Служба ${AWG_SERVICE} не активна"
    sysctl -n net.netfilter.nf_conntrack_max >/dev/null 2>&1 || warn "nf_conntrack не загружен — conntrack-шаг применится, но часть параметров недоступна"
    ok "Предпроверка завершена"
}

step_forwarding()  { hdr "Форвардинг";   confirm "Включить ip_forward=${IP_FORWARD}, ipv6 forwarding=${IP6_FORWARD}?" "y" && { printf 'net.ipv4.ip_forward = %s\nnet.ipv6.conf.all.forwarding = %s\n' "$IP_FORWARD" "$IP6_FORWARD" >> "$SYSCTL_TMP"; ok "В очереди: форвардинг"; } || warn "Шаг пропущен"; }
step_conntrack()   { hdr "Conntrack";    confirm "nf_conntrack_max=${CT_MAX}, udp_timeout=${CT_UDP_TIMEOUT}, stream=${CT_UDP_TIMEOUT_STREAM}, tcp_est=${CT_TCP_EST}?" "y" && { printf 'net.netfilter.nf_conntrack_max = %s\nnet.netfilter.nf_conntrack_udp_timeout = %s\nnet.netfilter.nf_conntrack_udp_timeout_stream = %s\nnet.netfilter.nf_conntrack_tcp_timeout_established = %s\n' "$CT_MAX" "$CT_UDP_TIMEOUT" "$CT_UDP_TIMEOUT_STREAM" "$CT_TCP_EST" >> "$SYSCTL_TMP"; ok "В очереди: conntrack"; } || warn "Шаг пропущен"; }
step_buffers()     { hdr "Буферы";       confirm "rmem/wmem_max=${RMEM_MAX}/${WMEM_MAX}, netdev_max_backlog=${NETDEV_BACKLOG}?" "y" && { printf 'net.core.rmem_max = %s\nnet.core.wmem_max = %s\nnet.core.netdev_max_backlog = %s\n' "$RMEM_MAX" "$WMEM_MAX" "$NETDEV_BACKLOG" >> "$SYSCTL_TMP"; ok "В очереди: буферы"; } || warn "Шаг пропущен"; }
step_misc()        { hdr "MTU probing, swappiness, rp_filter"; confirm "tcp_mtu_probing=${MTU_PROBING}, swappiness=${SWAPPINESS}, rp_filter(all/default)=${RP_FILTER}?" "y" && { printf 'net.ipv4.tcp_mtu_probing = %s\nvm.swappiness = %s\nnet.ipv4.conf.all.rp_filter = %s\nnet.ipv4.conf.default.rp_filter = %s\n' "$MTU_PROBING" "$SWAPPINESS" "$RP_FILTER" "$RP_FILTER" >> "$SYSCTL_TMP"; ok "В очереди: misc"; } || warn "Шаг пропущен"; }
step_rpfilter_runtime() { hdr "rp_filter на живом интерфейсе"; confirm "sysctl -w net.ipv4.conf.${AWG_IF}.rp_filter=${RP_FILTER}?" "y" && run_cmd sysctl -w "net.ipv4.conf.${AWG_IF}.rp_filter=${RP_FILTER}" || warn "Шаг пропущен"; }

step_apply() {
    hdr "Применение"
    [ -s "$SYSCTL_TMP" ] || { log "Ни один шаг не одобрен — применять нечего"; return 0; }
    echo "--------------- Очередь ---------------"; cat "$SYSCTL_TMP"; echo "---------------------------------------"
    confirm "Записать в ${SYSCTL_FILE} и применить (sysctl -p)?" "y" || { log "Применение отменено — система не изменена"; return 0; }
    run_cmd install -m 644 "$SYSCTL_TMP" "$SYSCTL_FILE"
    #-> sysctl -p <файл>, НЕ --system: тот печатает десятки строк со всех
    #   файлов и роняет overlay в "неожиданный вывод". run_cmd — сырой показ.
    run_cmd sysctl -p "$SYSCTL_FILE"
}

step_verify() {
    hdr "Проверка (фактические значения ядра)"
    local k
    for k in net.ipv4.ip_forward net.ipv6.conf.all.forwarding net.netfilter.nf_conntrack_max net.netfilter.nf_conntrack_udp_timeout net.core.rmem_max net.ipv4.tcp_mtu_probing vm.swappiness; do
        printf '%-46s = %s\n' "$k" "$(sysctl -n "$k" 2>/dev/null || echo н/д)"
    done
}

#-> Точка входа: AUTO — первый аргумент (1/0), можно и через env AUTO=1.
case "${1:-}" in
    0|1) AUTO="$1"; shift ;;
esac

[ "${me_name}" != "awg-tune.sh" ] && ([ "$1" = "-h" ] || [ "$1" = "--help" ]) && { cecho sW "$(sed -n '/#-> HELP:/,/#-> END-HELP:/p' "${SELF}" | sed '1d;$d;s/^# \{0,1\}//')"; exit 0; }

step_pre
step_forwarding
step_conntrack
step_buffers
step_misc
step_rpfilter_runtime
step_apply
step_verify
