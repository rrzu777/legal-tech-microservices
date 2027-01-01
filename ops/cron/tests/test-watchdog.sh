#!/bin/bash
# Tests del watchdog. Corren en Linux (date/stat GNU, md5sum, jq, flock): en la práctica,
# en el VPS. Usan dobles para systemctl, sudo/hermes, journal y Supabase, y siempre
# DRY_RUN=1: no mandan avisos.
#
#   d=$(ssh legaltech-vps mktemp -d /tmp/wdtest.XXXXXX)
#   scp -r ops/cron/. "legaltech-vps:$d/"
#   ssh legaltech-vps "TMPDIR=$d bash $d/tests/test-watchdog.sh; rm -rf $d"
#
# Sale 0 si pasa todo. Nunca escribe fuera de un mktemp -d.
set -uo pipefail

# Also cover direct bash invocations below, not only the run() helper. Fixtures
# must never enter the host journal; the sink test opts in to its local capture.
export WD_LOGGER=/bin/true

WD="${1:-$(dirname -- "$0")/../estrado-watchdog.sh}"

# Sin esto, un script que no existe o no parsea se ve como "salida vacía": el stderr
# va a /dev/null, los expect_missing pasan y quedan 85 ok / 115 FAIL sin causa.
if ! date -u -d '@0' +%s >/dev/null 2>&1; then
  echo "test-watchdog: necesita date de GNU (Linux); corré la suite en el VPS." >&2
  exit 2
fi
if [ ! -r "$WD" ] || ! bash -n "$WD"; then
  echo "test-watchdog: no puedo ejecutar el script bajo prueba: $WD" >&2
  exit 2
fi
LIVE_SMOKE="${WD_LIVE:-0}"
LIVE_ENV="${WD_ENV:-/opt/legal-tech-microservices/estrado-pjud-service/.env}"
unset WD_LIVE WD_ENV
TMP=$(mktemp -d)
PASS=0; FAIL=0

# El chequeo 9 pide un health por HTTP, así que hace falta uno de verdad: con
# `curl file://` el código sale 000 y no se puede distinguir "contestó mal" de "no
# contestó", que es justamente la distinción que el chequeo hace.
PORT=$((18000 + RANDOM % 1000))
mkdir -p "$TMP/www"
( cd "$TMP/www" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1 ) &
HTTPD=$!
trap 'kill "$HTTPD" 2>/dev/null; rm -rf "$TMP"' EXIT
for _ in $(seq 1 50); do curl -sf -m 1 "http://127.0.0.1:$PORT/" >/dev/null 2>&1 && break; sleep 0.1; done

# El health de una API SANA pero ociosa: cero tráfico y ni un solo éxito registrado.
# Es el fixture más importante del archivo — ver el test que lo usa.
cat > "$TMP/www/sano.json" <<'EOF'
{"status":"ok","last_successful_request":null,"uptime_seconds":329667,
 "total_requests":0,"search_requests":0,"detail_requests":0,
 "total_errors":0,"total_blocked":0,"blocked_rate":0.0,"total_pool_failures":0}
EOF
SANO="http://127.0.0.1:$PORT/sano.json"
printf 'SUPABASE_URL=http://127.0.0.1:%s/sb\nSUPABASE_SERVICE_KEY=fake-para-el-test\n' "$PORT" > "$TMP/watchdog.env"

# Backup fresco y con peso: el chequeo 11 calla salvo en sus tests.
mkdir -p "$TMP/backups-sanos"
head -c 2048 /dev/zero > "$TMP/backups-sanos/estrado-20990101-000000.tar.gz"

# Crontab "vivo" y snapshot idénticos: el chequeo 10 calla salvo en sus tests.
printf '0 11 * * * /opt/estrado-cron/run-cron.sh /api/cron/task-reminders\n' > "$TMP/crontab-base"

# El journal real del VPS no debe volver no deterministas todos los tests. Los
# casos del chequeo 5 inyectan sus propios eventos debajo.
: > "$TMP/journal-sano"

# Sockets en escucha con el cutover ya aplicado: el chequeo 12 calla salvo en
# sus tests. Es fixture y no `ss` de verdad a propósito — estos tests corren EN
# el VPS, y leer el bind real ataría su resultado al estado del despliegue.
cat > "$TMP/ss-sano" <<'EOF'
State  Recv-Q Send-Q  Local Address:Port   Peer Address:Port
LISTEN 0      4096        127.0.0.1:8000        0.0.0.0:*
LISTEN 0      4096                *:443               *:*
LISTEN 0      128           0.0.0.0:22          0.0.0.0:*
EOF

# Cada corrida estrena directorio de estado. No es prolijidad: el cooldown anti-spam
# de 3h se evalúa ANTES del `if DRY_RUN`, así que dos tests seguidos que produzcan la
# misma firma hacen que el segundo salga vacío y falle por una razón que no tiene nada
# que ver con lo que estaba probando. Con estado compartido, agregar un test podía
# romper el de al lado.
#
# `WDS` es la excepción, para los tests que justamente prueban que algo se avisa una
# sola vez y necesitan que el estado sobreviva entre corridas.
run() {
  local st="${WDS:-$(mktemp -d "$TMP/run-XXXXXX")}" proxy_control_json use_proxy_seam=0
  local default_env default_systemctl default_sudo default_journal backlog_json use_backlog_seam=0
  local -a run_env
  if [ "${WD_LIVE:-0}" = "1" ]; then
    default_env=/opt/legal-tech-microservices/estrado-pjud-service/.env
    default_systemctl=systemctl
    default_sudo=sudo
    default_journal=""
  else
    default_env="$TMP/watchdog.env"
    default_systemctl="$TMP/systemctl-sano"
    default_sudo="$TMP/sudo-sano"
    default_journal="$TMP/journal-sano"
  fi
  if [ "${WD_PROXY_CONTROL_JSON+x}" = x ]; then
    proxy_control_json="$WD_PROXY_CONTROL_JSON"
    use_proxy_seam=1
  elif [ "${WD_LIVE:-0}" != "1" ]; then
    proxy_control_json='[{"status":"enabled","reason_code":null}]'
    use_proxy_seam=1
  fi
  if [ "${WD_BACKLOG_JSON+x}" = x ]; then
    backlog_json="$WD_BACKLOG_JSON"
    use_backlog_seam=1
  elif [ "${WD_LIVE:-0}" != 1 ]; then
    printf -v backlog_json '{"admission_paused":false,"overdue_eligible_count":%s,"overdue_retained_count":0,"checked_at":"2026-08-10T14:00:00Z"}' "${WD_STUCK_COUNT:-39}"
    use_backlog_seam=1
  fi
  local now_epoch="${WD_NOW_EPOCH:-$(date -u -d '2026-08-10T14:00:00Z' +%s)}"
  local heartbeat_json success_json
  if [ "${WD_HEARTBEAT_JSON+x}" = x ]; then
    heartbeat_json="$WD_HEARTBEAT_JSON"
  else
    heartbeat_json=$(heartbeat running "$now_epoch")
  fi
  success_json="${WD_SUCCESS_JSON-[{\"id\":\"run-1\"\}]}"
  run_env=(env
    "DRY_RUN=1"
    "WD_ENV=${WD_ENV:-$default_env}"
    "WD_STATE_DIR=$st"
    "CRON_LOG=$1"
    "API_HEALTH_URL=${2:-$SANO}"
    "WD_CRONTAB_SNAPSHOT=${WD_CRONTAB_SNAPSHOT:-$TMP/crontab-base}"
    "WD_CRONTAB_LIVE_FILE=${WD_CRONTAB_LIVE_FILE:-$TMP/crontab-base}"
    "WD_SS_OUTPUT_FILE=${WD_SS_OUTPUT_FILE:-$TMP/ss-sano}"
    "WD_BACKUP_DIR=${WD_BACKUP_DIR:-$TMP/backups-sanos}"
    "WD_JOURNAL_FILE=${WD_JOURNAL_FILE:-$default_journal}"
    "WD_SYSTEMCTL=${WD_SYSTEMCTL:-$default_systemctl}"
    "WD_SUDO=${WD_SUDO:-$default_sudo}"
    "WD_COUNT_CURL=${WD_COUNT_CURL:-curl}"
    "WD_COUNT_ATTEMPTS=${WD_COUNT_ATTEMPTS:-}"
    "WD_COUNT_STATUS=${WD_COUNT_STATUS:-}"
    "WD_COUNT_RETRY_DELAY=${WD_COUNT_RETRY_DELAY:-0}"
    "WD_CASES_CURL=${WD_CASES_CURL:-curl}"
    "WD_CASES_RETRY_DELAY=0"
    "WD_LOGGER=${WD_LOGGER:-/bin/true}"
    "WD_NOW_EPOCH=$now_epoch"
    "WD_STUCK_COUNT=${WD_STUCK_COUNT:-39}"
    "WD_BACKLOG_HTTP_STATUS=${WD_BACKLOG_HTTP_STATUS:-200}")
  [ "$use_proxy_seam" = "1" ] && run_env+=("WD_PROXY_CONTROL_JSON=$proxy_control_json")
  [ "$use_backlog_seam" = "1" ] && run_env+=("WD_BACKLOG_JSON=$backlog_json")
  if [ "${WD_LIVE:-0}" != 1 ]; then
    run_env+=("WD_HEARTBEAT_JSON=$heartbeat_json" "WD_SUCCESS_JSON=$success_json"
      "WD_MAINTENANCE_CONTROL=${WD_MAINTENANCE_CONTROL:-$TMP/sin-control.json}")
  fi
  "${run_env[@]}" bash "$WD" 2>"${WD_TEST_DIAGNOSTICS:-/dev/null}"
}

heartbeat() { # <status> <epoch del último heartbeat>
  printf '[{"status":"%s","last_heartbeat_at":"%s"}]' "$1" "$(date -u -d "@$2" +%Y-%m-%dT%H:%M:%S+00:00)"
}

expect_contains() { # <nombre> <salida> <texto esperado>
  if printf '%s' "$2" | grep -qF -- "$3"; then
    echo "  ok   $1"; PASS=$((PASS+1))
  else
    echo "  FAIL $1 — esperaba encontrar: $3"; echo "       salida: ${2:-<vacía>}"; FAIL=$((FAIL+1))
  fi
}

expect_missing() { # <nombre> <salida> <texto que NO debe estar>
  if printf '%s' "$2" | grep -qF -- "$3"; then
    echo "  FAIL $1 — no esperaba: $3"; echo "       salida: $2"; FAIL=$((FAIL+1))
  else
    echo "  ok   $1"; PASS=$((PASS+1))
  fi
}

expect_equals() { # <nombre> <actual> <esperado>
  if [ "$2" = "$3" ]; then
    echo "  ok   $1"; PASS=$((PASS+1))
  else
    echo "  FAIL $1 — esperaba: $3"; echo "       salida: ${2:-<vacía>}"; FAIL=$((FAIL+1))
  fi
}

expect_equals "subprocesos directos heredan logger inerte" \
  "$(bash -c 'printf "%s" "${WD_LOGGER:-}"')" "/bin/true"

# El snapshot es el contrato que el chequeo 10 normaliza y compara contra root.
# Desde el checkout se lee el archivo hermano; en el VPS (donde este test se
# copia a /tmp) se usa el snapshot que está desplegado. La variable permite
# probar una copia explícita sin tocar el crontab vivo.
TEST_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
CRON_SNAPSHOT_UNDER_TEST="${CRON_SNAPSHOT_UNDER_TEST:-$TEST_DIR/../crontab.snapshot}"
if [ ! -r "$CRON_SNAPSHOT_UNDER_TEST" ]; then
  CRON_SNAPSHOT_UNDER_TEST=/opt/legal-tech-microservices/ops/cron/crontab.snapshot
fi
normalizar_crontab() { grep -vE '^[[:space:]]*(#|$)' | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//' | sort; }

echo "== snapshot: stale-sync-alert en horario de oficina =="
STALE_SYNC_ALERT=$(normalizar_crontab < "$CRON_SNAPSHOT_UNDER_TEST" | grep -F '/api/cron/stale-sync-alert' || true)
expect_equals "solo agenda laboral Berlin para stale-sync-alert" "$STALE_SYNC_ALERT" "0 14,17,20 * * 1-5 /opt/estrado-cron/run-cron.sh /api/cron/stale-sync-alert"

cat > "$TMP/systemctl-worker-disabled" <<'EOF'
#!/bin/bash
if [ "$1" = "is-enabled" ] && [ "$2" = "estrado-pjud-worker.service" ]; then echo disabled; exit 1; fi
if [ "$1" = "is-active" ] && [ "$3" = "estrado-pjud-worker.service" ]; then exit 3; fi
exit 0
EOF
cat > "$TMP/systemctl-worker-enabled-down" <<'EOF'
#!/bin/bash
if [ "$1" = "is-enabled" ] && [ "$2" = "estrado-pjud-worker.service" ]; then echo enabled; exit 0; fi
if [ "$1" = "is-active" ] && [ "$3" = "estrado-pjud-worker.service" ]; then exit 3; fi
exit 0
EOF
cat > "$TMP/systemctl-worker-disabled-active" <<'EOF'
#!/bin/bash
if [ "$1" = "is-enabled" ] && [ "$2" = "estrado-pjud-worker.service" ]; then echo disabled; exit 1; fi
exit 0
EOF
cat > "$TMP/systemctl-worker-unknown" <<'EOF'
#!/bin/bash
if [ "$1" = "is-enabled" ]; then exit 4; fi
if [ "$1" = "is-active" ] && [ "$3" = "estrado-pjud.service" ]; then exit 0; fi
exit 4
EOF
cat > "$TMP/systemctl-sano" <<'EOF'
#!/bin/bash
exit 0
EOF
cat > "$TMP/sudo-sano" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "$TMP"/systemctl-worker-* "$TMP/systemctl-sano" "$TMP/sudo-sano"

echo "== chequeo 1: pausa deliberada no es falso incidente =="
OUT=$(WD_SYSTEMCTL="$TMP/systemctl-worker-disabled" run "$TMP/crontab-base")
expect_missing "worker disabled e inactivo es el gate esperado" "$OUT" "worker-down"

echo "== chequeo 1: worker habilitado pero caído sí alerta =="
OUT=$(WD_SYSTEMCTL="$TMP/systemctl-worker-enabled-down" run "$TMP/crontab-base")
expect_contains "worker que debía correr está caído" "$OUT" "worker-down"

echo "== chequeo 1: worker disabled pero activo viola el gate =="
OUT=$(WD_SYSTEMCTL="$TMP/systemctl-worker-disabled-active" run "$TMP/crontab-base")
expect_contains "detecta tráfico activo contra el gate" "$OUT" "worker-gate-violated"

echo "== chequeo 1: estado systemd desconocido nunca se interpreta como pausa =="
OUT=$(WD_SYSTEMCTL="$TMP/systemctl-worker-unknown" run "$TMP/crontab-base")
expect_contains "falla de observación alerta en vez de quedar silenciosa" "$OUT" "worker-state-unknown"

# Fixtures con fechas LOCALES, que es como las escribe run-cron.sh (el VPS es
# Europe/Berlin, no UTC). Si el chequeo comparara contra `date -u` esto fallaría
# cerca de medianoche.
HOY=$(date '+%Y-%m-%d %H:%M')
VIEJO=$(date -d '-3 days' '+%Y-%m-%d %H:%M')

echo "== chequeo 7: fallas =="
cat > "$TMP/fail.log" <<EOF
$HOY /api/cron/task-reminders - HTTP 404
$HOY /api/cron/event-reminders - HTTP 404
$HOY /api/cron/trial-emails - HTTP 200
EOF
OUT=$(run "$TMP/fail.log")
expect_contains "reporta el endpoint que falla" "$OUT" "/api/cron/task-reminders"
expect_contains "reporta el codigo"             "$OUT" "HTTP 404"
expect_contains "la firma incluye el estado"     "$OUT" "cron-fail:"
expect_missing  "no reporta el que dio 200"     "$OUT" "trial-emails"

echo "== chequeo 7: distingue codigos distintos =="
cat > "$TMP/mixed.log" <<EOF
$HOY /api/cron/task-reminders - HTTP 401
$HOY /api/cron/event-reminders - HTTP 500
EOF
OUT=$(run "$TMP/mixed.log")
expect_contains "la firma lista el estado" "$OUT" "cron-fail:"

echo "== chequeo 7: un blip que se recupera no despierta a nadie =="
# Con cooldown de 3h y ventana de 24h, alertar por un 404 suelto ya recuperado
# significaria 8 alertas por un blip. Lo que importa es la ULTIMA corrida.
cat > "$TMP/blip.log" <<EOF
$(date -d '-8 hours' '+%Y-%m-%d %H:%M') /api/cron/stale-sync-alert - HTTP 404
$HOY /api/cron/stale-sync-alert - HTTP 200
EOF
OUT=$(run "$TMP/blip.log")
expect_missing "blip recuperado: silencio" "$OUT" "cron-fail"

echo "== chequeo 7: roto de verdad (falla la ultima corrida) =="
cat > "$TMP/broken.log" <<EOF
$(date -d '-8 hours' '+%Y-%m-%d %H:%M') /api/cron/stale-sync-alert - HTTP 200
$HOY /api/cron/stale-sync-alert - HTTP 404
EOF
OUT=$(run "$TMP/broken.log")
expect_contains "ultima corrida rota: alerta" "$OUT" "cron-fail:"

echo "== chequeo 7: misma falla por endpoint/codigo deduplica hasta recuperar =="
WDS_CRON=$(mktemp -d "$TMP/wds-cron-XXXXXX")
cat > "$TMP/cron-500.log" <<EOF
$HOY /api/cron/task-reminders - HTTP 500
EOF
OUT=$(WDS="$WDS_CRON" WD_COOLDOWN=0 run "$TMP/cron-500.log")
expect_contains "primera falla 500 alerta" "$OUT" "cron-fail"
OUT=$(WDS="$WDS_CRON" WD_COOLDOWN=0 run "$TMP/cron-500.log")
expect_missing "500 persistente no re-spamea" "$OUT" "Crons de la app fallando"
cat > "$TMP/cron-401.log" <<EOF
$HOY /api/cron/task-reminders - HTTP 401
EOF
OUT=$(WDS="$WDS_CRON" WD_COOLDOWN=0 run "$TMP/cron-401.log")
expect_contains "cambio 500 a 401 vuelve a alertar" "$OUT" "cron-fail"
cat > "$TMP/cron-200.log" <<EOF
$HOY /api/cron/task-reminders - HTTP 200
EOF
OUT=$(WDS="$WDS_CRON" WD_COOLDOWN=0 run "$TMP/cron-200.log")
expect_missing "200 limpia el estado del endpoint" "$OUT" "Crons de la app fallando"
OUT=$(WDS="$WDS_CRON" WD_COOLDOWN=0 run "$TMP/cron-401.log")
expect_contains "recaida 401 vuelve a alertar" "$OUT" "cron-fail"
cat > "$TMP/cron-204.log" <<EOF
$HOY /api/cron/task-reminders - HTTP 204
EOF
OUT=$(WDS="$WDS_CRON" WD_COOLDOWN=0 run "$TMP/cron-204.log")
expect_missing "204 tambien limpia el estado" "$OUT" "Crons de la app fallando"
cat > "$TMP/cron-other-200.log" <<EOF
$HOY /api/cron/event-reminders - HTTP 200
EOF
OUT=$(WDS="$WDS_CRON" WD_COOLDOWN=0 run "$TMP/cron-other-200.log")
expect_missing "endpoint ausente no se considera recuperado" "$OUT" "Crons de la app fallando"
OUT=$(WDS="$WDS_CRON" WD_COOLDOWN=0 run "$TMP/cron-401.log")
expect_contains "recaida tras 204 vuelve a alertar" "$OUT" "cron-fail"

echo "== chequeo 7: corridas concurrentes no duplican una falla =="
WDS_CONCURRENT=$(mktemp -d "$TMP/wds-cron-concurrent-XXXXXX")
(WDS="$WDS_CONCURRENT" WD_COOLDOWN=0 run "$TMP/cron-500.log" > "$TMP/cron-concurrent-1.out") &
PID_ONE=$!
(WDS="$WDS_CONCURRENT" WD_COOLDOWN=0 run "$TMP/cron-500.log" > "$TMP/cron-concurrent-2.out") &
PID_TWO=$!
wait "$PID_ONE"; wait "$PID_TWO"
CRON_ALERTS=$(grep -h -c "Crons de la app fallando" "$TMP/cron-concurrent-1.out" "$TMP/cron-concurrent-2.out" | awk '{sum += $1} END {print sum + 0}')
expect_equals "corrida concurrente alerta una sola vez" "$CRON_ALERTS" "1"
if [ "$CRON_ALERTS" != "1" ]; then
  echo "       concurrente 1:"; cat "$TMP/cron-concurrent-1.out"
  echo "       concurrente 2:"; cat "$TMP/cron-concurrent-2.out"
fi

echo "== chequeo 7: silencio =="
printf '%s /api/cron/task-reminders - HTTP 200\n' "$VIEJO" > "$TMP/silent.log"
OUT=$(run "$TMP/silent.log")
expect_contains "detecta el silencio"       "$OUT" "cron-silent"
expect_missing  "silencio no reporta fallas" "$OUT" "cron-fail"

echo "== chequeo 7: log sano =="
cat > "$TMP/ok.log" <<EOF
$VIEJO /api/cron/task-reminders - HTTP 404
$HOY /api/cron/task-reminders - HTTP 200
EOF
OUT=$(run "$TMP/ok.log")
expect_missing "ignora fallas fuera de la ventana de 24h" "$OUT" "cron-fail"
expect_missing "no grita silencio si hay lineas frescas"  "$OUT" "cron-silent"

echo "== chequeo 7: log ilegible =="
OUT=$(run "$TMP/no-existe.log")
expect_contains "avisa si no puede leer el log" "$OUT" "cron-log-missing"

# --- Rotación del log -------------------------------------------------------
# El 2026-08-01 a las 00:00 logrotate creó el archivo nuevo vacío y a las 00:01 el
# watchdog alertó "ningún cron corrió en 24h" con las 8 corridas del día en HTTP 200
# dentro del .1. Estos tests son ese incidente.
echo "== chequeo 7: el log recién rotado NO es silencio =="
: > "$TMP/rot.log"
printf '%s /api/cron/task-reminders - HTTP 200\n' "$HOY" > "$TMP/rot.log.1"
OUT=$(run "$TMP/rot.log")
expect_missing "lee el .1 cuando el actual está vacío" "$OUT" "cron-silent"

echo "== chequeo 7: la linea diaria del backup NO tapa el silencio de la app =="
cat > "$TMP/solo-backup.log" <<EOF
$VIEJO /api/cron/task-reminders - HTTP 200
$HOY estrado-backup: /root/estrado-backups/estrado-x.tar.gz (8.0K)
EOF
OUT=$(run "$TMP/solo-backup.log")
expect_contains "backup fresco + crons viejos = silencio igual" "$OUT" "cron-silent"

echo "== chequeo 7: silencio de verdad, con rotado viejo =="
: > "$TMP/viejo.log"
printf '%s /api/cron/task-reminders - HTTP 200\n' "$VIEJO" > "$TMP/viejo.log.1"
OUT=$(run "$TMP/viejo.log")
expect_contains "nada fresco en ninguno de los dos: alerta" "$OUT" "cron-silent"

echo "== chequeo 7: el rotado se lee ANTES que el actual =="
# El awk se queda con la ÚLTIMA aparición de cada endpoint. Si los archivos se
# pasaran al revés, el 404 viejo del .1 pisaría al 200 nuevo y un endpoint sano se
# reportaría como roto. Este test es el que mata esa mutación.
printf '%s /api/cron/stale-sync-alert - HTTP 404\n' "$(date -d '-6 hours' '+%Y-%m-%d %H:%M')" > "$TMP/orden.log.1"
printf '%s /api/cron/stale-sync-alert - HTTP 200\n' "$HOY" > "$TMP/orden.log"
OUT=$(run "$TMP/orden.log")
expect_missing "el 404 rotado no pisa al 200 actual" "$OUT" "cron-fail"

echo "== chequeo 7: sin .1 sigue andando =="
printf '%s /api/cron/task-reminders - HTTP 200\n' "$HOY" > "$TMP/solo.log"
OUT=$(run "$TMP/solo.log")
expect_missing "sin rotado, sin silencio" "$OUT" "cron-silent"
expect_missing "sin rotado, sin fallas"   "$OUT" "cron-fail"

# --- Chequeo 9: salud de la API de scraping ---------------------------------
BASE="$TMP/base.log"
printf '%s /api/cron/task-reminders - HTTP 200\n' "$HOY" > "$BASE"

echo "== chequeo 8: stuck respeta la ventana programada del worker =="
# Cada límite mata una mutación distinta: abrir antes de las 10, cerrar a las 18,
# o contar durante el fin de semana. Los epochs son UTC y los resultados están
# verificados contra America/Santiago (UTC-4 en agosto de 2026).
OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH=$(date -u -d '2026-08-08T14:00:00Z' +%s) run "$BASE")
expect_missing "sábado: no evalúa causas atascadas" "$OUT" "scheduler no las está tomando"
OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH=$(date -u -d '2026-08-10T13:59:00Z' +%s) run "$BASE")
expect_missing "lunes 09:59: todavía no evalúa causas atascadas" "$OUT" "scheduler no las está tomando"
OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH=$(date -u -d '2026-08-10T14:00:00Z' +%s) run "$BASE")
expect_contains "lunes 10:00: evalúa causas atascadas" "$OUT" "scheduler no las está tomando"
# En verano Chile está UTC-3: este borde prueba que la ventana no quedó amarrada
# al offset UTC-4 de los casos de agosto.
OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH=$(date -u -d '2026-01-05T13:00:00Z' +%s) run "$BASE")
expect_contains "lunes 10:00 de verano: evalúa causas atascadas" "$OUT" "scheduler no las está tomando"
OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH=$(date -u -d '2026-08-14T21:59:00Z' +%s) run "$BASE")
expect_contains "viernes 17:59: sigue evaluando causas atascadas" "$OUT" "scheduler no las está tomando"
OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH=$(date -u -d '2026-08-14T22:00:00Z' +%s) run "$BASE")
expect_missing "viernes 18:00: deja de evaluar causas atascadas" "$OUT" "scheduler no las está tomando"
OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH=$(date -u -d '2026-08-08T14:00:00Z' +%s) run "$BASE" "http://127.0.0.1:1/health")
expect_missing "fuera de horario no tapa stuck con health roto" "$OUT" "scheduler no las está tomando"
expect_contains "fuera de horario conserva la alerta api-health" "$OUT" "api-health"

echo "== chequeo 8: mismo backlog no se repite hasta recuperación =="
STUCK_STATE="$TMP/stuck-state"
mkdir -p "$STUCK_STATE"
OUT=$(WDS="$STUCK_STATE" WD_COOLDOWN=0 WD_ENV="$TMP/watchdog.env" \
  WD_NOW_EPOCH=$(date -u -d '2026-08-10T14:00:00Z' +%s) WD_STUCK_COUNT=39 run "$BASE")
expect_contains "primer backlog alerta" "$OUT" "scheduler no las está tomando"
OUT=$(WDS="$STUCK_STATE" WD_COOLDOWN=0 WD_ENV="$TMP/watchdog.env" \
  WD_NOW_EPOCH=$(date -u -d '2026-08-10T14:00:00Z' +%s) WD_STUCK_COUNT=39 run "$BASE")
expect_missing "backlog idéntico queda deduplicado" "$OUT" "scheduler no las está tomando"
OUT=$(WDS="$STUCK_STATE" WD_COOLDOWN=0 WD_ENV="$TMP/watchdog.env" \
  WD_NOW_EPOCH=$(date -u -d '2026-08-10T14:00:00Z' +%s) WD_STUCK_COUNT=40 run "$BASE")
expect_contains "crecimiento del backlog vuelve a alertar" "$OUT" "scheduler no las está tomando"
OUT=$(WDS="$STUCK_STATE" WD_COOLDOWN=0 WD_ENV="$TMP/watchdog.env" \
  WD_NOW_EPOCH=$(date -u -d '2026-10-12T14:00:00Z' +%s) WD_STUCK_COUNT=0 run "$BASE")
expect_missing "recuperación limpia el estado del backlog" "$OUT" "scheduler no las está tomando"

echo "== chequeo 8: el control del proxy precede al scheduler =="
OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH=1786370400 \
  WD_PROXY_CONTROL_JSON='[{"status":"enabled","reason_code":null}]' run "$BASE")
expect_contains "proxy enabled conserva la alerta del scheduler" "$OUT" "scheduler no las está tomando"

OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH=1786370400 \
  WD_PROXY_CONTROL_JSON='[{"status":"paused","reason_code":"telemetry_unavailable"}]' run "$BASE")
expect_contains "pausa por telemetría explica la causa raíz" "$OUT" "proxy-control:telemetry-unavailable"
expect_missing "pausa por telemetría suprime scheduler contradictorio" "$OUT" "scheduler no las está tomando"

OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH=1786370400 \
  WD_PROXY_CONTROL_JSON='[{"status":"billing_exhausted","reason_code":"proxy_balance_exhausted"}]' run "$BASE")
expect_contains "billing explica la causa raíz" "$OUT" "proxy-control:billing-exhausted"
expect_missing "billing suprime scheduler contradictorio" "$OUT" "scheduler no las está tomando"

OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH=1786370400 \
  WD_PROXY_CONTROL_JSON='[{"status":"budget_exhausted","reason_code":"hard_budget_exhausted"}]' run "$BASE")
expect_contains "presupuesto explica la causa raíz" "$OUT" "proxy-control:budget-exhausted"
expect_missing "presupuesto suprime scheduler contradictorio" "$OUT" "scheduler no las está tomando"

OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH=1786370400 \
  WD_PROXY_CONTROL_JSON='[{"status":"paused","reason_code":"budget_config_missing"}]' run "$BASE")
expect_contains "configuración de presupuesto explica la causa raíz" "$OUT" "proxy-control:budget-exhausted"
expect_missing "configuración de presupuesto suprime scheduler" "$OUT" "scheduler no las está tomando"

OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH=1786370400 \
  WD_PROXY_CONTROL_JSON='[{"status":"paused","reason_code":"ops_pause"}]' run "$BASE")
expect_contains "pausa operacional explica la causa raíz" "$OUT" "proxy-control:operational-pause"
expect_missing "pausa operacional suprime scheduler" "$OUT" "scheduler no las está tomando"

OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH=1786370400 \
  WD_PROXY_CONTROL_JSON='[{"status":"paused","reason_code":"https://secret.invalid/raw-sentinel"}]' run "$BASE")
expect_contains "sentinel desconocido deja el chequeo ciego" "$OUT" "proxy-control-unavailable"
expect_missing "sentinel desconocido nunca se filtra" "$OUT" "https://secret.invalid/raw-sentinel"
expect_missing "control desconocido suprime scheduler" "$OUT" "scheduler no las está tomando"

OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH=1786370400 \
  WD_PROXY_CONTROL_JSON='' run "$BASE")
expect_contains "fila vacía deja el chequeo ciego" "$OUT" "proxy-control-unavailable"
expect_missing "fila vacía suprime scheduler" "$OUT" "scheduler no las está tomando"

OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH=1786370400 \
  WD_PROXY_CONTROL_JSON='{no-es-json}' run "$BASE")
expect_contains "JSON malformado deja el chequeo ciego" "$OUT" "proxy-control-unavailable"
expect_missing "JSON malformado suprime scheduler" "$OUT" "scheduler no las está tomando"

WDS=$(mktemp -d "$TMP/proxy-control-recovery-XXXXXX")
OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH=1786370400 \
  WD_PROXY_CONTROL_JSON='[{"status":"paused","reason_code":"telemetry_unavailable"}]' run "$BASE")
expect_contains "primera pausa queda registrada" "$OUT" "proxy-control:telemetry-unavailable"
OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH=1786370400 \
  WD_PROXY_CONTROL_JSON='[{"status":"enabled","reason_code":null}]' run "$BASE")
expect_contains "recuperación vuelve a evaluar scheduler" "$OUT" "scheduler no las está tomando"
OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH=1786370400 \
  WD_PROXY_CONTROL_JSON='[{"status":"paused","reason_code":"telemetry_unavailable"}]' run "$BASE")
expect_contains "recaída tras recuperación vuelve a alertar" "$OUT" "proxy-control:telemetry-unavailable"
unset WDS

echo "== chequeo 8: la recuperación fuera de ventana reinicia sólo con evidencia =="
# Esta secuencia mata la mutación que deja de observar el control fuera de horario:
# una pausa avisada el viernes debe poder recuperarse el fin de semana, para que una
# recaída idéntica del lunes sea una alerta nueva. No se consulta `stuck` fuera de
# horario ni se emite una alerta por esa lectura de control.
WDS=$(mktemp -d "$TMP/proxy-control-off-hours-recovery-XXXXXX")
VIERNES_1759=$(date -u -d '2026-08-14T21:59:00Z' +%s)
SABADO_1000=$(date -u -d '2026-08-15T14:00:00Z' +%s)
LUNES_1000=$(date -u -d '2026-08-17T14:00:00Z' +%s)
OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH="$VIERNES_1759" \
  WD_PROXY_CONTROL_JSON='[{"status":"paused","reason_code":"telemetry_unavailable"}]' run "$BASE")
expect_contains "viernes Chile alerta la pausa" "$OUT" "proxy-control:telemetry-unavailable"
OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH="$SABADO_1000" \
  WD_PROXY_CONTROL_JSON='[{"status":"enabled","reason_code":null}]' run "$BASE")
expect_missing "enabled fuera de ventana no alerta" "$OUT" "proxy-control:"
expect_missing "enabled fuera de ventana no ejecuta stuck" "$OUT" "scheduler no las está tomando"
OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH="$LUNES_1000" \
  WD_PROXY_CONTROL_JSON='[{"status":"paused","reason_code":"telemetry_unavailable"}]' run "$BASE")
expect_contains "misma pausa el lunes vuelve a alertar tras recuperación" "$OUT" "proxy-control:telemetry-unavailable"
unset WDS

echo "== chequeo 8: control incierto fuera de ventana no borra ni alerta =="
WDS=$(mktemp -d "$TMP/proxy-control-off-hours-unavailable-XXXXXX")
OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH="$VIERNES_1759" \
  WD_PROXY_CONTROL_JSON='[{"status":"paused","reason_code":"telemetry_unavailable"}]' run "$BASE")
expect_contains "viernes deja una causa deduplicada" "$OUT" "proxy-control:telemetry-unavailable"
STATE_BEFORE=$(cksum "$WDS/estrado-wd-proxy-control-root")
OUT=$(WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH="$SABADO_1000" \
  WD_PROXY_CONTROL_JSON='{"message":"401 sentinel secreto"}' run "$BASE")
expect_missing "control incierto fuera de ventana no genera alerta ciega" "$OUT" "proxy-control-unavailable"
expect_missing "control incierto fuera de ventana no filtra sentinel" "$OUT" "401 sentinel secreto"
expect_equals "control incierto fuera de ventana conserva la causa deduplicada" \
  "$(cksum "$WDS/estrado-wd-proxy-control-root")" "$STATE_BEFORE"
unset WDS

echo "== chequeo 8: consulta sólo causas elegibles =="
OUT=$(WD_BACKLOG_JSON='{"admission_paused":false,"overdue_eligible_count":2,"overdue_retained_count":8,"checked_at":"2026-08-10T14:00:00Z"}' run "$BASE")
expect_contains "backlog retenido se reporta" "$OUT" "8 causa(s) activa(s) con corridas antiguas retenidas"
expect_contains "backlog elegible no se oculta" "$OUT" "2 causa(s) activa(s) elegibles con next_sync_at vencido"
expect_contains "retención no oculta scheduler atrasado" "$OUT" "el scheduler no las está tomando"
OUT=$(WD_BACKLOG_JSON='{"admission_paused":true,"overdue_eligible_count":2,"overdue_retained_count":0,"checked_at":"2026-08-10T14:00:00Z"}' run "$BASE")
expect_contains "pausa explica el atraso" "$OUT" "admisión PJUD está pausada"
expect_missing "pausa no acusa scheduler" "$OUT" "el scheduler no las está tomando"
OUT=$(WD_BACKLOG_HTTP_STATUS=500 WD_BACKLOG_JSON='{"admission_paused":false,"overdue_eligible_count":2,"overdue_retained_count":0,"checked_at":"2026-08-10T14:00:00Z"}' run "$BASE")
expect_contains "HTTP 500 queda sin datos" "$OUT" "No pude consultar el backlog PJUD agregado"
expect_missing "HTTP 500 no inventa backlog" "$OUT" "2 causa(s) activa(s) con next_sync_at"

echo "== chequeo 8: fallos conservan estado y pausa reabre el incidente =="
WDS=$(mktemp -d "$TMP/backlog-state-XXXXXX")
BACKLOG_MIX='{"admission_paused":false,"overdue_eligible_count":2,"overdue_retained_count":8,"checked_at":"2026-08-10T14:00:00Z"}'
OUT=$(WD_BACKLOG_JSON="$BACKLOG_MIX" run "$BASE")
STUCK_BEFORE=$(cksum "$WDS/estrado-wd-stuck")
RETAINED_BEFORE=$(cksum "$WDS/estrado-wd-retained")
OUT=$(WD_BACKLOG_JSON='invalid secret body' run "$BASE")
expect_contains "contrato inválido alerta sin datos" "$OUT" "No pude consultar el backlog PJUD agregado"
expect_missing "error no expone el cuerpo" "$OUT" 'invalid secret body'
expect_equals "error conserva dedup elegible" "$(cksum "$WDS/estrado-wd-stuck")" "$STUCK_BEFORE"
expect_equals "error conserva dedup retenido" "$(cksum "$WDS/estrado-wd-retained")" "$RETAINED_BEFORE"
OUT=$(WD_BACKLOG_JSON="$BACKLOG_MIX" run "$BASE")
expect_missing "recuperar lectura no duplica retenidas" "$OUT" 'corridas antiguas retenidas'
OUT=$(WD_BACKLOG_JSON='{"admission_paused":true,"overdue_eligible_count":2,"overdue_retained_count":8,"checked_at":"2026-08-10T14:00:00Z"}' run "$BASE")
expect_missing "pausa con retenidas no acusa scheduler" "$OUT" 'el scheduler no las está tomando'
OUT=$(WD_BACKLOG_JSON="$BACKLOG_MIX" run "$BASE")
expect_contains "reasumir mismo backlog reabre incidente" "$OUT" 'el scheduler no las está tomando'
unset WDS

echo "== chequeo 8: números JSON deben caber en la aritmética de Bash =="
for BAD_COUNT in 1e100 -1 0.5 '"2"'; do
  OUT=$(WD_BACKLOG_JSON="{\"admission_paused\":false,\"overdue_eligible_count\":$BAD_COUNT,\"overdue_retained_count\":0,\"checked_at\":\"2026-08-10T14:00:00Z\"}" run "$BASE")
  expect_contains "conteo no soportado $BAD_COUNT queda sin datos" "$OUT" 'No pude consultar el backlog PJUD agregado'
done

echo "== chequeo 8: el lease activo queda fuera del request =="
mkdir -p "$TMP/curl-bin"
printf '%s\n' \
  '#!/bin/bash' \
  'printf "%s\\n" "$*" >> "$WD_CURL_LOG"' \
  'case " $* " in' \
  '  *" -I "*) printf "HTTP/1.1 200 OK\\r\\nContent-Range: 0-0/0\\r\\n\\r\\n" ;;' \
  "  *\"pjud_proxy_control?\"*) printf '[{\"status\":\"enabled\",\"reason_code\":null}]' ;;" \
  '  *"get_pjud_watchdog_backlog"*) printf "{\\"admission_paused\\":false,\\"overdue_eligible_count\\":0,\\"overdue_retained_count\\":0,\\"checked_at\\":\\"2026-08-10T14:00:00Z\\"}\\n200" ;;' \
  '  *) printf "[]" ;;' \
  'esac' > "$TMP/curl-bin/curl"
chmod +x "$TMP/curl-bin/curl"
run_with_captured_queries() { # <epoch>
  local state
  state=$(mktemp -d "$TMP/captured-query-state-XXXXXX")
  PATH="$TMP/curl-bin:$PATH" DRY_RUN=1 WD_ENV="$TMP/watchdog.env" WD_STATE_DIR="$state" \
    CRON_LOG="$BASE" API_HEALTH_URL="$SANO" WD_CRONTAB_SNAPSHOT="$TMP/crontab-base" \
    WD_CRONTAB_LIVE_FILE="$TMP/crontab-base" WD_SS_OUTPUT_FILE="$TMP/ss-sano" \
    WD_BACKUP_DIR="$TMP/backups-sanos" WD_JOURNAL_FILE="$TMP/journal-sano" \
    WD_NOW_EPOCH="$1" WD_PROXY_CONTROL_JSON='[{"status":"enabled","reason_code":null}]' \
    WD_STUCK_COUNT= bash "$WD" 2>/dev/null
}
STUCK_QUERY_LOG="$TMP/stuck-query.log"
: > "$STUCK_QUERY_LOG"
OUT=$(WD_CURL_LOG="$STUCK_QUERY_LOG" run_with_captured_queries "$(date -u -d '2026-08-10T14:00:00Z' +%s)")
expect_contains "consulta de backlog usa RPC" "$(<"$STUCK_QUERY_LOG")" \
  '/rpc/get_pjud_watchdog_backlog'
: > "$STUCK_QUERY_LOG"
OUT=$(WD_CURL_LOG="$STUCK_QUERY_LOG" run_with_captured_queries "$(date -u -d '2026-08-08T14:00:00Z' +%s)")
expect_missing "fuera de horario no consulta backlog" "$(<"$STUCK_QUERY_LOG")" '/rpc/get_pjud_watchdog_backlog'

echo "== smoke WD_LIVE: consulta control real, no el seam unitario =="
if [ "$LIVE_SMOKE" = "1" ]; then
  WD_LIVE=1
  WD_ENV="$LIVE_ENV"
  OUT=$(run "$BASE")
  unset WD_LIVE WD_ENV
  expect_missing "modo live puede leer pjud_proxy_control" "$OUT" \
    "No pude confirmar el control persistente de IPRoyal"
else
  : > "$STUCK_QUERY_LOG"
  WD_LIVE=1
  WD_ENV="$TMP/watchdog.env"
  WD_CURL_LOG="$STUCK_QUERY_LOG"
  export WD_CURL_LOG
  PATH="$TMP/curl-bin:$PATH"
  OUT=$(run "$BASE")
  PATH="${PATH#"$TMP/curl-bin:"}"
  unset WD_LIVE WD_ENV WD_CURL_LOG
  expect_contains "modo live consulta pjud_proxy_control" "$(<"$STUCK_QUERY_LOG")" \
    'pjud_proxy_control?select=status,reason_code&provider=eq.iproyal&limit=1'
fi

echo "== reloj y estado dry-run =="
INVALID_ERR="$TMP/invalid-now.err"
mkdir -p "$TMP/invalid-state"
if DRY_RUN=1 WD_ENV="$TMP/watchdog.env" WD_STATE_DIR="$TMP/invalid-state" \
  WD_NOW_EPOCH=invalido bash "$WD" >/dev/null 2>"$INVALID_ERR"; then
  echo "  FAIL WD_NOW_EPOCH inválido termina con error"; FAIL=$((FAIL+1))
else
  echo "  ok   WD_NOW_EPOCH inválido termina con error"; PASS=$((PASS+1))
fi
expect_contains "WD_NOW_EPOCH inválido explica el problema" "$(<"$INVALID_ERR")" "WD_NOW_EPOCH inválido"

OVERFLOW_ERR="$TMP/overflow-now.err"
if DRY_RUN=1 WD_ENV="$TMP/watchdog.env" WD_STATE_DIR="$TMP/overflow-state" \
  WD_NOW_EPOCH=9223372036854775807 bash "$WD" >/dev/null 2>"$OVERFLOW_ERR"; then
  echo "  FAIL WD_NOW_EPOCH fuera de rango termina con error"; FAIL=$((FAIL+1))
else
  echo "  ok   WD_NOW_EPOCH fuera de rango termina con error"; PASS=$((PASS+1))
fi
expect_contains "WD_NOW_EPOCH fuera de rango explica el problema" "$(<"$OVERFLOW_ERR")" "WD_NOW_EPOCH inválido"

echo "== WD_NOW_EPOCH con ceros iniciales usa decimal =="
mkdir -p "$TMP/date-bin"
printf '%s\n' \
  '#!/bin/bash' \
  'printf "%s\\n" "$*" >> "$WD_DATE_LOG"' \
  'exec /usr/bin/date "$@"' > "$TMP/date-bin/date"
chmod +x "$TMP/date-bin/date"
run_leading_zero_epoch() { # <epoch>
  local state
  state=$(mktemp -d "$TMP/leading-zero-state-XXXXXX")
  PATH="$TMP/date-bin:$PATH" DRY_RUN=1 WD_ENV="$TMP/watchdog.env" WD_STATE_DIR="$state" \
    CRON_LOG="$BASE" API_HEALTH_URL="$SANO" WD_CRONTAB_SNAPSHOT="$TMP/crontab-base" \
    WD_CRONTAB_LIVE_FILE="$TMP/crontab-base" WD_SS_OUTPUT_FILE="$TMP/ss-sano" \
    WD_BACKUP_DIR="$TMP/backups-sanos" WD_JOURNAL_FILE="$TMP/journal-sano" \
    WD_NOW_EPOCH="$1" WD_STUCK_COUNT=39 bash "$WD" 2>/dev/null
}
EPOCH_DATE_LOG="$TMP/leading-zero-date.log"
: > "$EPOCH_DATE_LOG"
if WD_DATE_LOG="$EPOCH_DATE_LOG" run_leading_zero_epoch 010; then
  echo "  ok   010 se acepta como epoch decimal"; PASS=$((PASS+1))
else
  echo "  FAIL 010 se acepta como epoch decimal"; FAIL=$((FAIL+1))
fi
expect_contains "010 normaliza el reloj a 10 decimal" "$(<"$EPOCH_DATE_LOG")" "-d @10"
: > "$EPOCH_DATE_LOG"
if WD_DATE_LOG="$EPOCH_DATE_LOG" run_leading_zero_epoch 08; then
  echo "  ok   08 se acepta como epoch decimal"; PASS=$((PASS+1))
else
  echo "  FAIL 08 se acepta como epoch decimal"; FAIL=$((FAIL+1))
fi
expect_contains "08 normaliza el reloj a 8 decimal" "$(<"$EPOCH_DATE_LOG")" "-d @8"

DEFAULT_STATE_DIR=$(mktemp -d "$TMP/default-state-XXXXXX")
printf 'no tocar\n' > "$DEFAULT_STATE_DIR/estrado-wd-state"
DEFAULT_STATE_CHECKSUM=$(md5sum "$DEFAULT_STATE_DIR/estrado-wd-state")
OUT=$(DRY_RUN=1 WD_ENV="$TMP/watchdog.env" WD_DEFAULT_STATE_DIR="$DEFAULT_STATE_DIR" CRON_LOG="$BASE" API_HEALTH_URL="$SANO" \
  WD_CRONTAB_SNAPSHOT="$TMP/crontab-base" WD_CRONTAB_LIVE_FILE="$TMP/crontab-base" \
  WD_SS_OUTPUT_FILE="$TMP/ss-sano" WD_BACKUP_DIR="$TMP/backups-sanos" \
  WD_JOURNAL_FILE="$TMP/journal-sano" WD_NOW_EPOCH=$(date -u -d '2026-08-10T14:00:00Z' +%s) \
  WD_STUCK_COUNT=39 bash "$WD" 2>/dev/null)
expect_equals "dry-run sin WD_STATE_DIR no toca el estado por defecto" \
  "$(md5sum "$DEFAULT_STATE_DIR/estrado-wd-state")" "$DEFAULT_STATE_CHECKSUM"

EMPTY_STATE_DIR=$(mktemp -d "$TMP/empty-state-XXXXXX")
printf 'no tocar\n' > "$EMPTY_STATE_DIR/estrado-wd-state"
EMPTY_STATE_CHECKSUM=$(md5sum "$EMPTY_STATE_DIR/estrado-wd-state")
OUT=$(DRY_RUN=1 WD_ENV="$TMP/watchdog.env" WD_STATE_DIR="" WD_DEFAULT_STATE_DIR="$EMPTY_STATE_DIR" \
  CRON_LOG="$BASE" API_HEALTH_URL="$SANO" WD_CRONTAB_SNAPSHOT="$TMP/crontab-base" \
  WD_CRONTAB_LIVE_FILE="$TMP/crontab-base" WD_SS_OUTPUT_FILE="$TMP/ss-sano" \
  WD_BACKUP_DIR="$TMP/backups-sanos" WD_JOURNAL_FILE="$TMP/journal-sano" \
  WD_NOW_EPOCH=$(date -u -d '2026-08-10T14:00:00Z' +%s) WD_STUCK_COUNT=39 bash "$WD" 2>/dev/null)
expect_equals "dry-run con WD_STATE_DIR vacío no toca el estado por defecto" \
  "$(md5sum "$EMPTY_STATE_DIR/estrado-wd-state")" "$EMPTY_STATE_CHECKSUM"

mkdir -p "$TMP/mktemp-fail-bin"
printf '%s\n' '#!/bin/bash' 'exit 1' > "$TMP/mktemp-fail-bin/mktemp"
chmod +x "$TMP/mktemp-fail-bin/mktemp"
MKTEMP_ERR="$TMP/mktemp-fail.err"
if env -u WD_STATE_DIR PATH="$TMP/mktemp-fail-bin:$PATH" DRY_RUN=1 WD_ENV="$TMP/watchdog.env" \
  CRON_LOG="$BASE" API_HEALTH_URL="$SANO" WD_CRONTAB_SNAPSHOT="$TMP/crontab-base" \
  WD_CRONTAB_LIVE_FILE="$TMP/crontab-base" WD_SS_OUTPUT_FILE="$TMP/ss-sano" \
  WD_BACKUP_DIR="$TMP/backups-sanos" WD_JOURNAL_FILE="$TMP/journal-sano" \
  WD_NOW_EPOCH=$(date -u -d '2026-08-10T14:00:00Z' +%s) WD_STUCK_COUNT=39 \
  bash "$WD" >/dev/null 2>"$MKTEMP_ERR"; then
  echo "  FAIL mktemp fallido aborta dry-run"; FAIL=$((FAIL+1))
else
  echo "  ok   mktemp fallido aborta dry-run"; PASS=$((PASS+1))
fi
expect_contains "mktemp fallido explica el problema" "$(<"$MKTEMP_ERR")" "estado efímero"

# --- Chequeo 8b: worker vivo que no trabaja ----------------------------------
# El 30-dic el worker quedó en `starting` con systemd en `active` y heartbeats
# frescos: nada lo trató como caída.
cat > "$TMP/systemctl-worker-on" <<'EOF'
#!/bin/bash
if [ "$1" = "is-enabled" ]; then echo enabled; fi
exit 0
EOF
chmod +x "$TMP/systemctl-worker-on"

lunes() { date -u -d "2026-08-10T$1Z" +%s; }   # Chile = UTC-4 en agosto
PARADO="Sincronización PJUD parada"
sync_run() { # <estado-dir> <epoch> <status> [success_json] [backlog]
  WDS="$1" WD_ENV="$TMP/watchdog.env" WD_NOW_EPOCH="$2" WD_SYSTEMCTL="$TMP/systemctl-worker-on" \
    WD_HEARTBEAT_JSON="$(heartbeat "$3" "$2")" WD_SUCCESS_JSON="${4-[{\"id\":\"run-1\"\}]}" \
    WD_STUCK_COUNT="${5:-0}" run "$BASE"
}

echo "== chequeo 8b: estado distinto de running por más de 15 min =="
S=$(mktemp -d "$TMP/sync-XXXXXX")
OUT=$(sync_run "$S" "$(lunes 14:00:00)" starting)
expect_missing "primera observación en starting: todavía no" "$OUT" "$PARADO"
OUT=$(sync_run "$S" "$(lunes 14:15:00)" starting)
expect_contains "15 min en starting: avisa" "$OUT" "$PARADO"
expect_contains "dice el estado" "$OUT" "starting"
OUT=$(sync_run "$S" "$(lunes 14:30:00)" starting)
expect_missing "a los 15 min no repite" "$OUT" "$PARADO"
OUT=$(sync_run "$S" "$(lunes 17:00:00)" starting)
expect_missing "antes de 3 h no repite" "$OUT" "$PARADO"
OUT=$(sync_run "$S" "$(lunes 17:15:00)" starting)
expect_contains "a las 3 h repite aunque nada cambie" "$OUT" "$PARADO"

echo "== chequeo 8b: recuperarse reinicia el reloj de los 15 min =="
S=$(mktemp -d "$TMP/sync-XXXXXX")
sync_run "$S" "$(lunes 14:00:00)" backoff >/dev/null
sync_run "$S" "$(lunes 14:15:00)" running >/dev/null
OUT=$(sync_run "$S" "$(lunes 14:30:00)" backoff)
expect_missing "un blip posterior no hereda la antigüedad" "$OUT" "$PARADO"

echo "== chequeo 8b: pausas, mantención y fuera de horario no son incidente =="
S=$(mktemp -d "$TMP/sync-XXXXXX")
sync_run "$S" "$(lunes 14:00:00)" paused >/dev/null
OUT=$(sync_run "$S" "$(lunes 14:15:00)" paused)
expect_missing "pausa deliberada" "$OUT" "$PARADO"
printf '{"state":"hold","created_at":"2026-08-10T14:00:00+00:00"}\n' > "$TMP/hold.json"
S=$(mktemp -d "$TMP/sync-XXXXXX")
WD_MAINTENANCE_CONTROL="$TMP/hold.json" sync_run "$S" "$(lunes 14:00:00)" starting '[]' 5 >/dev/null
OUT=$(WD_MAINTENANCE_CONTROL="$TMP/hold.json" sync_run "$S" "$(lunes 14:15:00)" starting '[]' 5)
expect_missing "hold de mantenimiento reciente" "$OUT" "$PARADO"
OUT=$(WD_MAINTENANCE_CONTROL="$TMP/hold.json" sync_run "$S" "$(lunes 15:00:00)" paused '[]' 5)
expect_contains "un hold de una hora ya no es mantención" "$OUT" "hold de mantenimiento hace 60 min"
S=$(mktemp -d "$TMP/sync-XXXXXX")
sync_run "$S" "$(date -u -d '2026-08-08T14:00:00Z' +%s)" starting '[]' 5 >/dev/null
OUT=$(sync_run "$S" "$(date -u -d '2026-08-08T14:15:00Z' +%s)" starting '[]' 5)
expect_missing "sábado" "$OUT" "$PARADO"
S=$(mktemp -d "$TMP/sync-XXXXXX")
sync_run "$S" "$(lunes 11:30:00)" idle_off_hours >/dev/null
OUT=$(sync_run "$S" "$(lunes 11:45:00)" idle_off_hours)
expect_missing "lunes 07:45 Chile: fuera de horario" "$OUT" "$PARADO"
sync_run "$S" "$(lunes 12:00:00)" starting >/dev/null
OUT=$(sync_run "$S" "$(lunes 12:15:00)" starting)
expect_contains "lunes 08:15 Chile: ya debería estar running" "$OUT" "$PARADO"

echo "== chequeo 8b: causas vencidas y ninguna corrida exitosa en 2 h =="
S=$(mktemp -d "$TMP/sync-XXXXXX")
OUT=$(sync_run "$S" "$(lunes 14:00:00)" running '[]' 5)
expect_contains "running pero sin producir: avisa" "$OUT" "$PARADO"
expect_contains "dice cuántas vencidas" "$OUT" "5 causa(s) vencida(s)"
OUT=$(sync_run "$S" "$(lunes 14:15:00)" running '[]' 5)
expect_missing "no repite a los 15 min" "$OUT" "$PARADO"
OUT=$(sync_run "$S" "$(lunes 17:00:00)" running '[]' 5)
expect_contains "a las 3 h repite con el mismo conteo" "$OUT" "$PARADO"
S=$(mktemp -d "$TMP/sync-XXXXXX")
OUT=$(sync_run "$S" "$(lunes 14:00:00)" running '[{"id":"run-9"}]' 5)
expect_missing "hubo un éxito reciente" "$OUT" "$PARADO"
OUT=$(sync_run "$S" "$(lunes 14:00:00)" running '[]' 0)
expect_missing "sin causas vencidas" "$OUT" "$PARADO"
OUT=$(sync_run "$S" "$(lunes 13:00:00)" running '[]' 5)
expect_missing "09:00 Chile: todavía no hubo 2 h de oportunidad" "$OUT" "$PARADO"
OUT=$(WD_PROXY_CONTROL_JSON='[{"status":"paused","reason_code":"ops_pause"}]' sync_run "$S" "$(lunes 14:00:00)" running '[]' 5)
expect_missing "proxy pausado a propósito" "$OUT" "$PARADO"
OUT=$(WD_BACKLOG_JSON='{"admission_paused":true,"overdue_eligible_count":5,"overdue_retained_count":0,"checked_at":"2026-08-10T14:00:00Z"}' \
  sync_run "$S" "$(lunes 14:00:00)" running '[]')
expect_missing "admisión PJUD pausada a propósito" "$OUT" "$PARADO"

echo "== chequeo 8b: leer y fallar no es estar sano =="
S=$(mktemp -d "$TMP/sync-XXXXXX")
OUT=$(sync_run "$S" "$(lunes 14:00:00)" running '{"message":"SECRET"}' 5)
expect_contains "corridas ilegibles: lo dice" "$OUT" "sync-progress-unreadable"
expect_missing "sin filtrar el cuerpo" "$OUT" "SECRET"
OUT=$(WDS="$S" WD_ENV="$TMP/watchdog.env" WD_SYSTEMCTL="$TMP/systemctl-worker-on" WD_HEARTBEAT_JSON='no-json' run "$BASE")
expect_contains "heartbeat ilegible: lo dice" "$OUT" "sync-heartbeat-unreadable"

echo "== chequeo 8b: las consultas reales =="
SYNC_QUERY_LOG="$TMP/sync-query.log"
: > "$SYNC_QUERY_LOG"
OUT=$(WD_CURL_LOG="$SYNC_QUERY_LOG" PATH="$TMP/curl-bin:$PATH" DRY_RUN=1 WD_ENV="$TMP/watchdog.env" \
  WD_STATE_DIR="$(mktemp -d "$TMP/sync-XXXXXX")" CRON_LOG="$BASE" API_HEALTH_URL="$SANO" \
  WD_SYSTEMCTL="$TMP/systemctl-worker-on" WD_SUDO="$TMP/sudo-sano" WD_CRONTAB_SNAPSHOT="$TMP/crontab-base" \
  WD_CRONTAB_LIVE_FILE="$TMP/crontab-base" WD_SS_OUTPUT_FILE="$TMP/ss-sano" \
  WD_BACKUP_DIR="$TMP/backups-sanos" WD_JOURNAL_FILE="$TMP/journal-sano" \
  WD_MAINTENANCE_CONTROL="$TMP/sin-control.json" WD_NOW_EPOCH="$(lunes 14:00:00)" \
  WD_BACKLOG_JSON='{"admission_paused":false,"overdue_eligible_count":5,"overdue_retained_count":0,"checked_at":"2026-08-10T14:00:00Z"}' \
  bash "$WD" 2>/dev/null)
expect_contains "lee el estado del heartbeat" "$(<"$SYNC_QUERY_LOG")" \
  'sync_worker_heartbeats?select=status,last_heartbeat_at&order=last_heartbeat_at.desc&limit=1'
expect_contains "busca éxitos de las últimas 2 h" "$(<"$SYNC_QUERY_LOG")" \
  'case_sync_runs?select=id&status=eq.success&finished_at=gte.2026-08-10T12:00:00Z&limit=1'

echo "== chequeo 9: una API ociosa NO es una API caída =="
# ESTE es el test que sostiene el diseño. El fixture tiene total_requests=0 y
# last_successful_request=null, que es literalmente lo que devolvía /api/v1/health
# durante el outage — y también lo que devuelve una semana sana, porque en 7 días
# entraron 2 búsquedas reales. Si alguna vez alguien agrega "alertar cuando no hay
# tráfico", este test se pone rojo, y esa es toda su razón de existir.
OUT=$(run "$BASE" "$SANO")
expect_missing "sin tráfico y sin éxitos: silencio" "$OUT" "api-health"
expect_missing "no inventa una falla de pool"       "$OUT" "pool-fail"

echo "== chequeo 9: el pool que no entrega sesión SÍ alerta =="
sed 's/"total_pool_failures":0/"total_pool_failures":7/' "$TMP/www/sano.json" > "$TMP/www/pool.json"
OUT=$(run "$BASE" "http://127.0.0.1:$PORT/pool.json")
expect_contains "reporta la falla del pool" "$OUT" "pool-fail"
expect_contains "dice cuántas veces"        "$OUT" "7 vez"
# El uptime va en el mensaje porque el contador se resetea con el proceso: 7 fallas en
# 2h y 7 en 4 días son incidentes distintos. 329667s del fixture = 91h.
expect_contains "sitúa el conteo en el uptime" "$OUT" "91h"

echo "== chequeo 9: la API que no contesta =="
OUT=$(run "$BASE" "http://127.0.0.1:$PORT/no-existe.json")
expect_contains "contestó mal: alerta"  "$OUT" "api-health:404"
OUT=$(run "$BASE" "http://127.0.0.1:1/health")
expect_contains "no contestó: alerta"   "$OUT" "api-health:000"

echo "== chequeo 9: contador ausente = chequeo ciego, y se dice =="
# Una instancia anterior al #21 no expone total_pool_failures. Sin este aviso el
# chequeo miraría una clave inexistente y se vería igual que uno sano.
jq 'del(.total_pool_failures)' "$TMP/www/sano.json" > "$TMP/www/viejo.json"
WDS=$(mktemp -d "$TMP/st-XXXX")
OUT=$(run "$BASE" "http://127.0.0.1:$PORT/viejo.json")
expect_contains "avisa que está ciego"        "$OUT" "pool-metric-missing"
OUT=$(run "$BASE" "http://127.0.0.1:$PORT/viejo.json")
expect_missing  "y no lo repite en la corrida siguiente" "$OUT" "pool-metric-missing"
OUT=$(run "$BASE" "$SANO")                     # vuelve a aparecer el contador
OUT=$(run "$BASE" "http://127.0.0.1:$PORT/viejo.json")
expect_contains "si desaparece de nuevo, vuelve a avisar" "$OUT" "pool-metric-missing"
unset WDS

# --- Consultas a Supabase que fallan ----------------------------------------
# `curl` que no llega y un `[]` legítimo dejan la lista de IDs vacía exactamente
# igual. Confundirlos costaba dos veces: el fallo quedaba mudo, y además se
# reescribía en vacío el archivo de "ya avisado", así que la corrida siguiente
# volvía a alertar por causas viejas.
echo "== consultar y fallar no es lo mismo que no encontrar nada =="
printf 'SUPABASE_URL=http://127.0.0.1:1\nSUPABASE_SERVICE_KEY=fake-para-el-test\n' > "$TMP/roto.env"
CAIDO=$(mktemp -d "$TMP/caido-XXXX")
FAKE_ID="11111111-2222-3333-4444-555555555555"
printf '%s\n' "$FAKE_ID" > "$CAIDO/estrado-wd-suspended"
WDS="$CAIDO"
OUT=$(WD_ENV="$TMP/roto.env" run "$BASE" "$SANO")
unset WDS
expect_contains "avisa que no pudo consultar las causas" "$OUT" "cases-query-fail"
expect_contains "avisa que no pudo contar"               "$OUT" "count-fail"
expect_missing  "no inventa causas suspendidas"          "$OUT" "monitoreo SUSPENDIDO"
# El de arriba es el síntoma; este es el daño real que se estaba causando.
if grep -qF "$FAKE_ID" "$CAIDO/estrado-wd-suspended"; then
  echo "  ok   NO borra el estado de 'ya avisado'"; PASS=$((PASS+1))
else
  echo "  FAIL NO borra el estado de 'ya avisado' — el archivo quedó sin el ID previo"; FAIL=$((FAIL+1))
fi

echo "== conteo Supabase tolera un fallo transitorio =="
COUNT_ATTEMPTS="$TMP/count-attempts"
: > "$COUNT_ATTEMPTS"
cat > "$TMP/count-recovers" <<'EOF'
#!/bin/bash
printf 'x\n' >> "$WD_COUNT_ATTEMPTS"
if [ "$(wc -l < "$WD_COUNT_ATTEMPTS")" -eq 1 ]; then
  printf 'HTTP/2 200\r\ncontent-type: application/json\r\n\r\n'
  exit 0
fi
printf 'HTTP/2 200\r\ncontent-range: */0\r\n\r\n'
EOF
chmod +x "$TMP/count-recovers"
OUT=$(WD_COUNT_CURL="$TMP/count-recovers" WD_COUNT_ATTEMPTS="$COUNT_ATTEMPTS" run "$BASE" "$SANO")
expect_missing "un blip recuperado no alerta count-fail" "$OUT" "count-fail:blocked"
expect_equals "reintenta una vez y usa el conteo válido" "$(wc -l < "$COUNT_ATTEMPTS" | tr -d ' ')" "2"

echo "== conteo Supabase alerta sólo tras agotar retries =="
: > "$COUNT_ATTEMPTS"
cat > "$TMP/count-down" <<'EOF'
#!/bin/bash
printf 'x\n' >> "$WD_COUNT_ATTEMPTS"
exit 28
EOF
chmod +x "$TMP/count-down"
OUT=$(WD_COUNT_CURL="$TMP/count-down" WD_COUNT_ATTEMPTS="$COUNT_ATTEMPTS" run "$BASE" "$SANO")
expect_contains "agotamiento mantiene el chequeo sin datos" "$OUT" "count-fail:blocked"
expect_equals "agota exactamente tres intentos" "$(wc -l < "$COUNT_ATTEMPTS" | tr -d ' ')" "3"

echo "== conteo Supabase reintenta los status HTTP transitorios =="
cat > "$TMP/count-status-recovers" <<'EOF'
#!/bin/bash
printf 'x\n' >> "$WD_COUNT_ATTEMPTS"
if [ "$(wc -l < "$WD_COUNT_ATTEMPTS")" -eq 1 ]; then
  printf 'HTTP/2 %s\r\n\r\n' "$WD_COUNT_STATUS"
else
  printf 'HTTP/2 200\r\ncontent-range: */0\r\n\r\n'
fi
EOF
chmod +x "$TMP/count-status-recovers"
for STATUS in 408 425 429 503; do
  : > "$COUNT_ATTEMPTS"
  OUT=$(WD_COUNT_CURL="$TMP/count-status-recovers" WD_COUNT_ATTEMPTS="$COUNT_ATTEMPTS" \
    WD_COUNT_STATUS="$STATUS" run "$BASE" "$SANO")
  expect_missing "HTTP $STATUS se recupera sin count-fail" "$OUT" "count-fail:blocked"
  expect_equals "HTTP $STATUS hace dos intentos" "$(wc -l < "$COUNT_ATTEMPTS" | tr -d ' ')" "2"
done

echo "== conteo Supabase no reintenta un 4xx permanente =="
: > "$COUNT_ATTEMPTS"
OUT=$(WD_COUNT_CURL="$TMP/count-status-recovers" WD_COUNT_ATTEMPTS="$COUNT_ATTEMPTS" \
  WD_COUNT_STATUS=401 run "$BASE" "$SANO")
expect_contains "HTTP 401 mantiene el chequeo sin datos" "$OUT" "count-fail:blocked"
expect_equals "HTTP 401 corta tras un intento" "$(wc -l < "$COUNT_ATTEMPTS" | tr -d ' ')" "1"

echo "== listas Supabase: retry acotado, diagnostico y estado durable =="
cat > "$TMP/cases-response" <<'EOF'
#!/bin/bash
if [[ "$*" != *"tracking_status=eq.suspended"* ]]; then
  printf '[]\n200\n0.010'
  exit 0
fi
printf 'x\n' >> "$WD_CASES_ATTEMPTS"
if [ "$WD_CASES_MODE" = recover ] && [ "$(wc -l < "$WD_CASES_ATTEMPTS")" -gt 1 ]; then
  printf '[]\n200\n0.010'
elif [ "$WD_CASES_MODE" = malformed ]; then
  printf '[{"id":null,"case_number":"SECRET"}]\n200\n0.011'
elif [ "$WD_CASES_MODE" = multiple ]; then
  printf 'null\n[]\n200\n0.011'
else
  printf '{"message":"SECRET error body"}\n%s\n0.012' "$WD_CASES_STATUS"
fi
EOF
chmod +x "$TMP/cases-response"
export WD_CASES_ATTEMPTS="$TMP/cases-attempts" WD_CASES_MODE=recover WD_CASES_STATUS=504
for STATUS in 504 429 200; do
  : > "$WD_CASES_ATTEMPTS"
  WD_CASES_STATUS="$STATUS"
  OUT=$(WD_CASES_CURL="$TMP/cases-response" WD_TEST_DIAGNOSTICS="$TMP/cases-log" run "$BASE" "$SANO")
  expect_missing "HTTP $STATUS recuperado no alerta por lista" "$OUT" "cases-query-fail:suspended"
  expect_equals "HTTP $STATUS recupera con un retry" "$(wc -l < "$WD_CASES_ATTEMPTS" | tr -d ' ')" "2"
  expect_contains "queda evidencia de la recuperacion" "$(<"$TMP/cases-log")" '"recovered":true'
  expect_missing "no filtra el cuerpo" "$(<"$TMP/cases-log")" SECRET
done
for WD_CASES_MODE in down malformed multiple; do
  export WD_CASES_MODE
  WD_CASES_STATUS=504
  : > "$WD_CASES_ATTEMPTS"
  WDS=$(mktemp -d "$TMP/cases-state-XXXXXX")
  printf '%s\n' "$FAKE_ID" > "$WDS/estrado-wd-suspended"
  OUT=$(WD_CASES_CURL="$TMP/cases-response" run "$BASE" "$SANO")
  expect_contains "agotado $WD_CASES_MODE alerta" "$OUT" "cases-query-fail:suspended"
  expect_equals "agotado $WD_CASES_MODE preserva estado" "$(<"$WDS/estrado-wd-suspended")" "$FAKE_ID"
  expect_equals "agotado $WD_CASES_MODE termina en tres intentos" "$(wc -l < "$WD_CASES_ATTEMPTS" | tr -d ' ')" "3"
  expect_missing "agotado no filtra el cuerpo" "$OUT" SECRET
  unset WDS
done
export WD_CASES_MODE=down WD_CASES_STATUS=401
: > "$WD_CASES_ATTEMPTS"
OUT=$(WD_CASES_CURL="$TMP/cases-response" run "$BASE" "$SANO")
expect_equals "401 no se reintenta" "$(wc -l < "$WD_CASES_ATTEMPTS" | tr -d ' ')" "1"
expect_contains "alerta informa HTTP exacto" "$OUT" "http_401"
cat > "$TMP/capture-logger" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$WD_CAPTURE_LOG"
EOF
chmod +x "$TMP/capture-logger"
export WD_CAPTURE_LOG="$TMP/journal-events" WD_CASES_MODE=recover WD_CASES_STATUS=504
: > "$WD_CASES_ATTEMPTS"
OUT=$(WD_CASES_CURL="$TMP/cases-response" WD_LOGGER="$TMP/capture-logger" run "$BASE" "$SANO")
expect_contains "telemetria llega al journal aunque cron descarte stderr" "$(<"$WD_CAPTURE_LOG")" '"recovered":true'
expect_contains "journal usa tag estable" "$(<"$WD_CAPTURE_LOG")" '-t estrado-watchdog --'
expect_missing "journal no filtra payloads" "$(<"$WD_CAPTURE_LOG")" SECRET
: > "$WD_CASES_ATTEMPTS"
OUT=$(WD_CASES_CURL="$TMP/cases-response" WD_LOGGER=/bin/false run "$BASE" "$SANO")
expect_missing "logger fallido no altera lectura recuperada" "$OUT" "cases-query-fail:suspended"
unset WD_CAPTURE_LOG
unset WD_CASES_ATTEMPTS WD_CASES_MODE WD_CASES_STATUS

echo "== chequeo 10: crontab drift =="
cat > "$TMP/ct-snap" <<'EOF'
# comentario que no cuenta
0 11 * * * /opt/estrado-cron/run-cron.sh /api/cron/task-reminders

0 12 * * * /opt/estrado-cron/estrado-digest.sh >/dev/null 2>&1
EOF
cat > "$TMP/ct-igual" <<'EOF'
0 12 * * *   /opt/estrado-cron/estrado-digest.sh >/dev/null 2>&1
0 11 * * * /opt/estrado-cron/run-cron.sh /api/cron/task-reminders
EOF
OUT=$(WD_CRONTAB_SNAPSHOT="$TMP/ct-snap" WD_CRONTAB_LIVE_FILE="$TMP/ct-igual" run "$BASE")
expect_missing "comentarios, espaciado y orden no son drift" "$OUT" "crontab"

cat > "$TMP/ct-drift" <<'EOF'
0 11 * * * /opt/estrado-cron/run-cron.sh /api/cron/task-reminders
EOF
OUT=$(WD_CRONTAB_SNAPSHOT="$TMP/ct-snap" WD_CRONTAB_LIVE_FILE="$TMP/ct-drift" run "$BASE")
expect_contains "linea ejecutable que falta = drift" "$OUT" "crontab-drift"
expect_contains "el diff muestra la linea faltante"  "$OUT" "estrado-digest.sh"

echo "== chequeo 10: el mismo drift avisa una sola vez, la recaida re-avisa =="
WDS_CT=$(mktemp -d "$TMP/wds-ct-XXXXXX")
OUT=$(WDS="$WDS_CT" WD_CRONTAB_SNAPSHOT="$TMP/ct-snap" WD_CRONTAB_LIVE_FILE="$TMP/ct-drift" run "$BASE")
expect_contains "primera vez: avisa" "$OUT" "crontab-drift"
OUT=$(WDS="$WDS_CT" WD_CRONTAB_SNAPSHOT="$TMP/ct-snap" WD_CRONTAB_LIVE_FILE="$TMP/ct-drift" run "$BASE")
expect_missing "mismo drift: silencio" "$OUT" "crontab-drift"
OUT=$(WDS="$WDS_CT" WD_CRONTAB_SNAPSHOT="$TMP/ct-snap" WD_CRONTAB_LIVE_FILE="$TMP/ct-igual" run "$BASE")
expect_missing "drift resuelto: silencio" "$OUT" "crontab-drift"
OUT=$(WDS="$WDS_CT" WD_CRONTAB_SNAPSHOT="$TMP/ct-snap" WD_CRONTAB_LIVE_FILE="$TMP/ct-drift" run "$BASE")
expect_contains "recaida: vuelve a avisar" "$OUT" "crontab-drift"

echo "== chequeo 10: snapshot ilegible =="
OUT=$(WD_CRONTAB_SNAPSHOT="$TMP/ct-no-existe" run "$BASE")
expect_contains "snapshot ilegible: avisa la ceguera" "$OUT" "crontab-snapshot-missing"

echo "== chequeo 10: crontab vivo ilegible no es drift =="
OUT=$(WD_CRONTAB_SNAPSHOT="$TMP/ct-snap" WD_CRONTAB_LIVE_FILE="$TMP/ct-vivo-no-existe" run "$BASE")
expect_contains "leer y fallar se avisa como fallo" "$OUT" "crontab-live-unreadable"
expect_missing "y NO se disfraza de drift"          "$OUT" "crontab-drift"

echo "== chequeo 5: cuenta eventos, no líneas del traceback =="
cat > "$TMP/journal-un-evento.log" <<'EOF'
Aug 05 worker: {"level": "ERROR", "msg": "Heartbeat failed", "exception": "Traceback (most recent call last)"}
Aug 05 worker: Traceback (most recent call last):
Aug 05 worker: Traceback (most recent call last):
EOF
OUT=$(WD_JOURNAL_FILE="$TMP/journal-un-evento.log" run "$BASE")
expect_missing "un evento con traceback no cruza el umbral" "$OUT" "journal-err"

cat > "$TMP/journal-tres-eventos.log" <<'EOF'
Aug 05 worker: {"level": "ERROR", "msg": "fallo uno"}
Aug 05 worker: {"level": "CRITICAL", "msg": "fallo dos"}
Aug 05 worker: {"level": "ERROR", "msg": "fallo tres"}
EOF
OUT=$(WD_JOURNAL_FILE="$TMP/journal-tres-eventos.log" run "$BASE")
expect_contains "tres eventos estructurados sí alertan" "$OUT" "3 errores del worker"
expect_contains "la firma identifica el chequeo"        "$OUT" "journal-err"

cat > "$TMP/journal-cookie-scope.log" <<'EOF'
Aug 12 worker: {"level": "ERROR", "msg": "worker_mint_failed slot=0 attempts=1 failure_type=ValueError failure_code=none"}
Aug 12 worker: Traceback (most recent call last):
Aug 12 worker: ValueError: ambiguous_cookie_scope
Aug 12 worker: {"level": "ERROR", "msg": "Fallo al inicializar el pool (intento 2/3)"}
Aug 12 worker: {"level": "ERROR", "msg": "No se pudo inicializar el pool tras 3 reintentos"}
EOF
OUT=$(WD_JOURNAL_FILE="$TMP/journal-cookie-scope.log" run "$BASE")
expect_contains "cookie scope se atribuye a regresión local" "$OUT" \
  "Regresión local confirmada al normalizar cookies"
expect_contains "cookie scope prohíbe rotar IPs" "$OUT" \
  "No rotar IPs ni atribuirlo a F5"
expect_contains "la firma identifica cookie scope local" "$OUT" \
  "cookie-scope-local"

echo "== chequeo 11: el backup como artefacto =="
OUT=$(WD_BACKUP_DIR="$TMP/backups-vacios" run "$BASE")
expect_contains "sin ningún tar: alerta" "$OUT" "backup-missing"

mkdir -p "$TMP/backups-viejos"
head -c 2048 /dev/zero > "$TMP/backups-viejos/estrado-20260101-000000.tar.gz"
touch -d '-30 hours' "$TMP/backups-viejos/estrado-20260101-000000.tar.gz"
OUT=$(WD_BACKUP_DIR="$TMP/backups-viejos" run "$BASE")
expect_contains "tar de 30h: alerta por viejo" "$OUT" "backup-stale"

mkdir -p "$TMP/backups-flacos"
head -c 100 /dev/zero > "$TMP/backups-flacos/estrado-20990101-000000.tar.gz"
OUT=$(WD_BACKUP_DIR="$TMP/backups-flacos" run "$BASE")
expect_contains "tar de 100 bytes: alerta por vacío" "$OUT" "backup-empty"

OUT=$(run "$BASE")
expect_missing "tar fresco y con peso: silencio" "$OUT" "backup-"

# --- Firma del cooldown en los chequeos keyed --------------------------------
echo "== firma del cooldown: una causa nueva dentro de la ventana NO se pierde =="
# El tag de los chequeos keyed lleva el hash del conjunto ACTUAL de claves. Con un
# tag fijo ("suspended" a secas), la causa B suspendida 20 min después de la causa A
# produce la MISMA firma que la alerta de A, el cooldown se la come, y como
# `nuevas_causas` ya la marcó como vista, la alerta de B no sale NUNCA.
# El Supabase falso es el http.server del harness: python ignora el query string,
# así que /sb/rest/v1/cases contesta a cualquier filtro (suspended y track-err ven
# las mismas causas — acá no molesta, y permite testear los dos tags de una).
mkdir -p "$TMP/www/sb/rest/v1"
printf 'SUPABASE_URL=http://127.0.0.1:%s/sb\nSUPABASE_SERVICE_KEY=fake-para-el-test\n' "$PORT" > "$TMP/sb.env"
printf '[{"id":"aaaa-1111","case_number":"C-111-2026"}]\n' > "$TMP/www/sb/rest/v1/cases"
WDS_SIG=$(mktemp -d "$TMP/wds-sig-XXXXXX")
OUT=$(WDS="$WDS_SIG" WD_ENV="$TMP/sb.env" run "$BASE")
expect_contains "la primera causa avisa"              "$OUT" "C-111-2026"
expect_contains "el tag de suspended lleva el hash"   "$OUT" "suspended:"
expect_contains "el de track-err tambien"             "$OUT" "track-err:"
printf '[{"id":"aaaa-1111","case_number":"C-111-2026"},{"id":"bbbb-2222","case_number":"C-222-2026"}]\n' > "$TMP/www/sb/rest/v1/cases"
OUT=$(WDS="$WDS_SIG" WD_ENV="$TMP/sb.env" run "$BASE")
expect_contains "la segunda, DENTRO del cooldown, tambien avisa" "$OUT" "C-222-2026"

echo "== firma del cooldown: lo que persiste ya avisado no re-spamea =="
# La otra mitad: la condición keyed que persiste (deduplicada) tiene que seguir
# ENTRANDO a la firma. Si sale, cualquier anomalía que se re-agrega cada corrida
# (en este entorno falso: count-fail y el heartbeat) cambia la firma y el mismo
# estado se reenvía a los 15 min en vez de a las 3h.
OUT=$(WDS="$WDS_SIG" WD_ENV="$TMP/sb.env" run "$BASE")
expect_missing "mismo estado, dentro del cooldown: silencio total" "$OUT" "ANOMALIES:"

echo "== firma del cooldown: pool-metric-missing persistente tampoco re-spamea =="
WDS_SIG2=$(mktemp -d "$TMP/wds-sig2-XXXXXX")
OUT=$(WDS="$WDS_SIG2" WD_ENV="$TMP/sb.env" run "$BASE" "http://127.0.0.1:$PORT/viejo.json")
expect_contains "primera corrida: el chequeo ciego avisa" "$OUT" "pool-metric-missing"
OUT=$(WDS="$WDS_SIG2" WD_ENV="$TMP/sb.env" run "$BASE" "http://127.0.0.1:$PORT/viejo.json")
expect_missing "persiste: silencio total" "$OUT" "ANOMALIES:"

echo "== chequeo 12: el bind de uvicorn no puede volver a internet =="
# El fixture sano ya se usa en TODAS las corridas de arriba, así que el silencio
# en el caso bueno está probado por construcción; igual se afirma explícito.
OUT=$(run "$BASE")
expect_missing "127.0.0.1:8000 no alerta" "$OUT" "api-bind-expuesto"

sed 's/127\.0\.0\.1:8000/0.0.0.0:8000/' "$TMP/ss-sano" > "$TMP/ss-expuesto"
OUT=$(WD_SS_OUTPUT_FILE="$TMP/ss-expuesto" run "$BASE")
expect_contains "0.0.0.0:8000 alerta"        "$OUT" "api-bind-expuesto"
expect_contains "y dice qué bind encontró"   "$OUT" "0.0.0.0:8000"

# El v6 pelado es el que se olvida: el unit puede estar en 127.0.0.1 y una regla
# vieja dejar el `[::]` escuchando. Tiene que alertar igual.
sed 's/127\.0\.0\.1:8000/[::]:8000/' "$TMP/ss-sano" > "$TMP/ss-v6"
OUT=$(WD_SS_OUTPUT_FILE="$TMP/ss-v6" run "$BASE")
expect_contains "[::]:8000 tambien alerta" "$OUT" "api-bind-expuesto"

# ::1 es loopback: no alerta. Si esto fallara, el chequeo estaría gritando por
# una configuración correcta, que es la forma más rápida de que lo ignoren.
sed 's/127\.0\.0\.1:8000/[::1]:8000/' "$TMP/ss-sano" > "$TMP/ss-v6-loopback"
OUT=$(WD_SS_OUTPUT_FILE="$TMP/ss-v6-loopback" run "$BASE")
expect_missing "[::1]:8000 es loopback, no alerta" "$OUT" "api-bind-expuesto"

echo "== chequeo 12: nadie en el 8000 es cosa del chequeo 9, no de este =="
grep -v ':8000' "$TMP/ss-sano" > "$TMP/ss-sin-api"
OUT=$(WD_SS_OUTPUT_FILE="$TMP/ss-sin-api" run "$BASE")
expect_missing "API caída: este chequeo calla" "$OUT" "api-bind-expuesto"

echo "== chequeo 12: leer y fallar no es lo mismo que no encontrar nada =="
# Sin esta distinción un `ss` ausente se disfraza de "no hay nada expuesto" y el
# chequeo pasa de medir a mentir. Mismo principio que el crontab ilegible.
OUT=$(WD_SS_OUTPUT_FILE="$TMP/no-existe-este-archivo" run "$BASE")
expect_contains "avisa que quedó ciego" "$OUT" "api-bind-ilegible"
expect_missing  "y no dice que está sano" "$OUT" "api-bind-expuesto"

echo
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
