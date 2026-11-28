# Arquitectura de datos: 2 RDS + DynamoDB (Revisión 2)

> 26 de noviembre de 2026 · Optativa I · Proyecto C · Equipo 3
> Responde al cambio de la rúbrica: **"AWS RDS (Base Transaccional Principal)"** pasó a **"AWS 2 RDS"**.

## 1. Las tres bases y para qué sirve cada una

| Base | Recurso en AWS | Rol | Contenido | Quién escribe |
| --- | --- | --- | --- | --- |
| **RDS 1 · transaccional** | `db-billing-postgres` · base `billing` · esquema `facturacion` | Fuente de verdad (OLTP) | 21 tablas, 22 SP, 21 vistas: catálogo, clientes, facturas, pagos, impuestos, contabilidad, usuarios | La app, sólo con `CALL facturacion.sp_*` |
| **RDS 2 · analítica fiscal** | `db-billing-analitica` · base `billing_analitica` · esquema `analitica` | Reportes y fotografías (OLAP ligero) | 13 tablas, 9 SP, 10 vistas: hechos, agregados por día y mes, KPI de clientes, fotografías de antigüedad, bitácora del ETL | Sus propios SP, que leen RDS 1 con `postgres_fdw` |
| **DynamoDB** | `facturacion-eventos` (On-Demand, 2 GSI) | Bitácora inmutable | Un evento por operación, incluidas las sincronizaciones de RDS 2 | La app (`PutItem` con `attribute_not_exists`) |

Las dos instancias son **db.t3.micro, 20 GiB gp2, PostgreSQL 18.3, sin Multi-AZ**, cifradas, con protección contra borrado y respaldo de 1 día (límites del Learner Lab). `scripts/aws/rds_sesion.sh detener` apaga las dos al terminar.

## 2. Diagrama de arquitectura (C4 nivel 2: contenedores)

```mermaid
flowchart LR
    U["Usuarios<br/>Gerente · Facturista · Cajero · Auxiliar"] -->|HTTPS| V["Vercel<br/>rewrite → API Gateway"]
    V --> APIGW["API Gateway HTTP API<br/>dpi1zefvk7 · stage $default<br/>throttling 50 req/s, ráfaga 100"]
    APIGW --> L["Lambda facturacion-app<br/>Python 3.12 · 256 MB · 30 s · LabRole<br/>Flask: frontend Jinja + API REST · JWT · RBAC"]
    subgraph VPC["VPC vpc-08c8747b2dfc49016"]
        L
        R1[("RDS 1 · db-billing-postgres<br/>billing.facturacion<br/>usuario app: app_facturacion")]
        R2[("RDS 2 · db-billing-analitica<br/>billing_analitica.analitica<br/>usuario app: app_analitica")]
        EP["VPC endpoint (Gateway)<br/>DynamoDB · sin costo"]
    end
    L -->|"CALL sp_* / SELECT vw_*<br/>TLS verify-full"| R1
    L -->|"CALL sp_sincronizar_todo...<br/>TLS verify-full"| R2
    R2 -->|"postgres_fdw · TLS<br/>rol analitica_lector (sólo lectura)<br/>esquema exportacion"| R1
    L --> EP --> D[("DynamoDB facturacion-eventos<br/>On-Demand · GSI por_usuario, por_tipo")]
```

### Security groups (sin `0.0.0.0/0`)

| Security group | Entrada permitida |
| --- | --- |
| `secg-db-facturacion` (RDS 1) | 5432 desde `secg-lambda-facturacion`, desde `secg-db-analitica` (postgres_fdw) y desde las IP `/32` del equipo |
| `secg-db-analitica` (RDS 2) | 5432 desde `secg-lambda-facturacion` y desde la IP `/32` del equipo |
| `secg-lambda-facturacion` | Ninguna (sólo salida) |

## 3. Cómo se interconectan los datos

```mermaid
sequenceDiagram
    actor G as Gerente
    participant L as Lambda (Flask)
    participant R2 as RDS 2 · analitica
    participant R1 as RDS 1 · facturacion
    participant D as DynamoDB
    G->>L: POST /api/analitica/sincronizar (JWT rol Gerente)
    L->>R2: CALL sp_sincronizar_todo(id_usuario)
    Note over R2: pg_try_advisory_xact_lock (RN-37)
    R2->>R1: SELECT exportacion.ex_* (postgres_fdw, REPEATABLE READ)
    R1-->>R2: clientes, servicios, facturas, renglones, pagos, tarifas, cierres
    Note over R2: upsert de hechos → ventas_diarias → cobranza_mensual<br/>→ kpi_clientes → fotografía de antigüedad<br/>todo o nada (RN-36)
    R2-->>L: id_sincronizacion + resumen
    L->>D: PutItem ANALITICA_SINCRONIZADA (SINCRONIZACION#id)
    L-->>G: 200 resumen
```

**Llaves compartidas.** RDS 2 conserva los identificadores de RDS 1 (`id_factura`, `id_cliente`, `id_servicio`, `id_pago`) y dentro de RDS 2 hay llaves foráneas reales. El evento de DynamoDB usa `SINCRONIZACION#<id>`, que es la llave de `analitica.sincronizaciones`, y su `id_usuario` es el de `facturacion.usuarios`. Así se puede seguir un dato de una base a otra.

**Conciliación.** `GET /api/analitica/conciliacion` (SP `sp_conciliar`) compara en vivo el número de facturas, el total y lo pagado en las dos bases y responde `cuadra: true/false`.

**Por qué IP privada.** Desde otra instancia RDS, el endpoint público de RDS 1 resuelve a su IP pública, y las reglas que referencian security groups sólo aplican al tráfico privado. `scripts/configurar_analitica.py` consulta la IP privada de RDS 1 con `inet_server_addr()` en cada ejecución y actualiza el servidor foráneo. No hay IP escrita en el código; si AWS la cambia, se vuelve a correr el script.

## 4. Modelo entidad-relación de RDS 2

```mermaid
erDiagram
    dim_cliente ||--o{ hechos_factura : "factura a"
    dim_cliente ||--o| kpi_clientes : "resume"
    dim_cliente ||--o{ snapshot_antiguedad_detalle : "aparece en"
    dim_servicio ||--o{ hechos_detalle : "se vende en"
    dim_servicio ||--o{ hechos_tarifa : "cambia de precio"
    hechos_factura ||--o{ hechos_detalle : "tiene"
    hechos_factura ||--o{ hechos_pago : "recibe"
    snapshots_antiguedad ||--|{ snapshot_antiguedad_detalle : "contiene"

    dim_cliente {
        int id_cliente PK "= RDS 1"
        varchar cliente
        boolean activo
    }
    dim_servicio {
        int id_servicio PK "= RDS 1"
        varchar codigo_servicio UK
        varchar categoria
        decimal precio_base
    }
    hechos_factura {
        int id_factura PK "= RDS 1"
        varchar folio UK
        int id_cliente FK
        varchar estado
        date fecha_emision
        decimal total
        decimal pagado
        decimal saldo "columna generada"
    }
    hechos_detalle {
        int id_detalle PK
        int id_factura FK
        int id_servicio FK
        int cantidad
        decimal subtotal
    }
    hechos_pago {
        int id_pago PK
        int id_factura FK
        varchar metodo
        date fecha_pago
        decimal monto
        varchar estado
    }
    hechos_tarifa {
        int id_auditoria PK
        int id_servicio FK
        decimal precio_anterior
        decimal precio_nuevo
        timestamp fecha_cambio
    }
    cierres_fiscales_hist {
        int id_cierre PK
        varchar tipo
        date periodo_inicio
        decimal total_facturado
        decimal total_cobrado
    }
    ventas_diarias {
        date fecha PK
        varchar categoria PK
        int facturas
        decimal venta_neta
    }
    cobranza_mensual {
        date periodo PK
        varchar metodo PK
        int pagos
        decimal cobrado
    }
    kpi_clientes {
        int id_cliente PK, FK
        decimal facturado
        decimal saldo
        char segmento "A, B o C"
    }
    snapshots_antiguedad {
        int id_snapshot PK
        date fecha_corte UK
        decimal saldo_total
    }
    snapshot_antiguedad_detalle {
        int id_snapshot PK, FK
        int id_cliente PK, FK
        decimal por_vencer
        decimal mas_de_90
        decimal saldo_total
    }
    sincronizaciones {
        int id_sincronizacion PK
        varchar estado
        jsonb resumen
        timestamptz iniciado_en
    }
```

Índices: `hechos_factura(id_cliente)`, `(fecha_emision)` parcial para EMITIDA/PAGADA, `(fecha_vencimiento)` parcial para EMITIDA; `hechos_detalle(id_factura)`, `(id_servicio)`; `hechos_pago(id_factura)`, `(fecha_pago)` parcial para APLICADO; `hechos_tarifa(id_servicio, fecha_cambio)`; `snapshot_antiguedad_detalle(id_cliente)`; `sincronizaciones(iniciado_en DESC)`.

Restricciones: `saldo` es columna generada (no se puede desalinear del total y lo pagado); una factura emitida exige fecha (`ck_hf_emitida_con_fecha`); cada fila de una fotografía suma exactamente sus rangos (`ck_sad_suma`).

## 5. Procedimientos de RDS 2

| SP | Qué hace | Regla |
| --- | --- | --- |
| SA-01 `sp_sincronizar_dimensiones` | Upsert de clientes (sin RFC ni contacto) y servicios | — |
| SA-02 `sp_sincronizar_hechos` | Upsert incremental e idempotente de facturas, renglones y pagos; inserta tarifas y cierres | — |
| SA-03 `sp_calcular_ventas_diarias` | Agregado por día de emisión y categoría (rango opcional) | — |
| SA-04 `sp_calcular_cobranza_mensual` | Pagos aplicados por mes y método | — |
| SA-05 `sp_calcular_kpi_clientes` | Facturado, cobrado, saldo, ticket, días de cobro y segmento ABC (Pareto 80/95) | — |
| SA-06 `sp_generar_snapshot_antiguedad` | Fotografía de antigüedad de saldos a una fecha de corte | RN-34 |
| SA-07 `sp_depurar_snapshots` | Rotación e historización de fotografías | RN-35 |
| SA-08 `sp_sincronizar_todo` | Orquesta SA-01 a SA-06 en una subtransacción y registra el resultado | RN-36, RN-37 |
| SA-09 `sp_conciliar` | Compara RDS 1 y RDS 2 en vivo | — |

Con los 22 de RDS 1, el sistema tiene **31 procedimientos almacenados**. Todos los de RDS 2 son `SECURITY DEFINER` con `search_path` fijo; la app entra como `app_analitica`, que sólo ejecuta SA-06 a SA-09 y lee `vw_*`.

## 6. Seguridad de la interconexión

- `analitica_lector` (en RDS 1) sólo tiene `CONNECT`, `USAGE` en `exportacion` y `SELECT` en sus 7 vistas, con `default_transaction_read_only`. No ve el esquema `facturacion`, ni usuarios, ni hashes.
- Las vistas de `exportacion` no exponen RFC, correo, teléfono, dirección ni referencias bancarias.
- La contraseña de `analitica_lector` la genera `configurar_analitica.py` (32 bytes aleatorios) y nunca se imprime: a RDS 1 se envía como verificador **SCRAM-SHA-256** calculado en el cliente, y en RDS 2 sólo existe dentro del `USER MAPPING` del dueño.
- `app_analitica` no tiene user mapping: no puede consultar RDS 1 por su cuenta.
- La conexión `postgres_fdw` usa TLS (`sslmode=require`, RDS 1 tiene `rds.force_ssl`).

## 7. Pruebas

| Conjunto | Resultado |
| --- | --- |
| `database/04_pruebas.sql` (RDS 1) | 71 OK → `database/resultado_pruebas.txt` |
| `database/analitica/05_pruebas.sql` (RDS 2) | 13 OK → `database/analitica/resultado_pruebas.txt` |
| `pytest tests` (app contra ambas RDS) | 78 OK (9 de analítica y 8 de régimen fiscal y borradores) |

## 8. Despliegue y reconfiguración

1. **Infraestructura** (CloudShell): `bash scripts/aws/crear_rds_analitica.sh <IP>/32`.
2. **Base, interconexión y pruebas** (en tu computadora, con `.env`): `python scripts/configurar_analitica.py`.
3. **Lambda**: variables `ANALITICA_PGHOST`, `ANALITICA_PGPORT`, `ANALITICA_PGDATABASE`, `ANALITICA_PGUSER=app_analitica` y `ANALITICA_PGPASSWORD` (de `build/variables_lambda_analitica.txt`), y el paquete de `python scripts/empaquetar_lambda.py`.
4. **Al terminar la sesión**: `bash scripts/aws/rds_sesion.sh detener`.

## 9. Cumplimiento de la rúbrica nueva (Proyecto C)

| Requisito | Estado | Evidencia |
| --- | --- | --- |
| 100 servicios y 50 características | ✅ | 100 × 50 = 5,000 valores (`database/06_completar_caracteristicas.sql`) |
| **AWS 2 RDS** | ✅ | `db-billing-postgres` (transaccional) + `db-billing-analitica` (analítica), interconectadas |
| Mínimo 8 tablas relacionales con las nombradas | ✅ | 21 en RDS 1 (+13 en RDS 2) |
| DynamoDB: auditoría o eventos inmutables | ✅ | `facturacion-eventos`, On-Demand, 2 GSI, en uso |
| Mínimo 10 SP en RDS con los 10 propósitos | ✅ | 22 en RDS 1 (los 10 propósitos) + 9 en RDS 2 |
| RDS db.t3.micro ≤ 20 GB, apagado fuera de horario | ✅ | Ambas db.t3.micro 20 GiB gp2; `scripts/aws/rds_sesion.sh` |
| Lambda 128–256 MB, LabRole, sin roles con `*` | ✅ | 256 MB, `LabRole` |
| Variables de entorno en vez de IP fijas | ✅ | Endpoints en variables; IP privada de RDS 1 resuelta al configurar |
| Automatización con scripts | ✅ | `scripts/cargar_bd.*`, `configurar_analitica.py`, `empaquetar_lambda.py`, `scripts/aws/*.sh` |
| JWT, RBAC, SQL injection, XSS, hashing | ✅ | Ver README, sección Seguridad; pruebas en `tests/` |
| Sin credenciales en el código | ✅ | `.env` y variables de Lambda; `.gitignore` cubre `.env`, `build/`, `certs/` |
| `/docs`: ER, arquitectura, OpenAPI | ✅ | Este documento, `REPORTE_AVANCE.md`, `openapi.yaml` (43 operaciones) |

## 10. Revisión con el profesor (puntos atendidos)

- **IVA e ISR por régimen fiscal (RN-38).** Catálogo `regimenes_fiscales` en RDS 1; cada cliente tiene su régimen; `sp_recalcular_totales` toma qué retener del régimen (o de la excepción pactada en `condiciones_cliente`) y la tasa de `impuestos_historico` (la propia del régimen si existe, p. ej. ISR RESICO 1.25 %, si no la general).
- **Borradores de un día (RN-39).** `sp_depurar_borradores` borra los borradores con más de 24 h sin emitir; la app lo llama al crear cada borrador y el Gerente puede lanzarlo. La sincronización (SA-02) también los quita de RDS 2.
- **Decimales en DynamoDB.** Los importes viajan como texto o `Decimal`, nunca como `float`, así que DynamoDB no los redondea.
