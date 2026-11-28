# Sistema de Facturación y Servicios — Equipo 3

Optativa I · Bases de Datos en la Nube · Proyecto C · AWS Academy Learner Lab

**Integrantes:** Dana Bahena Díaz, Isaac Leonardo López Flores, Renata Lizbeth Ortiz Chávez, Daniel Rosales Alanis

- **Parte 1 · Base de datos** — Isaac Leonardo López Flores (20243ds017@utez.edu.mx): `database/*.sql`, `database/resultado_pruebas.txt`, `scripts/cargar_bd.*`, `scripts/cambiar_contrasenas_demo.py`

Aplicación web en **Flask (Python)** sobre **dos instancias de Amazon RDS for PostgreSQL** y **DynamoDB**. La aplicación incluye el frontend con plantillas Jinja y una API REST con JWT. Las reglas de negocio (RN-01 a RN-39) viven en procedimientos almacenados: la aplicación escribe sólo con `CALL facturacion.sp_*` / `CALL analitica.sp_*` y lee de vistas `vw_*`.

| Base | Instancia | Para qué |
| --- | --- | --- |
| **RDS 1 · transaccional** | `db-billing-postgres` · `billing.facturacion` | Fuente de verdad: catálogo, clientes, facturas, pagos, impuestos, contabilidad, usuarios |
| **RDS 2 · analítica fiscal** | `db-billing-analitica` · `billing_analitica.analitica` | Hechos, ventas diarias y mensuales, cobranza, KPI de clientes (ABC), fotografías de antigüedad. Lee RDS 1 con `postgres_fdw` |
| **DynamoDB** | `facturacion-eventos` | Bitácora inmutable de cada operación, incluidas las sincronizaciones de RDS 2 |

Diagramas, modelo ER de RDS 2 e interconexión: [`docs/ARQUITECTURA_2RDS.md`](docs/ARQUITECTURA_2RDS.md).

| Elemento | Cantidad |
| --- | --- |
| Instancias RDS | 2 (db.t3.micro, 20 GiB gp2, PostgreSQL 18.3) |
| Tablas | RDS 1: 21 (10 del modelo ER del equipo + 11 de extensión) · RDS 2: 13 |
| Procedimientos almacenados | 31 (22 en RDS 1 + 9 en RDS 2) |
| Funciones · vistas · triggers | 12 · 32 (22 + 10) · 1 |
| Regímenes fiscales (catálogo SAT) | 9, con retenciones por régimen (RN-38) |
| Servicios · características · valores | 100 · 50 · 5,000 (cada servicio con las 50) |
| Pruebas de las bases | 84 (71 en `database/04_pruebas.sql` + 13 en `database/analitica/05_pruebas.sql`) |
| Pruebas de la aplicación (`tests/`, pytest) | 78 |
| API (`docs/openapi.yaml`) | 38 rutas · 43 operaciones |

## Estructura del repositorio

| Ruta | Contenido |
| --- | --- |
| `database/01_esquema.sql` | DDL: esquema `facturacion`, tablas, restricciones e índices |
| `database/02_procedimientos.sql` | Procedimientos almacenados, funciones, trigger y vistas |
| `database/03_datos.sql` | DML: catálogos (100 servicios, 50 características), usuarios de demostración y escenarios |
| `database/04_pruebas.sql` | Verificación de mínimos y de cada regla de negocio |
| `database/06_completar_caracteristicas.sql` | Completa las 50 características en cada uno de los 100 servicios |
| `database/07_exportacion_analitica.sql` | RDS 1: esquema `exportacion` (vistas sin datos personales) y rol de sólo lectura `analitica_lector` |
| `database/analitica/` | RDS 2: `01_esquema.sql` (DDL), `02_procedimientos.sql` (9 SP y vistas), `03_conexion.sql` (postgres_fdw), `04_usuario_aplicacion.sql`, `05_pruebas.sql` |
| `database/dynamodb/` | Esquema JSON de la tabla de eventos de DynamoDB, sus índices y patrones de acceso |
| `src/app/` | Aplicación Flask: `api.py` (REST), `web.py` (páginas), `operaciones.py` (casos de uso), `db.py`, `seguridad.py`, `auditoria.py` |
| `src/app/templates/`, `src/app/static/` | Frontend: plantillas Jinja, CSS y JavaScript |
| `src/wsgi.py` · `src/lambda_handler.py` | Entrada local o en servidor · entrada para AWS Lambda |
| `tests/` | Pruebas de la API y del frontend (pytest) |
| `scripts/cargar_bd.ps1` · `scripts/cargar_bd.sh` | Despliegue automatizado de RDS 1 (Windows · macOS/Linux) |
| `scripts/configurar_analitica.py` | Despliegue de RDS 2, interconexión con RDS 1, primera sincronización y pruebas |
| `scripts/aws/` | `desplegar_todo.py` (todo el sistema en una cuenta nueva del Learner Lab) · CloudShell: `crear_rds_analitica.sh` y `rds_sesion.sh` (encender/apagar ambas RDS) |
| `docs/` | Arquitectura 2 RDS, reporte de avance con diagramas, `openapi.yaml`, guía de despliegue, rúbrica y el prototipo estático original |

### Cambios por la primera revisión con el profesor

| Lo que pidió | Cómo quedó |
| --- | --- |
| Que cada servicio tenga sus 50 características | Los 100 servicios tienen las 50 en RDS (5,000 valores; `06_completar_caracteristicas.sql`) |
| "Calcular IVA e ISR dependiendo de los catálogos; cada régimen tiene un cálculo distinto" | Catálogo `regimenes_fiscales` (601, 603, 605, 606, 612, 616, 621, 622, 626), régimen en cada cliente y tasas por régimen en `impuestos_historico`. Ejemplo: RESICO (626) retiene ISR 1.25 % e IVA 2/3; `condiciones_cliente` sólo guarda excepciones pactadas. El CFDI usa el régimen real del receptor (RN-38) |
| "Los borradores se pueden borrar después de un día" | `facturas.fecha_creacion` y `sp_depurar_borradores`: corre sola al crear cada borrador y el Gerente la puede lanzar; los folios borrados quedan en DynamoDB y salen también de RDS 2 (RN-39) |
| Historial de precios: "no es necesario" | Se conserva `auditoria_tarifas` porque cubre el propósito 10 de la rúbrica |

Una base ya cargada se actualiza con `database/08_regimen_y_borradores.sql` → `02_procedimientos.sql` → `05_usuario_aplicacion.sql`.

### Los 10 propósitos de procedimientos de la rúbrica

| # | Propósito | Implementación |
| --- | --- | --- |
| 1 | Folios atómicos | `sp_crear_factura` con `pg_advisory_xact_lock` |
| 2 | Subtotal, IVA y retenciones | `sp_recalcular_totales` + `impuestos_historico` + `factura_impuestos`, con tasas según `regimenes_fiscales` (RN-38) |
| 3 | Descuentos por cliente o volumen | `fn_descuento_automatico`, `sp_agregar_detalle`, `sp_aplicar_descuentos` |
| 4 | Cancelación y reversión contable | `sp_cancelar_factura`, `sp_cancelar_pago` → `sp_contabilizar` (póliza inversa) |
| 5 | Cierre fiscal diario o mensual | `sp_cierre_fiscal` → `cierres_fiscales` |
| 6 | Validación de estados de pago | `sp_registrar_pago`, `sp_cancelar_pago` (RN-19 a RN-23) |
| 7 | Antigüedad de saldos | `fn_antiguedad_saldos(fecha_corte)` y `vw_antiguedad_saldos` |
| 8 | Estructura para comprobante o timbrado | `sp_generar_comprobante` → JSON CFDI 4.0 en `comprobantes` |
| 9 | Asignación masiva de características | `sp_asignar_caracteristicas_masivo` (JSON, todo o nada) |
| 10 | Auditoría de cambios en tarifas | trigger `tg_auditar_tarifa` → `auditoria_tarifas`, `vw_auditoria_tarifas` |

## Requisitos

- **Python 3.12 o superior**.
- **Cliente de PostgreSQL 16 o superior** (`psql`, `pg_dump`) para cargar la base.
  - Windows: `winget install PostgreSQL.PostgreSQL.18`
  - macOS: `brew install libpq`
  - Ubuntu: `sudo apt install postgresql-client`
- **Acceso de red a RDS.** El security group sólo acepta IPs autorizadas (`/32`). Consulta tu IP con `curl https://checkip.amazonaws.com` y pide que la agreguen.

## Configuración

1. Descarga el certificado de AWS RDS (no se sube a git):
   ```bash
   mkdir -p certs
   curl -o certs/global-bundle.pem https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem
   ```
2. Copia `.env.example` como `.env` y llena `PGPASSWORD` y `JWT_SECRETO`. Para generar el secreto: `python -c "import secrets; print(secrets.token_urlsafe(48))"`.
   - En desarrollo local por http usa `COOKIE_SEGURA=false`.
   - `MOSTRAR_CUENTAS_DEMO=true` muestra los usuarios de demostración en el login (sólo local; nunca en Lambda).
   - `CONTRASENA_DEMO` es la contraseña de las cuentas de demostración en la base de `.env`; la usan las pruebas.
   - **`.env` nunca se sube a git.** Si el Learner Lab cambia el endpoint de RDS, sólo se actualiza `PGHOST`.
3. Instala las dependencias:
   ```bash
   python -m venv .venv
   .venv\Scripts\activate          # Windows   ·   source .venv/bin/activate  (macOS/Linux)
   pip install -r requirements.txt
   ```

## Cargar la base y correr sus pruebas

```powershell
.\scripts\cargar_bd.ps1                      # carga 01 → 02 → 03 y corre 04
.\scripts\cargar_bd.ps1 -SoloPruebas         # sólo pruebas (no modifica datos)
.\scripts\cargar_bd.ps1 -Forzar -Respaldo    # respalda con pg_dump, borra y recarga
.\scripts\cargar_bd.ps1 -EnvFile .env.local  # otra base, p. ej. un PostgreSQL local
```

```bash
scripts/cargar_bd.sh [--env .env] [--forzar] [--respaldo] [--solo-pruebas]   # macOS / Linux
```

> ⚠️ `01_esquema.sql` empieza con `DROP SCHEMA IF EXISTS facturacion CASCADE`. El script de despliegue se detiene si el esquema ya existe, salvo que se use `-Forzar`. Recargar RDS 1 también borra las vistas de `exportacion`; después corre `python scripts/configurar_analitica.py`.

Después de cargar la base en RDS (conectado como `postgres`):

```bash
psql -X -f database/06_completar_caracteristicas.sql       # sólo si la base se cargó antes de este script: las 50 características en cada servicio
psql -X -f database/08_regimen_y_borradores.sql            # sólo si la base se cargó antes de la revisión 2 (después: 02 y 05)
psql -X -f database/05_usuario_aplicacion.sql              # usuario app_facturacion con mínimo privilegio
psql -X -c "\password app_facturacion"                     # su contraseña va sólo en la Lambda
python scripts/cambiar_contrasenas_demo.py                 # contraseña nueva para las 4 cuentas de demo
```

### Base analítica (RDS 2)

1. Crea la instancia una sola vez, en AWS CloudShell: `bash scripts/aws/crear_rds_analitica.sh <tu IP>/32`.
2. En `.env` llena `ANALITICA_PGHOST` (endpoint de `db-billing-analitica`) y `ANALITICA_PGPASSWORD` (la contraseña maestra que escribiste).
3. Despliega, conecta y prueba:
   ```bash
   python scripts/configurar_analitica.py                # 07 en RDS 1 + analitica/01..05 en RDS 2 + sincronización + 12 pruebas
   python scripts/configurar_analitica.py --solo-pruebas
   python scripts/configurar_analitica.py --rotar-claves # contraseñas nuevas de analitica_lector y app_analitica
   ```
   Genera `build/variables_lambda_analitica.txt` con las variables `ANALITICA_*` para la Lambda (incluye la contraseña de `app_analitica`; `build/` está en `.gitignore`). Consérvalo: si lo borras, la siguiente ejecución genera otra contraseña y hay que actualizarla en la Lambda.
4. Si las instancias se reinician y RDS 2 ya no alcanza a RDS 1, vuelve a correr el script: actualiza la IP privada de RDS 1 en el servidor foráneo.

## Ejecutar la aplicación

```bash
flask --app src/wsgi.py run          # http://127.0.0.1:5000
```

Cuentas de demostración. En una base recién cargada la contraseña es `Demo2026!`; **en RDS se cambió** con `scripts/cambiar_contrasenas_demo.py` y no se guarda en el repositorio:

| Usuario | Rol | Puede |
| --- | --- | --- |
| `laura.mendez` | Gerente | Todo: cancelaciones, precios con variación mayor a ±30 %, impuestos, cierres y usuarios |
| `ana.torres` | Facturista | Clientes, facturas, emisión, comprobante y tarifas hasta ±30 % |
| `carlos.ruiz` | Cajero | Pagos |
| `diego.salas` | Auxiliar | Sólo consulta |

**Páginas:** Panel · Catálogo y ficha técnica · Clientes · Facturas (borrador → emisión → pagos → comprobante, con pólizas) · Reportes (antigüedad de saldos, ventas, cobranza, balanza, cierres, auditoría de tarifas) · **Analítica** (RDS 2: KPI, ventas y cobranza mensual, segmentos ABC, fotografías de antigüedad; el Gerente sincroniza y concilia) · Administración (usuarios e impuestos).

**API REST** en `/api` con `Authorization: Bearer <jwt>`. La especificación completa está en [`docs/openapi.yaml`](docs/openapi.yaml); puedes importarla en Postman o abrirla en https://editor.swagger.io.

```bash
curl -X POST http://127.0.0.1:5000/api/auth/login -H "Content-Type: application/json" \
     -d '{"usuario": "ana.torres", "contrasena": "<contraseña>"}'
curl http://127.0.0.1:5000/api/facturas -H "Authorization: Bearer <token>"
```

## Pruebas de la aplicación

```bash
pytest tests -q
```

Corren contra las bases de `.env` (RDS 1 y, si está configurada, RDS 2), dentro de transacciones que se revierten al terminar cada prueba, así que no dejan datos. Cubren:
- El flujo completo de una factura.
- Permisos por rol.
- JWT alterado, vencido o firmado con otra clave.
- Bloqueo tras 5 intentos fallidos.
- Inyección SQL, XSS, CSRF y redirección abierta.
- Escalada de rol por URL y por API, y tokens falsificados (otra clave o `alg: none`).
- Revocación: una cuenta desactivada o con otro rol pierde su sesión al instante.
- Validación de RFC, correo, teléfono y caracteres de control.
- Que cada página cargue.
- Analítica: sincronización y conciliación RDS 1 ↔ RDS 2, fotografías, reglas RN-34/35 y permisos por rol.

## Seguridad (rubro 4 de la rúbrica)

| Riesgo | Mitigación |
| --- | --- |
| Inyección SQL | Sólo parámetros enlazados (`%s`). Los nombres de SP y vistas salen de listas fijas en `db.py` |
| XSS | Jinja escapa todo lo que imprime; CSP `default-src 'self'` sin JavaScript en línea |
| CSRF | Cookie `SameSite=Strict` y token CSRF en cada formulario |
| Autenticación | JWT HS256 de 60 minutos. En la web va en una cookie `HttpOnly`; en la API, como `Bearer` |
| Contraseñas | bcrypt (costo 12) en la aplicación; la base rechaza cualquier valor que no sea un hash (RN-32); bloqueo tras 5 intentos (RN-33) |
| Control de acceso | Rol validado en cada endpoint y otra vez dentro de cada SP con `fn_empleado_puede`. El empleado sale del token, nunca de la petición |
| Sesiones | En cada petición se confirma en la base que la cuenta siga activa y con el mismo rol del token |
| Mínimo privilegio en la base | La Lambda entra como `app_facturacion` (RDS 1) y `app_analitica` (RDS 2): sólo ejecutan los SP expuestos y leen vistas (`database/05_usuario_aplicacion.sql`, `database/analitica/04_usuario_aplicacion.sql`) |
| Interconexión de bases | RDS 2 lee RDS 1 como `analitica_lector`: sólo lectura, sólo las vistas de `exportacion`, sin datos personales. Su contraseña es aleatoria, no se imprime y viaja como verificador SCRAM-SHA-256 |
| Red | Security groups sin `0.0.0.0/0`: 5432 sólo desde la Lambda, desde la otra RDS y desde IP `/32` del equipo |
| Abuso de la API | API Gateway limita a 50 peticiones/s (ráfaga de 100); el login bloquea tras 5 intentos |
| Dependencias | `pip-audit` sin vulnerabilidades conocidas (PyJWT actualizado a 2.15) |
| Validación de entradas | pydantic: tipos, longitudes, RFC, correo, teléfono; sin caracteres de control |
| Respuestas | `/api/salud` y los errores 500 no revelan la base ni el motor; el detalle va a CloudWatch |
| Secretos | Sólo en `.env` o en las variables de la función Lambda; nada en el código ni en git |
| Otras cabeceras | `X-Frame-Options: DENY`, `nosniff`, `Referrer-Policy`, `Cache-Control: no-store` y HSTS con https |
| Bitácora | Eventos inmutables en DynamoDB (`database/dynamodb/`) |

## Despliegue en AWS (arquitectura objetivo)

Vercel (rewrite) → API Gateway (HTTP API) → Lambda (Python 3.12, 256 MB, rol `LabRole`, handler `lambda_handler.handler`) → RDS 1 y RDS 2, con DynamoDB para la bitácora. Guía paso a paso en la consola: [`docs/DESPLIEGUE_AWS.md`](docs/DESPLIEGUE_AWS.md). Paquete: `python scripts/empaquetar_lambda.py`.

1. Empaqueta `src/`, las dependencias de `requirements.txt` para Linux y `certs/global-bundle.pem`.
2. Define en la función las variables de `.env.example`, con `COOKIE_SEGURA=true`, y las `ANALITICA_*` de `build/variables_lambda_analitica.txt`.

La Lambda debe poder llegar a RDS: hay que ponerla en la VPC de la instancia o abrir el security group a su salida. **Estos pasos crean recursos en AWS y requieren autorización del equipo.**

## Mudar el proyecto a otra cuenta (si se acaban los créditos)

Cada integrante tiene su propio Learner Lab. Desde la computadora de quien recibirá el proyecto:

1. Learner Lab → **Start Lab** → **AWS Details** → **AWS CLI: Show**, y pegar ese bloque en `~/.aws/credentials` (en Windows, `C:\Users\<usuario>\.aws\credentials`).
2. `python scripts/aws/desplegar_todo.py --solo-revisar` para ver qué existe, y luego `python scripts/aws/desplegar_todo.py` (unos 20 minutos). Crea la red, las 2 RDS y DynamoDB, carga y conecta las bases, y crea la Lambda y el API Gateway.
3. Cambiar la contraseña de las cuentas de demo con el comando que imprime al final, y pegar en el repo de Vercel el `vercel.json` con la URL nueva (queda en `build/cuentas/<cuenta>/RESUMEN.md`).

Si las credenciales vencen a medio camino, se copian otra vez y se vuelve a correr: retoma donde se quedó. Las contraseñas se generan al azar y sólo quedan en `build/cuentas/<cuenta>/.env` (fuera de git) y en la Lambda.

## Costos en el Learner Lab

Las dos instancias son `db.t3.micro` con 20 GiB gp2, sin Multi-AZ ni Performance Insights. **Detenlas al terminar cada sesión de trabajo** para no agotar el crédito:

```bash
bash scripts/aws/rds_sesion.sh detener     # en CloudShell; "iniciar" antes de trabajar o de la demo
```

## Documentación

- [Diagramas entidad-relación de las 3 bases (DER)](docs/DER.md)
- [Arquitectura de AWS: 2 RDS + DynamoDB y cumplimiento de la rúbrica nueva](docs/ARQUITECTURA_2RDS.md)
- [Reporte de avance y diagramas](docs/REPORTE_AVANCE.md)
- [Guía de despliegue en AWS](docs/DESPLIEGUE_AWS.md)
- [Especificación OpenAPI](docs/openapi.yaml)
- [DynamoDB: tabla de eventos](database/dynamodb/README.md)
- [Rúbrica del proyecto](docs/rubrica_proyecto_final.pdf)
- [Prototipo estático original](docs/prototipo/prototipo_facturacion.html) (referencia de diseño; la app real está en `src/`)
