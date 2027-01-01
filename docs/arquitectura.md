# Arquitectura

```mermaid
flowchart LR
  A[App en Vercel] -->|HTTPS + Bearer| C[Caddy] --> API[API 127.0.0.1:8000]
  W[Worker] --> DB[(Supabase)]
  API --> DB
  API --> X[Pool de sesiones]
  W --> X
  X -->|proxy residencial| P[PJUD]
```

## API

Todo bajo `/api/v1`, con `Authorization: Bearer <API_KEY>` salvo la salud:

| Ruta | Para |
|---|---|
| `health` | estado y métricas agregadas |
| `search`, `search/penal-books`, `detail` | consulta pública de causas |
| `familia/resolve-private`, `familia/sync`, `my-causes/resolve-private` | consulta autenticada |

El contrato está en `estrado-pjud-service/openapi.json` (se genera con `estrado-pjud-service/scripts/export_openapi.py`). La documentación interactiva está cerrada salvo `ENABLE_API_DOCS=true`. `app/routes/catalogs.py` existe, pero no está montado en `app/main.py`.

## El anti-bot del PJUD

El PJUD está detrás de un desafío F5. HTTP simple no basta: hay que abrir una sesión con un navegador real (`app/minter.py`) y reutilizarla.

Reglas que no se pueden romper:

- **Cookie, IP y token van juntos.** Una sesión se usa por la misma salida de proxy con la que nació.
- Chromium corre **con interfaz** (bajo Xvfb) y sin la marca de automatización. Headless no pasa.
- El User-Agent se lee del propio navegador.
- Una sesión se valida por cómo responde, no por el nombre de sus cookies.
- Se guarda el alcance completo de cada cookie; en disco queda el identificador del proxy, no su URL con contraseña.
- Las cookies de una sesión con login nunca se comparten.
- Sin sesión utilizable, la petición falla (`503`). **Nunca se sale directo desde la IP del servidor**: está bloqueada. Quitar el proxy no es una forma de volver atrás.

## Proxy y costo

Proxy residencial de un solo proveedor: más sesiones simultáneas no reducen errores. El consumo se estima por operación, tiene presupuesto (`OJV_PROXY_GB_BUDGET`) y alerta (`OJV_PROXY_GB_ALERT_PCT`). Si no se puede registrar el consumo, el sistema se pausa en vez de gastar a ciegas. El control compartido está en la tabla `pjud_proxy_control`.

## Worker

- Reclama causas con la función `claim_pjud_sync_cases` (definida en las migraciones del repo de la app) y libera las reservas al terminar.
- Procesa de lunes a viernes, 08:00–18:00 de Santiago. Las importaciones que pide una persona se atienden también fuera de horario.
- Intervalos por prioridad, esperas tras fallo y suspensión: `worker/engine.py`.
- Cortacircuitos (`worker/backoff.py`): pausa ante fallos seguidos o bloqueo; queda abierto si se agota el saldo o el control de costo lo exige.

## Fallos

`app/failure_kind.py` separa: infraestructura propia, PJUD (`5xx`, `401`, `403`, `429`) y causa. Solo los de causa cuentan contra la causa. La app usa sus propias etiquetas; no asumir que las dos tablas son iguales.

## Mis Causas y Familia

- Solo Clave Poder Judicial. La Clave Única se descartó por riesgo legal.
- La contraseña no vive aquí: se pide a la app para un trabajo reservado y se revalida antes y después de cada petición.
- El detalle privado (Civil y Apelaciones) se lee en la misma sesión del listado. Tiempos límite escalonados: 60 s por petición, 160 s la ruta, 165 s quien la llama y 180 s el job.
- Una respuesta incompleta o ambigua no se publica.
- Familia está apagada (`ENABLE_PJUD_PRIVATE_FAMILIA`) y su parser no se ha validado con datos reales.

## Runtime

La API puede exigir una generación (`PJUD_RUNTIME_GENERATION`), fija durante la vida del proceso, para que versiones distintas no escriban a la vez. No se copia desde la base.

## Datos que nunca salen

Contraseñas, cookies, tokens, URL de proxy con credenciales, HTML judicial, carátulas y datos de personas no se registran en logs, métricas ni alertas.
