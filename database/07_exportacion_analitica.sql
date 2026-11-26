-- =====================================================================
--  SISTEMA DE FACTURACIÓN DE SERVICIOS  ·  Modelo del Equipo 3
--  07_exportacion_analitica.sql — RDS 1 (transaccional, base billing)
--
--  Interconexión RDS 1 → RDS 2. La base analítica (instancia
--  db-billing-analitica, base billing_analitica) lee estos datos con
--  postgres_fdw; ver database/analitica/.
--
--  · Esquema "exportacion": vistas de SÓLO LECTURA con las columnas que
--    necesita la analítica. Sin datos personales: no salen RFC, correo,
--    teléfono, dirección, usuarios ni hashes.
--  · Rol "analitica_lector": sólo CONNECT, USAGE en exportacion y SELECT
--    en sus vistas. No ve el esquema facturacion ni ejecuta nada.
--    Su contraseña la genera scripts/configurar_analitica.py (aleatoria,
--    no se imprime) y la guarda en el USER MAPPING de RDS 2.
--  · Las vistas leen las tablas con los permisos de su dueño (postgres) y
--    no llaman funciones del esquema facturacion (a esas no tiene acceso).
--
--  Ejecutar conectado como postgres después de 01, 02, 03 (y 05).
--  Se puede repetir: CREATE OR REPLACE y permisos idempotentes.
-- =====================================================================
\set ON_ERROR_STOP on

DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'analitica_lector') THEN
        CREATE ROLE analitica_lector LOGIN NOINHERIT;   -- contraseña: configurar_analitica.py
    END IF;
END $$;
ALTER ROLE analitica_lector SET statement_timeout = '60s';
ALTER ROLE analitica_lector SET default_transaction_read_only = on;
ALTER ROLE analitica_lector CONNECTION LIMIT 5;

CREATE SCHEMA IF NOT EXISTS exportacion;
REVOKE ALL ON SCHEMA exportacion FROM PUBLIC;

-- Las fechas se convierten de UTC (como se guardan) al día calendario de
-- México, igual que facturacion.fn_fecha_local pero sin depender de ella.
-- ---------------------------------------------------------------------
-- E1 Clientes (sólo id y nombre)
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW exportacion.ex_clientes AS
SELECT c.id_cliente,
       trim(c.nombre || ' ' || coalesce(c.apellido, ''))::VARCHAR(201) AS cliente,
       c.estado AS activo
  FROM facturacion.clientes c;

-- ---------------------------------------------------------------------
-- E2 Servicios con su categoría
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW exportacion.ex_servicios AS
SELECT s.id_servicio, s.codigo_servicio, s.nombre_servicio, c.nombre_categoria AS categoria,
       s.precio_base, s.estado AS activo
  FROM facturacion.servicios s
  JOIN facturacion.categorias_servicio c USING (id_categoria);

-- ---------------------------------------------------------------------
-- E3 Facturas (encabezado) con lo pagado; fechas en día de México
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW exportacion.ex_facturas AS
SELECT f.id_factura, f.folio, f.id_cliente, f.estado,
       ((f.fecha_emision     AT TIME ZONE 'UTC') AT TIME ZONE 'America/Mexico_City')::DATE AS fecha_emision,
       ((f.fecha_vencimiento AT TIME ZONE 'UTC') AT TIME ZONE 'America/Mexico_City')::DATE AS fecha_vencimiento,
       f.subtotal, f.impuestos AS iva,
       f.subtotal + f.impuestos - f.total AS retenciones,
       f.total,
       coalesce((SELECT sum(p.monto) FROM facturacion.pagos p
                  WHERE p.id_factura = f.id_factura AND p.estado = 'APLICADO'), 0)::DECIMAL(12,2) AS pagado
  FROM facturacion.facturas f;

-- ---------------------------------------------------------------------
-- E4 Renglones de factura
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW exportacion.ex_detalle AS
SELECT d.id_detalle, d.id_factura, d.id_servicio, d.cantidad, d.precio_unitario, d.descuento, d.subtotal
  FROM facturacion.detalle_factura d;

-- ---------------------------------------------------------------------
-- E5 Pagos (sin referencia bancaria)
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW exportacion.ex_pagos AS
SELECT p.id_pago, p.id_factura, m.nombre_metodo AS metodo,
       ((p.fecha_pago AT TIME ZONE 'UTC') AT TIME ZONE 'America/Mexico_City')::DATE AS fecha_pago,
       p.monto, p.estado
  FROM facturacion.pagos p
  JOIN facturacion.metodos_pago m USING (id_metodo_pago);

-- ---------------------------------------------------------------------
-- E6 Cierres fiscales
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW exportacion.ex_cierres AS
SELECT id_cierre, tipo, periodo_inicio, periodo_fin, facturas_emitidas, facturas_canceladas,
       subtotal, iva_trasladado, retenciones, total_facturado, total_cobrado, fecha_cierre
  FROM facturacion.cierres_fiscales;

-- ---------------------------------------------------------------------
-- E7 Cambios de tarifa (de la auditoría por trigger)
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW exportacion.ex_tarifas AS
SELECT a.id_auditoria, a.id_servicio, a.precio_anterior, a.precio_nuevo, a.fecha_cambio
  FROM facturacion.auditoria_tarifas a;

-- --- Permisos -------------------------------------------------------------
DO $$ BEGIN EXECUTE format('GRANT CONNECT ON DATABASE %I TO analitica_lector', current_database()); END $$;
REVOKE ALL ON SCHEMA facturacion FROM analitica_lector;
GRANT USAGE ON SCHEMA exportacion TO analitica_lector;
REVOKE ALL ON ALL TABLES IN SCHEMA exportacion FROM PUBLIC;
GRANT SELECT ON ALL TABLES IN SCHEMA exportacion TO analitica_lector;

-- Comprobación: false en tablas de facturacion, true en las vistas de exportación
SELECT has_schema_privilege('analitica_lector', 'facturacion', 'USAGE')               AS usa_facturacion,
       has_table_privilege('analitica_lector', 'facturacion.usuarios', 'SELECT')       AS lee_usuarios,
       has_table_privilege('analitica_lector', 'exportacion.ex_facturas', 'SELECT')    AS lee_ex_facturas;
