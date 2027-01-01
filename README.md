# legal-tech-microservices

Microservicios de [JurisTrack](https://juristrack.cl). Hoy hay uno: `estrado-pjud-service`, que consulta la Oficina Judicial Virtual del Poder Judicial (PJUD). Corre en un VPS y tiene dos procesos:

- **API** (FastAPI): búsquedas y detalle que pide la app.
- **Worker**: sincroniza las causas monitoreadas y escribe en Supabase.

La aplicación, la base y sus migraciones viven en el repo `legal-tech`.

## Carpetas

```text
estrado-pjud-service/app/      API, navegador, sesiones, parsers
estrado-pjud-service/worker/   sincronización programada e importaciones
estrado-pjud-service/tests/
ops/                           despliegue, systemd, Caddy, cron, vigilancia
```

## Correrlo en local

Requiere Python 3.12 o posterior.

```bash
cd estrado-pjud-service
python3 -m venv .venv
.venv/bin/pip install -r requirements.txt pytest pytest-asyncio respx
cp .env.example .env            # completar; nunca commitear
.venv/bin/uvicorn app.main:app --port 8000
.venv/bin/python -m worker      # aparte; usa la base configurada
.venv/bin/pytest -q
```

Las dependencias de desarrollo están declaradas en `pyproject.toml`. No apuntar un worker local a la base de producción: reclama causas reales.

## Documentación

| Documento | Para qué |
|---|---|
| [docs/arquitectura.md](docs/arquitectura.md) | Cómo consulta el PJUD y por qué así |
| [docs/operacion.md](docs/operacion.md) | Desplegar, mantener el VPS y qué hacer si algo falla |

El código manda sobre los documentos. No se crean planes ni bitácoras en `docs/`; el historial está en git.
