#!/usr/bin/env bash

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

# ── Журнал ────────────────────────────────────────────────
log_to() { printf '[%s] [%s] %s\n' "$(date '+%F %T')" "$1" "${*:2}" >> "$LOG_FILE" 2>/dev/null || true; }
log_info() { log_to INFO "$@"; }
log_warn() { log_to WARN "$@"; }
log_err()  { log_to ERROR "$@"; }

log_init() {
  if ! { touch "$LOG_FILE" && chmod 600 "$LOG_FILE"; } 2>/dev/null; then
    LOG_FILE="/tmp/awg-manager.log"
    return 0
  fi
  local size
  size=$(stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)
  if (( size > 5242880 )); then
    mv -f "$LOG_FILE" "${LOG_FILE}.old" 2>/dev/null || true
    : > "$LOG_FILE"
    chmod 600 "$LOG_FILE" 2>/dev/null || true
  fi
}

#-> Telegram bot vars:
TG_NOTIFY=0
#TG_CONFIG="/etc/awg-bot.conf"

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

ARCH=amd64; [ "$(uname -m)" = "aarch64" ] && ARCH=arm64
curl -fsSL -o wgcf "https://github.com/ViRb3/wgcf/releases/download/v2.2.32/wgcf_2.2.32_linux_${ARCH}"
chmod +x wgcf

./wgcf register --accept-tos && ./wgcf generate
rm -f ./wgcf
