-- =====================================================================
--  SISTEMA DE FACTURACIÓN DE SERVICIOS  ·  Modelo del Equipo 3
--  RDS 2 · ANALÍTICA FISCAL  (instancia db-billing-analitica,
--  base billing_analitica, esquema analitica)
--  analitica/01_esquema.sql — DDL
--
--  Arquitectura de 3 bases interconectadas:
--    RDS 1  billing            transaccional: facturas, pagos, catálogo (fuente de verdad)
--    RDS 2  billing_analitica  esta base: hechos, agregados y fotografías
--    DynamoDB facturacion-eventos  bitácora inmutable (incluye cada sincronización)
--
--  Los datos llegan de RDS 1 por postgres_fdw (esquema "origen", ver
--  03_conexion.sql) y los transforman los SP de 02_procedimientos.sql.
--  Llaves: se conservan los id de RDS 1 (id_factura, id_cliente...) para
--  poder cruzar ambas bases; dentro de esta base hay FK reales.
--
--  ⚠ Empieza con DROP SCHEMA ... CASCADE: borra la analítica (se puede
--  reconstruir completa con CALL analitica.sp_sincronizar_todo(NULL, ...)).
-- =====================================================================
DROP SCHEMA IF EXISTS analitica CASCADE;
CREATE SCHEMA analitica;
SET search_path TO analitica;

-- ---------------------------------------------------------------------
-- A1. dim_cliente  (sin RFC ni datos de contacto)
-- ---------------------------------------------------------------------
CREATE TABLE dim_cliente (
    id_cliente      INT           PRIMARY KEY,           -- = facturacion.clientes.id_cliente
    cliente         VARCHAR(201)  NOT NULL,
    activo          BOOLEAN       NOT NULL,
    sincronizado_en TIMESTAMPTZ   NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------
-- A2. dim_servicio
-- ---------------------------------------------------------------------
CREATE TABLE dim_servicio (
    id_servicio     INT            PRIMARY KEY,          -- = facturacion.servicios.id_servicio
    codigo_servicio VARCHAR(20)    NOT NULL UNIQUE,
    nombre_servicio VARCHAR(150)   NOT NULL,
    categoria       VARCHAR(100)   NOT NULL,
    precio_base     DECIMAL(10,2)  NOT NULL CHECK (precio_base > 0),
    activo          BOOLEAN        NOT NULL,
    sincronizado_en TIMESTAMPTZ    NOT NULL DEFAULT now()
);
CREATE INDEX ix_dim_servicio_categoria ON dim_servicio(categoria);

-- ---------------------------------------------------------------------
-- A3. hechos_factura
-- ---------------------------------------------------------------------
CREATE TABLE hechos_factura (
    id_factura        INT            PRIMARY KEY,        -- = facturacion.facturas.id_factura
    folio             VARCHAR(30)    NOT NULL UNIQUE,
    id_cliente        INT            NOT NULL REFERENCES dim_cliente(id_cliente),
    estado            VARCHAR(20)    NOT NULL CHECK (estado IN ('BORRADOR','EMITIDA','PAGADA','CANCELADA')),
    fecha_emision     DATE,
    fecha_vencimiento DATE,
    subtotal          DECIMAL(12,2)  NOT NULL CHECK (subtotal >= 0),
    iva               DECIMAL(12,2)  NOT NULL CHECK (iva >= 0),
    retenciones       DECIMAL(12,2)  NOT NULL CHECK (retenciones >= 0),
    total             DECIMAL(12,2)  NOT NULL CHECK (total >= 0),
    pagado            DECIMAL(12,2)  NOT NULL CHECK (pagado >= 0),
    saldo             DECIMAL(12,2)  GENERATED ALWAYS AS
                      (CASE WHEN estado IN ('EMITIDA','PAGADA') THEN total - pagado ELSE 0 END) STORED,
    sincronizado_en   TIMESTAMPTZ    NOT NULL DEFAULT now(),
    CONSTRAINT ck_hf_emitida_con_fecha CHECK (estado = 'BORRADOR' OR fecha_emision IS NOT NULL)
);
CREATE INDEX ix_hf_cliente ON hechos_factura(id_cliente);
CREATE INDEX ix_hf_emision ON hechos_factura(fecha_emision) WHERE estado IN ('EMITIDA','PAGADA');
CREATE INDEX ix_hf_vencimiento ON hechos_factura(fecha_vencimiento) WHERE estado = 'EMITIDA';

-- ---------------------------------------------------------------------
-- A4. hechos_detalle
-- ---------------------------------------------------------------------
CREATE TABLE hechos_detalle (
    id_detalle      INT            PRIMARY KEY,          -- = facturacion.detalle_factura.id_detalle
    id_factura      INT            NOT NULL REFERENCES hechos_factura(id_factura) ON DELETE CASCADE,
    id_servicio     INT            NOT NULL REFERENCES dim_servicio(id_servicio),
    cantidad        INT            NOT NULL CHECK (cantidad > 0),
    precio_unitario DECIMAL(10,2)  NOT NULL CHECK (precio_unitario > 0),
    descuento       DECIMAL(10,2)  NOT NULL CHECK (descuento >= 0),
    subtotal        DECIMAL(12,2)  NOT NULL
);
CREATE INDEX ix_hd_factura  ON hechos_detalle(id_factura);
CREATE INDEX ix_hd_servicio ON hechos_detalle(id_servicio);

-- ---------------------------------------------------------------------
-- A5. hechos_pago
-- ---------------------------------------------------------------------
CREATE TABLE hechos_pago (
    id_pago     INT            PRIMARY KEY,              -- = facturacion.pagos.id_pago
    id_factura  INT            NOT NULL REFERENCES hechos_factura(id_factura),
    metodo      VARCHAR(50)    NOT NULL,
    fecha_pago  DATE           NOT NULL,
    monto       DECIMAL(12,2)  NOT NULL CHECK (monto > 0),
    estado      VARCHAR(20)    NOT NULL CHECK (estado IN ('APLICADO','CANCELADO'))
);
CREATE INDEX ix_hp_factura ON hechos_pago(id_factura);
CREATE INDEX ix_hp_fecha   ON hechos_pago(fecha_pago) WHERE estado = 'APLICADO';

-- ---------------------------------------------------------------------
-- A6. hechos_tarifa  (copia de la auditoría de tarifas de RDS 1)
-- ---------------------------------------------------------------------
CREATE TABLE hechos_tarifa (
    id_auditoria    INT            PRIMARY KEY,          -- = facturacion.auditoria_tarifas.id_auditoria
    id_servicio     INT            NOT NULL REFERENCES dim_servicio(id_servicio),
    precio_anterior DECIMAL(10,2)  NOT NULL,
    precio_nuevo    DECIMAL(10,2)  NOT NULL,
    fecha_cambio    TIMESTAMP      NOT NULL
);
CREATE INDEX ix_ht_servicio ON hechos_tarifa(id_servicio, fecha_cambio);

-- ---------------------------------------------------------------------
-- A7. cierres_fiscales_hist  (copia inmutable de los cierres de RDS 1)
-- ---------------------------------------------------------------------
CREATE TABLE cierres_fiscales_hist (
    id_cierre           INT            PRIMARY KEY,      -- = facturacion.cierres_fiscales.id_cierre
    tipo                VARCHAR(10)    NOT NULL CHECK (tipo IN ('DIARIO','MENSUAL')),
    periodo_inicio      DATE           NOT NULL,
    periodo_fin         DATE           NOT NULL,
    facturas_emitidas   INT            NOT NULL,
    facturas_canceladas INT            NOT NULL,
    subtotal            DECIMAL(14,2)  NOT NULL,
    iva_trasladado      DECIMAL(14,2)  NOT NULL,
    retenciones         DECIMAL(14,2)  NOT NULL,
    total_facturado     DECIMAL(14,2)  NOT NULL,
    total_cobrado       DECIMAL(14,2)  NOT NULL,
    fecha_cierre        TIMESTAMP      NOT NULL,
    CONSTRAINT uq_cfh_periodo UNIQUE (tipo, periodo_inicio)
);

-- ---------------------------------------------------------------------
-- A8. ventas_diarias  (agregado por día de emisión y categoría)
-- ---------------------------------------------------------------------
CREATE TABLE ventas_diarias (
    fecha        DATE           NOT NULL,
    categoria    VARCHAR(100)   NOT NULL,
    facturas     INT            NOT NULL CHECK (facturas > 0),
    renglones    INT            NOT NULL CHECK (renglones > 0),
    venta_neta   DECIMAL(14,2)  NOT NULL,
    calculado_en TIMESTAMPTZ    NOT NULL DEFAULT now(),
    PRIMARY KEY (fecha, categoria)
);

-- ---------------------------------------------------------------------
-- A9. cobranza_mensual  (pagos aplicados por mes y método)
-- ---------------------------------------------------------------------
CREATE TABLE cobranza_mensual (
    periodo      DATE           NOT NULL CHECK (extract(day FROM periodo) = 1),   -- primer día del mes
    metodo       VARCHAR(50)    NOT NULL,
    pagos        INT            NOT NULL CHECK (pagos > 0),
    cobrado      DECIMAL(14,2)  NOT NULL CHECK (cobrado > 0),
    calculado_en TIMESTAMPTZ    NOT NULL DEFAULT now(),
    PRIMARY KEY (periodo, metodo)
);

-- ---------------------------------------------------------------------
-- A10. kpi_clientes  (segmentación ABC por facturación)
-- ---------------------------------------------------------------------
CREATE TABLE kpi_clientes (
    id_cliente          INT            PRIMARY KEY REFERENCES dim_cliente(id_cliente),
    facturas            INT            NOT NULL,
    facturado           DECIMAL(14,2)  NOT NULL,
    cobrado             DECIMAL(14,2)  NOT NULL,
    saldo               DECIMAL(14,2)  NOT NULL,
    ticket_promedio     DECIMAL(14,2)  NOT NULL,
    dias_promedio_cobro DECIMAL(8,1),                    -- NULL si aún no paga ninguna
    segmento            CHAR(1)        NOT NULL CHECK (segmento IN ('A','B','C')),
    calculado_en        TIMESTAMPTZ    NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------
-- A11. snapshots_antiguedad  (fotografía de la antigüedad de saldos)
-- ---------------------------------------------------------------------
CREATE TABLE snapshots_antiguedad (
    id_snapshot  INT            GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    fecha_corte  DATE           NOT NULL UNIQUE,
    clientes     INT            NOT NULL,
    saldo_total  DECIMAL(14,2)  NOT NULL,
    id_usuario   INT,                                    -- quien la pidió (NULL = proceso automático)
    generado_en  TIMESTAMPTZ    NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------
-- A12. snapshot_antiguedad_detalle
-- ---------------------------------------------------------------------
CREATE TABLE snapshot_antiguedad_detalle (
    id_snapshot  INT            NOT NULL REFERENCES snapshots_antiguedad(id_snapshot) ON DELETE CASCADE,
    id_cliente   INT            NOT NULL REFERENCES dim_cliente(id_cliente),
    facturas     INT            NOT NULL,
    por_vencer   DECIMAL(14,2)  NOT NULL,
    dias_1_30    DECIMAL(14,2)  NOT NULL,
    dias_31_60   DECIMAL(14,2)  NOT NULL,
    dias_61_90   DECIMAL(14,2)  NOT NULL,
    mas_de_90    DECIMAL(14,2)  NOT NULL,
    saldo_total  DECIMAL(14,2)  NOT NULL,
    PRIMARY KEY (id_snapshot, id_cliente),
    CONSTRAINT ck_sad_suma CHECK (saldo_total = por_vencer + dias_1_30 + dias_31_60 + dias_61_90 + mas_de_90)
);
CREATE INDEX ix_sad_cliente ON snapshot_antiguedad_detalle(id_cliente);

-- ---------------------------------------------------------------------
-- A13. sincronizaciones  (bitácora del ETL RDS 1 → RDS 2)
-- ---------------------------------------------------------------------
CREATE TABLE sincronizaciones (
    id_sincronizacion INT          GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    id_usuario        INT,                               -- usuario de RDS 1 (NULL = proceso automático)
    iniciado_en       TIMESTAMPTZ  NOT NULL DEFAULT clock_timestamp(),
    terminado_en      TIMESTAMPTZ,
    estado            VARCHAR(10)  NOT NULL CHECK (estado IN ('OK','ERROR')),
    resumen           JSONB        NOT NULL DEFAULT '{}',
    mensaje           VARCHAR(500)
);
CREATE INDEX ix_sinc_iniciado ON sincronizaciones(iniciado_en DESC);
