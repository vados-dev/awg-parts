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
#-> Порядок каталогов: ранний → поздний (поздний перекрывает ранний).
#   /etc/sysctl.conf читается последним при sysctl --system, поэтому он
#   сильнее ВСЕХ drop-in'ов, включая наш 99-awg-tune.conf.
SYSCTL_DIRS=( /usr/lib/sysctl.d /usr/local/lib/sysctl.d /run/sysctl.d /etc/sysctl.d )
SYSCTL_CONF_FILE="/etc/sysctl.conf"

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

#-> sysctl_defs <ключ> — все определения ключа во всех известных конфигах
#   в порядке приоритета: "файл = значение". Последняя строка — вероятный
#   победитель (поздние записи применяются поверх ранних).
sysctl_defs() {
    local key="$1" pat d f line
    pat="${key//./\\.}"
    for d in "${SYSCTL_DIRS[@]}"; do
        [ -d "$d" ] || continue
        for f in "$d"/*.conf; do
            [ -e "$f" ] || continue
            # 99-sysctl.conf — симлинк на sysctl.conf: не дублируем
            [ "$(readlink -f "$f" 2>/dev/null)" = "$SYSCTL_CONF_FILE" ] && continue
            while IFS= read -r line; do
                printf '%s = %s\n' "$f" "${line#*=}"
            done < <(grep -hE "^[[:space:]]*${pat}[[:space:]]*=" "$f" 2>/dev/null)
        done
    done
    if [ -f "$SYSCTL_CONF_FILE" ]; then
        while IFS= read -r line; do
            printf '%s = %s\n' "$SYSCTL_CONF_FILE" "${line#*=}"
        done < <(grep -hE "^[[:space:]]*${pat}[[:space:]]*=" "$SYSCTL_CONF_FILE" 2>/dev/null)
    fi
}

#-> beats_ours <файл> — 0, если файл перекроет наш SYSCTL_FILE при загрузке.
beats_ours() {
    local f="$1"
    [ "$f" = "$SYSCTL_CONF_FILE" ] && return 0
    [ "$(dirname "$f")" = "$(dirname "$SYSCTL_FILE")" ] \
        && [[ "$(basename "$f")" > "$(basename "$SYSCTL_FILE")" ]] && return 0
    return 1
}

#-> comment_key_in <ключ> <файл> — закомментировать строки ключа в файле.
comment_key_in() {
    local key="$1" file="$2" pat="${1//./\\.}"
    cp -a "$file" "${file}.awg-tune.bak" || return 1
    sed -i -E "s|^[[:space:]]*${pat}[[:space:]]*=.*|# & — закомментировано awg-tune $(date +%F)|" "$file"
}

#-> plan_key <ключ> <цель> — анализ: где задан, что в ядре, есть ли конфликт.
#   0 = ставить в очередь, 1 = пропускать. Единственный вопрос задаёт
#   в случае "конфиг верхнего приоритета перекроет нашу запись".
plan_key() {
    local key="$1" target="$2" kern defs winner wfile wval n d
    kern="$(sysctl -n "$key" 2>/dev/null)"
    defs="$(sysctl_defs "$key")"

    if [ -z "$kern" ] && [ -z "$defs" ]; then
        answer_box "  $key: недоступен в ядре — пропускаем"
        return 1
    fi

    if [ -n "$defs" ]; then
        winner="$(printf '%s\n' "$defs" | tail -n 1)"
        wfile="${winner%% = *}"
        wval="${winner#* = }"
        wval="${wval%%#*}"; wval="${wval%%;*}"
        wval="$(printf '%s' "$wval" | tr -d '[:space:]')"
    fi

    if [ -z "$defs" ]; then
        if [ "$kern" = "$target" ]; then
            answer_box "  $key: в ядре уже $target, но нигде не закреплено — закрепим в $(basename "$SYSCTL_FILE")"
        else
            answer_box "  $key: в ядре $kern (дефолт), в конфигах нет — добавляем $target"
        fi
        return 0
    fi

    n="$(printf '%s\n' "$defs" | wc -l)"
    if [ "$wval" = "$target" ] && [ "$kern" = "$target" ]; then
        answer_box "  $key: уже $target, закреплено в $wfile — пропускаем"
        return 1
    fi
    if [ "$wval" = "$target" ]; then
        answer_box "  $key: в конфигах уже $target ($wfile), но в ядре сейчас $kern — добавим в очередь, apply вернёт"
        return 0
    fi

    answer_box "  $key: в ядре $kern, цель $target"
    if [ "$n" -gt 1 ]; then
        warn "$key: перекрытие — ключ задан в $n файлах; при загрузке побеждает последний по порядку"
        while IFS= read -r d; do answer_box "      $d"; done <<< "$defs"
    else
        answer_box "      закреплено: $wfile = $wval"
    fi
    if beats_ours "$wfile"; then
        warn "$key: $wfile применится ПОСЛЕ $(basename "$SYSCTL_FILE") и перекроет нашу запись при загрузке"
        if confirm "      Закомментировать строку в $wfile (бэкап: ${wfile}.awg-tune.bak)?" "y"; then
            comment_key_in "$key" "$wfile" && ok "Закомментировано: $wfile ($key)"
        else
            warn "Оставлено: после ребута $key может снова откатиться на $wval"
        fi
    fi
    answer_box "      добавляем в очередь: $key = $target"
    return 0
}

#-> Очередь шага: plan_key на каждую пару, единое подтверждение, запись в TMP.
queue_group() {
    local title="$1"; shift
    local -a queue=() p
    for p in "$@"; do
        plan_key "${p%%=*}" "${p#*=}" && queue+=("$p")
    done
    if [ "${#queue[@]}" -eq 0 ]; then
        log "$title: менять нечего — всё совпадает или недоступно"
        return 0
    fi
    confirm "Добавить ${#queue[@]} ключ(ей) в очередь?" "y" || { warn "$title: шаг пропущен"; return 0; }
    for p in "${queue[@]}"; do printf '%s = %s\n' "${p%%=*}" "${p#*=}" >> "$SYSCTL_TMP"; done
    ok "В очереди: $title (${#queue[@]})"
}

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

step_forwarding() { hdr "Форвардинг";       queue_group "Форвардинг" \
    "net.ipv4.ip_forward=$IP_FORWARD" \
    "net.ipv6.conf.all.forwarding=$IP6_FORWARD"; }

step_conntrack()  { hdr "Conntrack";        queue_group "Conntrack" \
    "net.netfilter.nf_conntrack_max=$CT_MAX" \
    "net.netfilter.nf_conntrack_udp_timeout=$CT_UDP_TIMEOUT" \
    "net.netfilter.nf_conntrack_udp_timeout_stream=$CT_UDP_TIMEOUT_STREAM" \
    "net.netfilter.nf_conntrack_tcp_timeout_established=$CT_TCP_EST"; }

step_buffers()    { hdr "Буферы";           queue_group "Буферы" \
    "net.core.rmem_max=$RMEM_MAX" \
    "net.core.wmem_max=$WMEM_MAX" \
    "net.core.netdev_max_backlog=$NETDEV_BACKLOG"; }

step_misc()       { hdr "MTU probing, swappiness, rp_filter"; queue_group "Misc" \
    "net.ipv4.tcp_mtu_probing=$MTU_PROBING" \
    "vm.swappiness=$SWAPPINESS" \
    "net.ipv4.conf.all.rp_filter=$RP_FILTER" \
    "net.ipv4.conf.default.rp_filter=$RP_FILTER"; }

step_rpfilter_runtime() {
    hdr "rp_filter на живом интерфейсе ($AWG_IF)"
    local cur; cur="$(sysctl -n "net.ipv4.conf.${AWG_IF}.rp_filter" 2>/dev/null)"
    if [ -z "$cur" ]; then warn "Интерфейс ${AWG_IF} не существует — шаг пропущен"; return 0; fi
    if [ "$cur" = "$RP_FILTER" ]; then log "rp_filter на ${AWG_IF} уже ${RP_FILTER}"; return 0; fi
    answer_box "  rp_filter на ${AWG_IF}: сейчас $cur, цель $RP_FILTER"
    confirm "sysctl -w net.ipv4.conf.${AWG_IF}.rp_filter=${RP_FILTER}?" "y" \
        && run_cmd sysctl -w "net.ipv4.conf.${AWG_IF}.rp_filter=${RP_FILTER}" || warn "Шаг пропущен"
}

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
