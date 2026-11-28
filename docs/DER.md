# Diagramas entidad-relación (DER) · Sistema de Facturación y Servicios

> Equipo 3 · Optativa I · Proyecto C · actualizado en la revisión 2 (28 nov 2026)
> GitHub dibuja los diagramas Mermaid al abrir este archivo. Otros diagramas:
> arquitectura de AWS en [`ARQUITECTURA_2RDS.md`](ARQUITECTURA_2RDS.md) · API en [`openapi.yaml`](openapi.yaml).

| Base | Dónde | Tablas | Script DDL |
| --- | --- | --- | --- |
| RDS 1 · transaccional | `db-billing-postgres` · `billing.facturacion` | 21 | `database/01_esquema.sql` |
| RDS 2 · analítica | `db-billing-analitica` · `billing_analitica.analitica` | 13 | `database/analitica/01_esquema.sql` |
| DynamoDB · bitácora | `facturacion-eventos` | 1 (+2 GSI) | `database/dynamodb/eventos_auditoria.json` |

Las tres se ligan por los mismos identificadores: RDS 2 conserva `id_factura`, `id_cliente`, `id_servicio` e `id_pago` de RDS 1, y cada evento de DynamoDB guarda la entidad (`FACTURA#7`, `SINCRONIZACION#23`) y el `id_usuario` de RDS 1.

## 1. RDS 1 · transaccional (21 tablas)

Las tablas 1 a 10 son las del modelo original del equipo; 11 a 20 son la extensión para la rúbrica; 21 (`regimenes_fiscales`) y los campos `clientes.clave_regimen`, `facturas.fecha_creacion` e `impuestos_historico.clave_regimen` son de la revisión 2.

```mermaid
erDiagram
    categorias_servicio ||--o{ servicios : agrupa
    servicios ||--o{ servicio_caracteristicas : "tiene"
    caracteristicas ||--o{ servicio_caracteristicas : "describe"
    servicios ||--o{ detalle_factura : "se vende en"
    facturas ||--o{ detalle_factura : contiene
    clientes ||--o{ facturas : recibe
    empleados ||--o{ facturas : elabora
    facturas ||--o{ pagos : "se liquida con"
    metodos_pago ||--o{ pagos : "se usa en"
    roles ||--o{ usuarios : asigna
    empleados ||--o| usuarios : "accede con"
    clientes ||--o| condiciones_cliente : pacta
    facturas ||--o{ factura_impuestos : desglosa
    impuestos_historico ||--o{ factura_impuestos : "aporta la tasa"
    empleados ||--o{ impuestos_historico : registra
    servicios ||--o{ auditoria_tarifas : "cambia de precio"
    empleados ||--o{ auditoria_tarifas : autoriza
    facturas ||--o{ movimientos_contables : genera
    pagos ||--o{ movimientos_contables : genera
    empleados ||--o{ movimientos_contables : registra
    empleados ||--o{ cierres_fiscales : cierra
    facturas ||--o| comprobantes : "se timbra como"
    regimenes_fiscales ||--o{ clientes : "régimen de"
    regimenes_fiscales ||--o{ impuestos_historico : "tasa propia de"

    categorias_servicio {
        serial id_categoria PK
        varchar nombre_categoria UK
        varchar descripcion
        boolean estado
    }
    servicios {
        serial id_servicio PK
        int id_categoria FK
        varchar codigo_servicio UK
        varchar nombre_servicio
        varchar descripcion
        decimal precio_base "mayor que 0"
        varchar unidad_medida "Servicio, Hora, Mes, Año, Evento"
        boolean estado
        timestamp fecha_creacion
    }
    caracteristicas {
        serial id_caracteristica PK
        varchar nombre_caracteristica UK
        varchar tipo_dato "TEXTO, ENTERO, DECIMAL, BOOLEANO, FECHA"
        varchar unidad
        varchar descripcion
    }
    servicio_caracteristicas {
        serial id_servicio_caracteristica PK
        int id_servicio FK
        int id_caracteristica FK
        varchar valor
    }
    empleados {
        serial id_empleado PK
        varchar nombre
        varchar puesto "Gerente, Facturista, Cajero, Auxiliar"
        varchar correo UK
        boolean estado
    }
    clientes {
        serial id_cliente PK
        varchar nombre
        varchar apellido "nulo en personas morales"
        varchar identificacion_fiscal UK "RFC"
        varchar correo
        varchar telefono
        varchar direccion
        boolean estado
        char clave_regimen FK "régimen fiscal SAT (RN-38)"
    }
    metodos_pago {
        serial id_metodo_pago PK
        varchar nombre_metodo UK
        varchar descripcion
        boolean estado
    }
    facturas {
        serial id_factura PK
        int id_cliente FK
        int id_empleado FK
        varchar folio UK "F-000001"
        timestamp fecha_emision
        timestamp fecha_vencimiento
        decimal subtotal
        decimal impuestos "IVA trasladado"
        decimal total "subtotal + IVA - retenciones"
        varchar estado "BORRADOR, EMITIDA, PAGADA, CANCELADA"
        timestamp fecha_creacion "borrador vence a las 24 h (RN-39)"
    }
    detalle_factura {
        serial id_detalle PK
        int id_factura FK
        int id_servicio FK
        int cantidad "mayor que 0"
        decimal precio_unitario "precio histórico"
        decimal descuento
        decimal subtotal
    }
    pagos {
        serial id_pago PK
        int id_factura FK
        int id_metodo_pago FK
        timestamp fecha_pago
        decimal monto "mayor que 0"
        varchar referencia
        varchar estado "APLICADO, CANCELADO"
    }
    roles {
        serial id_rol PK
        varchar nombre_rol UK
        varchar descripcion
    }
    usuarios {
        serial id_usuario PK
        int id_empleado FK "UK"
        int id_rol FK
        varchar nombre_usuario UK
        varchar contrasena_hash "bcrypt o Argon2id"
        boolean estado
        int intentos_fallidos
        timestamp bloqueado_hasta
        timestamp ultimo_acceso
    }
    impuestos_historico {
        serial id_impuesto PK
        varchar clave "IVA, ISR"
        varchar tipo "TRASLADO, RETENCION"
        decimal tasa
        date vigente_desde
        date vigente_hasta "NULL = vigente"
        int id_empleado FK
        char clave_regimen FK "NULL = tasa general"
    }
    factura_impuestos {
        int id_factura PK, FK
        int id_impuesto PK, FK
        decimal base
        decimal importe
    }
    condiciones_cliente {
        int id_cliente PK, FK
        decimal descuento_pct "0 a 50"
        boolean retiene_isr "NULL = según régimen"
        boolean retiene_iva "NULL = según régimen"
        varchar notas
    }
    descuentos_volumen {
        serial id_descuento PK
        int cantidad_minima UK
        decimal descuento_pct
        boolean estado
    }
    auditoria_tarifas {
        serial id_auditoria PK
        int id_servicio FK
        decimal precio_anterior
        decimal precio_nuevo
        int id_empleado FK "NULL si fue fuera del SP"
        varchar usuario_bd
        timestamp fecha_cambio
    }
    movimientos_contables {
        serial id_movimiento PK
        int id_factura FK
        int id_pago FK
        varchar evento "EMISION, COBRO, CANCELACION_*"
        varchar cuenta
        decimal cargo
        decimal abono
        int id_empleado FK
        timestamp fecha
    }
    cierres_fiscales {
        serial id_cierre PK
        varchar tipo "DIARIO, MENSUAL"
        date periodo_inicio
        date periodo_fin
        int facturas_emitidas
        decimal total_facturado
        decimal total_cobrado
        int id_empleado FK
    }
    comprobantes {
        int id_factura PK, FK
        varchar version_cfdi "4.0"
        jsonb contenido
        varchar estado "PENDIENTE_TIMBRADO, TIMBRADO, CANCELADO"
        uuid uuid_fiscal UK
    }

    regimenes_fiscales {
        char clave_regimen PK "601, 603, 612, 626..."
        varchar descripcion UK
        varchar persona "FISICA, MORAL, AMBAS"
        boolean retiene_isr
        boolean retiene_iva
        boolean estado
    }
```

## 2. RDS 2 · analítica fiscal (13 tablas)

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

## 3. DynamoDB · `facturacion-eventos`

| Elemento | Atributo | Ejemplo |
| --- | --- | --- |
| Llave de partición (PK) | `entidad` (S) | `FACTURA#7`, `USUARIO#2`, `SINCRONIZACION#23` |
| Llave de ordenamiento (SK) | `fecha_evento` (S) | `2026-11-28T07:21:05.123+00:00#a1b2c3d4` |
| GSI `por_usuario` | `id_usuario` + `fecha_evento` | qué hizo un usuario y cuándo |
| GSI `por_tipo` | `tipo` + `fecha_evento` | todos los `LOGIN_FALLIDO` de un día |
| Atributos | `tipo`, `id_usuario`, `rol`, `ip`, `detalle` (mapa) | los importes van como texto o Decimal, nunca float |

Modo On-Demand; los eventos sólo se agregan (`attribute_not_exists`), nunca se modifican.
