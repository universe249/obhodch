#!/usr/bin/env bash
# Ретранслятор «Обхода»: этот сервер пересылает входы на основной VPS, ничего не расшифровывая.
# Ключи, пароли и сертификаты остаются только на основном сервере.
#
# Одной командой на НОВОМ сервере (под root), пересылка на указанный адрес:
#   curl -fsSL https://raw.githubusercontent.com/universe249/obhodch/main/relay-setup.sh | bash -s install 82.25.174.216
# С центром управления (команду с id и ключом присылает админ-бот, кнопка «➕ Передатчик»):
#   curl -fsSL https://raw.githubusercontent.com/universe249/obhodch/main/relay-setup.sh | bash -s agent АДРЕС_ЦЕНТРА ID КЛЮЧ
#   Агент раз в минуту спрашивает у центра, куда пересылать, и сам переключается. SSH для этого не нужен.
# Сменить, куда пересылать (сервер уже настроен):  bash relay-setup.sh retarget 138.124.51.229
# Проверка:                                         bash relay-setup.sh status
# Удаление (вернуть как было):                      bash relay-setup.sh remove
#
# Пересылка работает в ядре (nftables), поэтому хватает самого слабого тарифа. Переживает перезагрузку.
set -euo pipefail

RULES_EXISTING=/etc/obhod-relay.nft
AGENT_CONF=/etc/obhod-relay-agent.conf
AGENT_BIN=/usr/local/sbin/obhod-relay-agent
# куда пересылать: 2-й аргумент, иначе то, что уже настроено, иначе основной сервер
TARGET="${2:-${TARGET:-$(grep -oE 'dnat to [0-9.]+' "$RULES_EXISTING" 2>/dev/null | head -1 | awk '{print $3}')}}"
TARGET="${TARGET:-82.25.174.216}"
# 80 — сертификаты Caddy, 443 — nginx (панель, Reality по SNI), 2083 — Reality, 2096 — подписка s-ui,
# 8443 — vlesska, 8444 — бот (HTTPS), 8788 — бот (телеметрия)
TCP_PORTS="${TCP_PORTS:-80, 443, 2083, 2096, 8443, 8444, 8788}"
UDP_PORTS="${UDP_PORTS:-443, 4443}"   # Hysteria2

RULES=/etc/obhod-relay.nft
UNIT=/etc/systemd/system/obhod-relay.service
SYSCTL=/etc/sysctl.d/90-obhod-relay.conf

need_root() { [ "$(id -u)" -eq 0 ] || { echo "Запусти под root (sudo -i)"; exit 1; }; }

status() {
  echo "== пересылка =="
  nft list table ip obhod_relay 2>/dev/null || echo "таблица obhod_relay не загружена"
  echo "== ip_forward = $(sysctl -n net.ipv4.ip_forward)"
  echo "== служба: $(systemctl is-active obhod-relay 2>/dev/null || true), автозапуск: $(systemctl is-enabled obhod-relay 2>/dev/null || true)"
  echo "== до основного сервера отсюда =="
  for p in ${TCP_PORTS//,/ }; do
    if timeout 4 bash -c "</dev/tcp/$TARGET/$p" 2>/dev/null; then echo "  TCP $p: доступен"; else echo "  TCP $p: НЕ доступен"; fi
  done
  # настоящий запрос к боту: проверяет, что данные проходят, а не только открывается порт
  local code
  code=$(curl -sk -m 10 -o /dev/null -w "%{http_code}" --resolve "hoop.un1v249.ru:8444:$TARGET" https://hoop.un1v249.ru:8444/healthz 2>/dev/null || true)
  echo "  бот через $TARGET: ${code:-нет ответа} (нужно 200)"
}

retarget() {
  need_root
  [ -f "$RULES" ] || { echo "Ретранслятор ещё не установлен: bash relay-setup.sh install АДРЕС"; exit 1; }
  local new="${2:-}"
  [[ "$new" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Укажи адрес: bash relay-setup.sh retarget 1.2.3.4"; exit 1; }
  cp "$RULES" "$RULES.bak"
  sed -i -E "s/(dnat to |ip daddr )[0-9.]+/\1$new/" "$RULES"
  if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
    for p in ${TCP_PORTS//,/ }; do ufw route allow proto tcp to "$new" port "$p" >/dev/null; done
    for p in ${UDP_PORTS//,/ }; do ufw route allow proto udp to "$new" port "$p" >/dev/null; done
  fi
  systemctl restart obhod-relay
  TARGET="$new"
  echo "Пересылка теперь на $new (старые правила: $RULES.bak)"
  status
}

remove() {
  systemctl disable --now obhod-relay-agent.timer 2>/dev/null || true
  rm -f "$AGENT_CONF" "$AGENT_BIN" /etc/systemd/system/obhod-relay-agent.service /etc/systemd/system/obhod-relay-agent.timer
  systemctl disable --now obhod-relay 2>/dev/null || true
  nft delete table ip obhod_relay 2>/dev/null || true
  rm -f "$RULES" "$UNIT" "$SYSCTL"
  systemctl daemon-reload
  if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
    for p in ${TCP_PORTS//,/ }; do ufw route delete allow proto tcp to "$TARGET" port "$p" >/dev/null 2>&1 || true; done
    for p in ${UDP_PORTS//,/ }; do ufw route delete allow proto udp to "$TARGET" port "$p" >/dev/null 2>&1 || true; done
  fi
  echo "Ретранслятор удалён (ip_forward вернётся к значению по умолчанию после перезагрузки)."
}

install() {
  need_root
  export DEBIAN_FRONTEND=noninteractive
  echo "[1/5] пакеты"
  apt-get update -qq
  apt-get install -y -qq nftables >/dev/null

  echo "[2/5] пересылка пакетов в ядре и BBR"
  cat > "$SYSCTL" <<EOF
net.ipv4.ip_forward = 1
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
  sysctl -q -p "$SYSCTL"

  echo "[3/5] правила: TCP {$TCP_PORTS}, UDP {$UDP_PORTS} -> $TARGET"
  cat > "$RULES" <<EOF
# Ретранслятор «Обхода» (создано relay-setup.sh). Своя таблица: чужие правила не трогаем.
table ip obhod_relay {
  chain prerouting {
    type nat hook prerouting priority dstnat; policy accept;
    tcp dport { $TCP_PORTS } dnat to $TARGET
    udp dport { $UDP_PORTS } dnat to $TARGET
  }
  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
    ip daddr $TARGET masquerade
  }
  chain forward {
    type filter hook forward priority mangle; policy accept;
    tcp flags syn tcp option maxseg size set rt mtu
  }
}
EOF
  nft delete table ip obhod_relay 2>/dev/null || true
  nft -f "$RULES"

  echo "[4/5] автозапуск"
  cat > "$UNIT" <<EOF
[Unit]
Description=Obhod relay (port forwarding to $TARGET)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStartPre=-/usr/sbin/nft delete table ip obhod_relay
ExecStart=/usr/sbin/nft -f $RULES
ExecStop=/usr/sbin/nft delete table ip obhod_relay

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now obhod-relay >/dev/null

  echo "[5/5] файрвол"
  # если включён ufw, он по умолчанию не пропускает пересылку: разрешаем только нужные порты к основному серверу
  if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
    for p in ${TCP_PORTS//,/ }; do ufw route allow proto tcp to "$TARGET" port "$p" >/dev/null; done
    for p in ${UDP_PORTS//,/ }; do ufw route allow proto udp to "$TARGET" port "$p" >/dev/null; done
    echo "  ufw: пересылка на $TARGET разрешена"
  fi
  # политика FORWARD в iptables (если её выставили в DROP) тоже блокирует пересылку
  if command -v iptables >/dev/null && iptables -S FORWARD 2>/dev/null | grep -q -- "-P FORWARD DROP"; then
    iptables -I FORWARD -d "$TARGET" -j ACCEPT
    iptables -I FORWARD -s "$TARGET" -j ACCEPT
    echo "  iptables: FORWARD к $TARGET разрешён (до перезагрузки; при необходимости сохрани через iptables-persistent)"
  fi

  echo
  status
  echo
  echo "Готово. Этот IP: $(curl -4 -s --max-time 5 https://ifconfig.me || hostname -I | awk '{print $1}')"
  echo "Добавь его в боте (Запасные адреса) или в FAILOVER воркера obhod-watch."
}


agent() {
  need_root
  local url="${2:-}" id="${3:-}" token="${4:-}"
  [[ "$url" =~ ^https:// && -n "$id" && -n "$token" ]] || { echo "использование: bash relay-setup.sh agent https://АДРЕС_ЦЕНТРА ID КЛЮЧ"; exit 1; }
  url="${url%/}"
  command -v curl >/dev/null || { apt-get update -qq && apt-get install -y -qq curl >/dev/null; }
  echo "== спрашиваю у центра, куда пересылать"
  local resp t
  resp=$(curl -4 -fsS -m 20 -H "X-Token: $token" "$url/a?id=$id&cur=&ok=0") || { echo "Центр $url не ответил или ключ неверный. Ничего не менял."; exit 1; }
  t=$(printf '%s\n' "$resp" | sed -n 's/^TARGET=//p' | head -1)
  [[ "$t" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Центр не дал адрес (ответ: $resp). Ничего не менял."; exit 1; }
  if [ -f "$RULES" ] && grep -q "dnat to" "$RULES"; then
    TARGET="$t"; retarget retarget "$t"
  else
    TARGET="$t"; install
  fi
  ( umask 077; cat > "$AGENT_CONF" <<CONF
URL=$url
ID=$id
TOKEN=$token
TCP_PORTS="$TCP_PORTS"
UDP_PORTS="$UDP_PORTS"
CONF
  )
  cat > "$AGENT_BIN" <<'AGENT'
#!/usr/bin/env bash
# Агент передатчика «Обхода»: спрашивает у центра управления, куда пересылать, и применяет, если адрес сменился.
# Если центр не отвечает, ничего не трогает: пересылка продолжает работать на старый адрес.
set -u
. /etc/obhod-relay-agent.conf
RULES=/etc/obhod-relay.nft
cur=$(grep -oE 'dnat to [0-9.]+' "$RULES" 2>/dev/null | head -1 | awk '{print $3}')
# Живой ли путь через адрес $1: по-настоящему скачать файл с бота (74 КБ) и пройти TLS на 8443.
# Просто открыть порт мало: блокировка часто пропускает соединение и рвёт его на TLS или после 16 КБ.
# Три попытки: защита некоторых хостеров сбрасывает первое подключение, хотя следующие проходят.
why=""
path_ok() {
  local i a=0 b=0 t
  for i in 1 2 3; do
    [ $a = 1 ] || { curl -4 -sk -m 10 -o /dev/null --resolve "hoop.un1v249.ru:8444:$1" https://hoop.un1v249.ru:8444/app/logo.png && a=1; }
    [ $b = 1 ] || { t=$(curl -4 -sk -m 6 -o /dev/null -w '%{time_appconnect}' --resolve "hoop.un1v249.ru:8443:$1" https://hoop.un1v249.ru:8443/); [[ "$t" =~ [1-9] ]] && b=1; }
    [ $a$b = 11 ] && return 0
    sleep 2
  done
  why="8444: $([ $a = 1 ] && echo да || echo нет), 8443: $([ $b = 1 ] && echo да || echo нет)"
  return 1
}
ok=0
[ -n "$cur" ] && path_ok "$cur" && ok=1
resp=$(curl -4 -fsS -m 20 -H "X-Token: $TOKEN" "$URL/a?id=$ID&cur=$cur&ok=$ok") || exit 0
new=$(printf '%s\n' "$resp" | sed -n 's/^TARGET=//p' | head -1)
if [[ "$new" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && [ "$new" != "$cur" ]; then
  cp "$RULES" "$RULES.bak"
  sed -i -E "s/(dnat to |ip daddr )[0-9.]+/\1$new/" "$RULES"
  if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
    for p in ${TCP_PORTS//,/ }; do ufw route allow proto tcp to "$new" port "$p" >/dev/null; done
    for p in ${UDP_PORTS//,/ }; do ufw route allow proto udp to "$new" port "$p" >/dev/null; done
  fi
  if systemctl restart obhod-relay; then
    logger -t obhod-relay-agent "пересылка: $cur -> $new"
  else
    cp "$RULES.bak" "$RULES"; systemctl restart obhod-relay
    logger -t obhod-relay-agent "не удалось применить $new, вернул $cur"
  fi
fi

# Проверка из России: центр прислал PROBE=адреса — смотрим, проходит ли через них трафик ОТСЮДА, и сообщаем.
list=$(printf '%s\n' "$resp" | sed -n 's/^PROBE=//p' | head -1)
stamp=/run/obhod-probe.last
if [[ "$list" =~ ^[0-9.,]+$ ]] && { [ "${1:-}" = now ] || [ $(( $(date +%s) - $(cat "$stamp" 2>/dev/null || echo 0) )) -ge 170 ]; }; then
  date +%s > "$stamp"
  res=""
  for ip in ${list//,/ }; do
    if path_ok "$ip"; then v=1; else v=0; fi
    [ "${1:-}" = now ] && { [ $v = 1 ] && echo "  $ip: работает отсюда" || echo "  $ip: НЕ работает отсюда ($why)"; }
    res="$res${res:+,}$ip:$v"
  done
  curl -4 -fsS -m 20 -o /dev/null -H "X-Token: $TOKEN" "$URL/p?id=$ID&r=$res" || true
fi
AGENT
  chmod 700 "$AGENT_BIN"
  cat > /etc/systemd/system/obhod-relay-agent.service <<UNIT
[Unit]
Description=Obhod relay agent (asks the control center where to forward)
After=network-online.target obhod-relay.service

[Service]
Type=oneshot
ExecStart=$AGENT_BIN
UNIT
  cat > /etc/systemd/system/obhod-relay-agent.timer <<UNIT
[Unit]
Description=Obhod relay agent every minute

[Timer]
OnBootSec=30
OnUnitActiveSec=60
AccuracySec=5

[Install]
WantedBy=timers.target
UNIT
  systemctl daemon-reload
  systemctl enable --now obhod-relay-agent.timer >/dev/null  # таймер сразу запускает первую проверку
  echo
  if printf '%s\n' "$resp" | grep -q '^PROBE='; then
    echo "== проверка из России: какие передатчики открываются с этого сервера"
    "$AGENT_BIN" now
    echo
  fi
  echo "Агент включён: раз в минуту спрашивает $url, куда пересылать. Журнал: journalctl -t obhod-relay-agent"
}

case "${1:-install}" in
  install) install ;;
  retarget) retarget "$@" ;;
  agent) agent "$@" ;;
  status) status ;;
  remove) need_root; remove ;;
  *) echo "использование: bash relay-setup.sh [install АДРЕС|agent ЦЕНТР ID КЛЮЧ|retarget АДРЕС|status|remove]"; exit 1 ;;
esac
