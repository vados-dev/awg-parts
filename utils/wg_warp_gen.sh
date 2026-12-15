#!/usr/bin/env bash

clear
#if [ -d "/home/runner" ] || [ ! -z "$REPL_ID" ]; then
#    echo "[INFO] Запуск в Replit — пропускаем установку системных пакетов"
#else
#    mkdir -p ~/.cloudshell && touch ~/.cloudshell/no-apt-get-warning
#    apt update -y && apt install sudo -y
#    out="$(sudo apt-get update -y --fix-missing 2>&1)" || {
#      echo "$out" | grep -qiE "dl\.yarnpkg\.com|NO_PUBKEY 62D54FD4003F6525|is not signed" || { echo "$out"; exit 1; }
#      echo "[WARN] Yarn repo ломает apt update — удаляю yarn.list и повторяю..."
#      sudo rm -f /etc/apt/sources.list.d/yarn.list
#    }
#    sudo apt-get update -y --fix-missing && sudo apt-get install wireguard-tools jq wget qrencode -y --fix-missing
#fi

wg="awg31"
conf_dir="./warp"
#"/etc/wireguard/"

#-> Агенту:
# Здесь надо проверитьесть ли конфиг по пути $conf_dir, если есть warp[num].conf,
# спросить подтверждение и переименовать имеющийся в ${DTIME}-warp[num].conf.bak.
# Если есть не один warp[num].conf, запросить с выбором, какой перезаписывать, либо новый номер конфига.

priv="${1:-$(${wg} genkey | tr -d '\n')}"
pub="${2:-$(printf "%s" "${priv}" | ${wg} pubkey | tr -d '\n')}"
api="https://api.cloudflareclient.com/v0i1909051800"
ins() { curl -s -H 'User-Agent: okhttp/3.12.1' -H 'Content-Type: application/json' -X "$1" "${api}/$2" "${@:3}"; }
sec() { ins "$1" "$2" -H "Authorization: Bearer $3" "${@:4}"; }
response=$(ins POST "reg" -d "{\"install_id\":\"\",\"tos\":\"$(date -u +%FT%TZ)\",\"key\":\"${pub}\",\"fcm_token\":\"\",\"type\":\"ios\",\"locale\":\"en_US\"}")

clear
id=$(echo "$response" | jq -r '.result.id')
token=$(echo "$response" | jq -r '.result.token')
if [ "$id" = "null" ] || [ -z "$id" ] || [ "$token" = "null" ] || [ -z "$token" ]; then
  echo "[ERROR] Registration failed:"
  echo "$response" | jq .
  exit 1
fi
response=$(sec PATCH "reg/${id}" "$token" -d '{"warp_enabled":true}')
peer_pub=$(echo "$response" | jq -r '.result.config.peers[0].public_key')
client_ipv4=$(echo "$response" | jq -r '.result.config.interface.addresses.v4')
client_ipv6=$(echo "$response" | jq -r '.result.config.interface.addresses.v6')

conf=$(cat <<-EOM
[Interface]
PrivateKey = ${priv}
Address = ${client_ipv4}, ${client_ipv6}
DNS = 1.1.1.1, 2606:4700:4700::1111, 1.0.0.1, 2606:4700:4700::1001
MTU = 1280

[Peer]
PublicKey = ${peer_pub}
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = 162.159.192.1:500
EOM
)

[ -t 1 ] && echo "########## НАЧАЛО КОНФИГА ##########"
echo "${conf}"
[ -t 1 ] && echo "########### КОНЕЦ КОНФИГА ##########"
echo -e "\n"

mkdir -p "${conf_dir}" && echo "${conf}" > "${conf_dir}/warp.conf"
#mkdir -p "${conf_dir}" && echo "${conf}" > "${conf_dir}/warp.conf" && qrencode -r "${conf_dir}/warp.conf" -o "${conf_dir}/warp.png" -s 6 -l M

#echo "${conf}" > "${conf_dir}/warp.conf"

if [ "$CODESPACES" = "true" ]; then
    echo "[INFO] Обнаружен GitHub Codespaces. Конфиг сохранен в warp.conf. В левом меню с файлами нажмите правой кнопкой на warp.conf и выберите Скачивание."
fi

if [ -d "/home/runner" ] || [ ! -z "$REPL_ID" ]; then
    echo "[INFO] Обнаружен Replit. Конфиг сохранен в warp.conf. В правом меню нажмите File Tree, нажмите правой кнопкой на warp.conf и выберите Download."
fi
