#!/bin/bash
# Harness hermético del digest: sustituye los límites externos, pero ejecuta el
# script real y valida el prompt que Luna recibiría.
set -uo pipefail

DIGEST="${1:-$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)/estrado-digest.sh}"
TMP=$(mktemp -d)
PASS=0; FAIL=0
trap 'rm -rf "$TMP"' EXIT

expect_contains() {
  if printf '%s' "$2" | grep -qF -- "$3"; then
    echo "  ok   $1"; PASS=$((PASS+1))
  else
    echo "  FAIL $1 — esperaba encontrar: $3"; FAIL=$((FAIL+1))
  fi
}

expect_missing() {
  if printf '%s' "$2" | grep -qF -- "$3"; then
    echo "  FAIL $1 — no esperaba: $3"; FAIL=$((FAIL+1))
  else
    echo "  ok   $1"; PASS=$((PASS+1))
  fi
}

mkdir -p "$TMP/bin"
mkdir -p "$TMP/home/.hermes"
printf 'TELEGRAM_ALLOWED_USERS=123\n' > "$TMP/home/.hermes/.env"
printf 'SUPABASE_URL=http://example.invalid\nSUPABASE_SERVICE_KEY=fake-test-key\n' > "$TMP/digest.env"

cat > "$TMP/bin/curl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${DIGEST_CURL_ARGV_CAPTURE:?}"
if [[ " $* " == *" -I "* ]]; then
  case "$*" in
    *'law_firms?'*|*'users?'*|*'case_movements?'*|*'product_events?'*) count=0 ;;
    *'cases?select=id&created_at='*) count=0 ;;
    *'cases?select=id&tracking_status='*) count=0 ;;
    # Con archivadas el conteo sube: el digest sólo debe mirar causas vigentes.
    *'cases?select=id&last_sync_status=eq.error&archived_at=is.null'*) count=4 ;;
    *'cases?select=id&last_sync_status=eq.error'*) count=5 ;;
    *'cases?select=id&sync_blocked_until='*'&archived_at=is.null'*) count=3 ;;
    *'cases?select=id&sync_blocked_until='*) count=6 ;;
    *'case_sync_runs?select=id&created_at='*'&status=eq.success'*) count=9 ;;
    *'case_sync_runs?select=id&created_at='*'&status=eq.error'*) count=2 ;;
    *'case_sync_runs?select=id&created_at='*'&status=eq.blocked'*) count=1 ;;
    *'case_sync_runs?select=id&created_at='*) count=12 ;;
    *'cases?select=id'*) count=0 ;;
    *) count=0 ;;
  esac
  if [ "${DIGEST_FAKE_PARTIAL:-0}" = 1 ] && [[ "$*" == *'law_firms?'* ]]; then
    printf 'HTTP/1.1 200 OK\r\n\r\n'
  elif [ "${DIGEST_FAKE_POSTGREST_RANGES:-0}" = 1 ]; then
    if [ "$count" -eq 0 ]; then
      printf 'HTTP/1.1 200 OK\r\nContent-Range: */0\r\n\r\n'
    else
      printf 'HTTP/1.1 200 OK\r\nContent-Range: 0-%s/%s\r\n\r\n' "$((count - 1))" "$count"
    fi
  elif [ -n "${DIGEST_FAKE_CONTENT_RANGE:-}" ]; then
    if [ "${DIGEST_FAKE_NO_OWS:-0}" = 1 ]; then
      printf 'HTTP/1.1 200 OK\r\nContent-Range:%s\r\n\r\n' "$DIGEST_FAKE_CONTENT_RANGE"
    else
      printf 'HTTP/1.1 200 OK\r\nContent-Range: %s\r\n\r\n' "$DIGEST_FAKE_CONTENT_RANGE"
    fi
  elif [ "${DIGEST_FAKE_MISSING_RANGE:-0}" != 1 ]; then
    if [ "$count" -eq 0 ]; then
      printf 'HTTP/1.1 200 OK\r\nContent-Range: */0\r\n\r\n'
    else
      printf 'HTTP/1.1 200 OK\r\nContent-Range: 0-0/%s\r\n\r\n' "$count"
    fi
  else
    printf 'HTTP/1.1 200 OK\r\n\r\n'
  fi
else
  if [[ " $* " == *'sync_worker_heartbeats?'* ]]; then
    printf '%s' "${DIGEST_HEARTBEAT_BODY:-[]}"
    [[ " $* " == *' -w '* ]] && printf '\n%s' "${DIGEST_HEARTBEAT_STATUS:-200}"
  else
    printf '[]'
  fi
fi
EOF
cat > "$TMP/bin/sudo" <<'EOF'
#!/bin/bash
# Preserve the test PATH instead of entering the host user's login environment.
if [ "$1" = '-u' ] && [ "$3" = 'bash' ] && [ "$4" = '-lc' ]; then
  exec bash -c "$5"
fi
exit 1
EOF
cat > "$TMP/bin/hermes" <<'EOF'
#!/bin/bash
if [ "$1" = '-z' ]; then
  printf '%s' "$2" > "$DIGEST_PROMPT_CAPTURE"
  [ "${DIGEST_HERMES_EMPTY:-0}" = 1 ] || printf 'digest simulado'
else
  cat > "$DIGEST_SEND_CAPTURE"
fi
EOF
cat > "$TMP/bin/timeout" <<'EOF'
#!/bin/bash
shift
exec "$@"
EOF
chmod +x "$TMP/bin/curl" "$TMP/bin/sudo" "$TMP/bin/hermes" "$TMP/bin/timeout"

run() {
  : > "$TMP/prompt"
  : > "$TMP/send"
  : > "$TMP/curl-argv"
  PATH="$TMP/bin:$PATH" HOME="$TMP/home" DIGEST_ENV="$TMP/digest.env" \
    DIGEST_SINCE=2026-08-09T12:00:00 DIGEST_NOW=2026-08-10T12:00:00 \
    DIGEST_DATE_UTC=2026-08-10 DIGEST_PROMPT_CAPTURE="$TMP/prompt" \
    DIGEST_CURL_ARGV_CAPTURE="$TMP/curl-argv" \
    DIGEST_SEND_CAPTURE="$TMP/send" bash "$DIGEST"
}

echo '== digest: semántica de corridas y estado actual =='
run
PROMPT=$(<"$TMP/prompt")
expect_contains 'separa las corridas por estado' "$PROMPT" \
  'Corridas últimas 24h: 12 total | 9 success | 2 error | 1 blocked'
expect_contains 'separa errores actuales de las corridas' "$PROMPT" \
  'Causas con último sync actualmente en error: 4'
expect_contains 'separa bloqueos actuales de las corridas' "$PROMPT" \
  'Causas bloqueadas actualmente: 3'
expect_contains 'explica que ventana y estado actual difieren' "$PROMPT" \
  'Las corridas de 24h y el estado actual de causas son métricas distintas.'
expect_contains 'resume disponibilidad sin confundir cero con desconocido' "$PROMPT" \
  'Disponibilidad de métricas agregadas: 14/14 lecturas disponibles'
ARGV_CAPTURE=$(<"$TMP/curl-argv")
expect_missing 'la service key no aparece en argv de curl' "$ARGV_CAPTURE" 'fake-test-key'
expect_contains 'los errores actuales excluyen causas archivadas' "$ARGV_CAPTURE" \
  'cases?select=id&last_sync_status=eq.error&archived_at=is.null'
expect_contains 'los bloqueos actuales excluyen causas archivadas' "$ARGV_CAPTURE" \
  'cases?select=id&sync_blocked_until=gte.2026-08-10T12:00:00&archived_at=is.null'
expect_contains 'el prompt aclara que no cuenta archivadas' "$PROMPT" \
  '(sin contar archivadas)'

echo '== digest: rangos exactos reales de PostgREST =='
DIGEST_FAKE_POSTGREST_RANGES=1 run
PROMPT=$(<"$TMP/prompt")
expect_contains 'acepta rangos start-end/total y wildcard cero' "$PROMPT" \
  'Disponibilidad de métricas agregadas: 14/14 lecturas disponibles'
expect_contains 'conserva el total de corridas' "$PROMPT" \
  'Corridas últimas 24h: 12 total | 9 success | 2 error | 1 blocked'
DIGEST_FAKE_POSTGREST_RANGES=0

echo '== digest: variantes válidas y relaciones inválidas =='
DIGEST_FAKE_CONTENT_RANGE='0-78/79' DIGEST_FAKE_NO_OWS=1 run
PROMPT=$(<"$TMP/prompt")
expect_contains 'acepta muestra productiva sin OWS' "$PROMPT" \
  'Disponibilidad de métricas agregadas: 14/14 lecturas disponibles'
DIGEST_FAKE_NO_OWS=0
DIGEST_FAKE_CONTENT_RANGE='0-32/33' run
PROMPT=$(<"$TMP/prompt")
expect_contains 'acepta segunda muestra productiva' "$PROMPT" \
  'Disponibilidad de métricas agregadas: 14/14 lecturas disponibles'
for invalid_range in '9-1/10' '0-78/10' '0-0/0'; do
  DIGEST_FAKE_CONTENT_RANGE="$invalid_range" run
  PROMPT=$(<"$TMP/prompt")
  expect_contains "rechaza relación inválida $invalid_range" "$PROMPT" \
    'Disponibilidad de métricas agregadas: 0/14 lecturas disponibles'
done

echo '== digest: Content-Range ausente no equivale a cero =='
DIGEST_FAKE_MISSING_RANGE=1 run
PROMPT=$(<"$TMP/prompt")
expect_contains 'muestra datos desconocidos como sin datos' "$PROMPT" 'sin datos'
expect_contains 'todos los conteos ausentes se expresan como 0/14' "$PROMPT" \
  'Disponibilidad de métricas agregadas: 0/14 lecturas disponibles'
expect_missing 'no inventa una corrida total cero' "$PROMPT" 'Corridas últimas 24h: 0 total'
expect_contains 'prohíbe traducir desconocido a cero' "$PROMPT" \
  '"sin datos" significa desconocido, no cero.'

echo '== digest: disponibilidad parcial de conteos =='
DIGEST_FAKE_PARTIAL=1 run
PROMPT=$(<"$TMP/prompt")
expect_contains 'un conteo ausente deja 13/14' "$PROMPT" \
  'Disponibilidad de métricas agregadas: 13/14 lecturas disponibles'

echo '== digest: Content-Range inválido no se extrae parcialmente =='
DIGEST_FAKE_MISSING_RANGE=0 DIGEST_FAKE_CONTENT_RANGE='*/12' run
PROMPT=$(<"$TMP/prompt")
expect_contains 'wildcard se mantiene como sin datos' "$PROMPT" 'sin datos'
expect_missing 'wildcard no se convierte en doce' "$PROMPT" 'Corridas últimas 24h: 12 total'
DIGEST_FAKE_CONTENT_RANGE='malformed/99' run
PROMPT=$(<"$TMP/prompt")
expect_contains 'header corrupto se mantiene como sin datos' "$PROMPT" 'sin datos'
expect_missing 'header corrupto no se convierte en noventa y nueve' "$PROMPT" 'Corridas últimas 24h: 99 total'

echo '== digest: heartbeat normalizado no reenvía respuestas PostgREST =='
DIGEST_HEARTBEAT_BODY='[{"worker_id":"worker-1","status":"running","last_heartbeat_at":"2026-08-10T11:59:00-04:00","cases_synced_today":7,"errors_today":1,"pool_size":3}]' run
PROMPT=$(<"$TMP/prompt")
expect_contains 'heartbeat válido se resume con campos seguros' "$PROMPT" \
  'Worker heartbeat (más reciente): estado running | última señal 2026-08-10T11:59:00-04:00 | causas hoy 7 | errores hoy 1 | pool 3'
expect_missing 'heartbeat válido no expone worker_id' "$PROMPT" 'worker-1'

assert_heartbeat_is_safe() { # <nombre> <body> <status> <sentinel>
  local prompt sent
  DIGEST_HEARTBEAT_BODY="$2" DIGEST_HEARTBEAT_STATUS="$3" DIGEST_HERMES_EMPTY=1 run
  prompt=$(<"$TMP/prompt")
  sent=$(<"$TMP/send")
  expect_contains "$1 muestra sin datos" "$prompt" 'Worker heartbeat (más reciente): sin datos'
  expect_missing "$1 no llega a Luna" "$prompt" "$4"
  expect_missing "$1 no llega al fallback Telegram" "$sent" "$4"
}

assert_heartbeat_is_safe '401' \
  '{"message":"401 unauthorized https://secret.invalid","hint":"no filtrar"}' 401 'https://secret.invalid'
assert_heartbeat_is_safe '500' \
  '{"message":"500 upstream sentinel"}' 500 'upstream sentinel'
assert_heartbeat_is_safe 'JSON malformado' \
  '[{"worker_id":"worker-1"' 200 'worker-1'
assert_heartbeat_is_safe 'error con hint' \
  '{"code":"PGRST","hint":"raw hint sentinel"}' 200 'raw hint sentinel'
assert_heartbeat_is_safe 'campo allowlisted con sentinel' \
  '[{"worker_id":"worker-1","status":"https://secret.invalid/status","last_heartbeat_at":"2026-08-10T11:59:00-04:00","cases_synced_today":7,"errors_today":1,"pool_size":3}]' 200 'https://secret.invalid/status'

echo
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
