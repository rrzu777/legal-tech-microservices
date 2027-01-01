# Operación

Todo corre en `ssh legaltech-vps`, checkout en `/opt/legal-tech-microservices`. El host es compartido con otros proyectos: no tocar sus servicios ni sus vhosts. Hora del sistema: `Europe/Berlin`.

## Qué corre

| Unidad | Qué es |
|---|---|
| `estrado-pjud.service` | API en `127.0.0.1:8000`, bajo Xvfb |
| `estrado-pjud-worker.service` | worker |
| `caddy` | TLS: `estrado.juristrack.cl` y los vhosts del asistente |
| `legaltech-monitor.timer`, `legaltech-resource-tracker.timer` | recursos del host, cada 5 min |
| crontab de root | tareas de la app y scripts de `/opt/estrado-cron/` |
| `juristrack-*` | jobs de la app (ver `docs/operacion.md` del repo `legal-tech`) |

```bash
systemctl status estrado-pjud estrado-pjud-worker caddy
curl -s http://127.0.0.1:8000/api/v1/health
curl -s https://estrado.juristrack.cl/api/v1/health
journalctl -u estrado-pjud-worker --since today
sudo python3 ops/worker-maintenance.py status      # open o hold
```

El worker escribe en la salida estándar: `journalctl -p err` aparece vacío aunque haya errores; filtrar por texto.

## Desplegar

```bash
ssh legaltech-vps /opt/legal-tech-microservices/ops/deploy.sh
```

- Solo entre las **20:00 y las 03:59 de Santiago**, incluso si no hay nada nuevo.
- Exige el árbol limpio; avanza a `origin/main` solo con fast-forward.
- Drena el worker (espera a que termine lo que tiene; no lo mata).
- Comprueba que no cambiaron los 17 archivos del contrato del worker. Si cambió alguno, aborta. Ver "Contrato del worker".
- `DEPLOY_KEEP_WORKER_STOPPED=1` despliega solo la API (no salta la comprobación del contrato).
- Instala dependencias si cambiaron, verifica Chromium, corre pytest en el VPS, reinicia, comprueba salud y vuelve atrás si falla.
- **No instala** unidades de systemd, Caddyfile ni crontab.

> **Un despliegue abortado deja el worker en `hold`**: no reclama más causas y no se libera solo. El watchdog avisa cuando pasa de una hora, solo en horario hábil.

### Liberar un `hold`

Se nota porque el journal deja de mostrar reclamos y solo queda el latido. Diagnosticar primero. Con el estado instalado ya correcto:

```bash
sudo python3 ops/worker-maintenance.py status      # estado, UUID, identidad
sudo python3 ops/worker-maintenance.py finish --operation-id <UUID> --identity '<identidad>'
```

Si fue una operación de recursos: `sudo ops/resource-guards.sh finish --operation-id <UUID>`. El código de salida `3` significa que la admisión puede haber quedado abierta: revisar con `status` y no repetir la operación. No editar ni borrar los archivos de `/var/lib/worker-maintenance`. `stop` o `SIGTERM` no son una forma segura de drenar.

## Contrato del worker

`ops/deploy.sh` no despliega cambios en los archivos de `wm_contract_paths` (`ops/worker-maintenance.sh`), y no hay un procedimiento implementado para instalar un contrato nuevo. `ops/bootstrap-worker-handoff.py` solo sirve para cambios de `ops/`. Comprobar antes de abrir un PR; si sale alguna línea, el cambio no se puede desplegar así:

```bash
for p in $(sed -n '/wm_contract_paths=(/,/)/p' ops/worker-maintenance.sh | grep -oE '(worker|app)/[a-z_/]+\.py'); do
  git diff --quiet origin/main -- "estrado-pjud-service/$p" || echo "DIFIERE: $p"
done
```

A menudo se puede resolver en un módulo que está fuera del contrato y que el worker ya llama.

## Provisionar

`ops/provision.sh` instala unidades, Caddy, vigilancia y verifica el `.env` contra `ops/env.inventory` (solo nombres). Opciones: `PROV_SKIP_CADDY=1`, `PROV_ENABLE_PJUD_WORKER=1`.

> **Antes de correrlo, comparar el Caddyfile.** El vivo tiene rutas `/ops/publish-release` del publicador del asistente que `ops/caddy/Caddyfile` no incluye: instalar el del repo las borra. Correr con `PROV_SKIP_CADDY=1` hasta igualarlos.
>
> ```bash
> diff <(ssh legaltech-vps cat /etc/caddy/Caddyfile) ops/caddy/Caddyfile
> ```

`ops/env.inventory` no lista todas las variables que el código admite; comparar con `.env.example`. El `.env` es `0640 root:estrado`: la API y el worker lo leen.

## TLS y red

- `estrado.juristrack.cl` apunta directo al VPS (Cloudflare en modo "DNS only"); certificado de Let's Encrypt por el puerto 80. No hay emisor de respaldo.
- Si falla TLS tras cambiar el DNS, `systemctl restart caddy` reinicia la espera entre intentos.
- El 8000 escucha solo en localhost. El watchdog lo vigila.
- Cambiar solo Caddy: `sudo bash ops/caddy/install.sh ops/caddy/Caddyfile /etc/caddy/Caddyfile /usr/bin/caddy /usr/bin/systemctl` (con la advertencia de arriba).

## Cron

```bash
./ops/cron/deploy-cron.sh          # instala scripts y logrotate; NO el crontab
```

`ops/cron/crontab.snapshot` es un espejo del crontab de root. Para instalarlo:

```bash
scp ops/cron/crontab.snapshot legaltech-vps:/tmp/crontab.nuevo
ssh legaltech-vps 'crontab -l > /root/crontab.backup-$(date +%Y%m%d-%H%M%S) && crontab /tmp/crontab.nuevo && crontab -l | diff /tmp/crontab.nuevo - && echo OK'
```

Tras editar a mano en el VPS: `ssh legaltech-vps 'crontab -l' > ops/cron/crontab.snapshot`.

`/etc/estrado-cron.env` (root, 0600) tiene `APP_URL` y `CRON_SECRET`. Un `401` en `/var/log/estrado-cron.log` es que el secreto no coincide con Vercel.

## Vigilancia

- `estrado-watchdog.sh`, cada 15 min: servicios, disco y RAM, causas con error o atrasadas, latido del worker, worker activo que no trabaja (en horario hábil: 15 min sin estar `running`, 2 h sin una corrida exitosa habiendo causas vencidas, o un `hold` de más de 1 h; repite cada 3 h), errores en el journal, log de crons, salud de la API, drift del crontab, respaldo fresco y bind en localhost. `DRY_RUN=1` para probar sin alertar. Sus tests necesitan Linux.
- `estrado-digest.sh`, diario: resumen.
- `legaltech-monitor`: recursos; solo registra en el journal, **no envía avisos fuera del VPS**.
- Las alertas de Telegram de la API y el worker no salen si faltan `TELEGRAM_BOT_TOKEN` y `TELEGRAM_CHAT_ID`.
- **No hay monitor externo**: si cae el host, nadie avisa.

## Respaldos

`estrado-backup.sh` (diario) guarda en `/root/estrado-backups`, 7 copias: `.env`, cookies, `/etc/estrado-cron.env`, logrotate y crontab. Sin copia externa a propósito, porque contiene secretos. Si se pierde el VPS, los secretos se vuelven a obtener en cada panel y se reconstruye con `provision.sh` y `deploy-cron.sh`.

## Aislamiento de recursos y swap

`ops/resource-guards.sh` es el orquestador (root, 20:00–03:59, 8 GiB de disco y 6 GiB de RAM libres):

```bash
sudo ./ops/resource-guards.sh preflight --expected-sha "$(git rev-parse HEAD)"
sudo ./ops/resource-guards.sh apply     --expected-sha "$(git rev-parse HEAD)"
sudo ./ops/resource-guards.sh postflight
sudo ./ops/resource-guards.sh rollback  --backup-dir <ruta que imprimió apply>
```

Los respaldos quedan en `/var/backups/legaltech-resource-guards/`. Fuera de horario solo existe `apply-adopted --allow-daytime-maintenance`, con el bootstrap detenido y autorización expresa.

Swap: `sudo ./ops/swap/configure-swap.sh preflight|apply|verify|rollback`. Si se aplicó con el orquestador, deshacer con el `rollback` del orquestador. No usar `swapoff` ni editar sus archivos a mano.

## Si algo falla

| Síntoma | Qué revisar |
|---|---|
| El worker no sincroniza | `StatusText` (abajo), horario, `worker-maintenance.py status`, pausa del proxy, cortacircuitos en el journal |
| `503` en la API | pool de sesiones y proxy (`/api/v1/health`) |
| `browser_unavailable` | falta el Chromium de la versión instalada de Playwright (abajo) |
| Pausa `telemetry_unavailable` | no se puede registrar consumo; no reactivar sin arreglarlo |
| Saldo o presupuesto del proxy agotado | panel del proveedor y `/ops/pjud` en la app |
| Crons con `401` | `CRON_SECRET` |

**Que el worker figure `active` no prueba que trabaje.** Si no logra abrir sesiones con el PJUD queda vivo, con latido y sin reclamar causas. Su estado real es el texto que publica, que tiene que decir `running`:

```bash
systemctl show estrado-pjud-worker -p StatusText -p ActiveEnterTimestamp
```

Reparar Chromium (la caché es de root; no borra versiones anteriores):

```bash
sudo sh -c 'umask 022; PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright PLAYWRIGHT_SKIP_BROWSER_GC=1 \
  /opt/legal-tech-microservices/estrado-pjud-service/.venv/bin/python -m playwright install chromium'
```

### Pausar el proxy

Fila de IPRoyal en `pjud_proxy_control`: estados `enabled`, `paused`, `billing_exhausted`, `budget_exhausted`. Se actualiza subiendo `revision` en uno. No está verificado con generación estricta activa. No reactivar una pausa automática sin conocer la causa.

No forzar sincronizaciones, sesiones ni reintentos para "probar": cuestan tráfico y pueden provocar bloqueo. Dejar que actúe el ciclo normal. `PJUD_IMPORT_TRIAL_ONCE` y `PJUD_OFF_HOURS_VALIDATION_ONCE` son de un solo uso y no se dejan en un servicio que se reinicia solo.

## Tests de operación

```bash
bash ops/tests/test-deploy.sh
bash ops/tests/test-provision.sh
bash ops/tests/test-resource-units.sh
bash ops/tests/test-resource-guards.sh
bash ops/swap/tests/test-configure-swap.sh
PYTHONPATH=. estrado-pjud-service/.venv/bin/pytest -q ops/monitoring/tests
```

Hay un laboratorio systemd en máquina virtual para macOS (`python3 ops/tests/native/run_hvf.py --base-image <imagen>`). No prueba capacidad real del VPS.

## Pendientes

- Monitor externo para `https://juristrack.cl` y `https://estrado.juristrack.cl/api/v1/health`.
- Rotar las credenciales expuestas en investigaciones anteriores, incluido el token antiguo de Telegram del monitor.
- Confirmar que se quitaron las reglas de firewall del puerto 8000.
- Igualar el Caddyfile del repo con el vivo.
