-- =====================================================================
--  SISTEMA DE FACTURACIÓN DE SERVICIOS  ·  Modelo del Equipo 3
--  08_regimen_y_borradores.sql — MIGRACIÓN para una base ya cargada (RDS 1)
--
--  Revisión 2, puntos de la primera revisión con el profesor:
--   1. "Tienen que calcular IVA e ISR dependiendo de los catálogos; cada
--      régimen tiene un cálculo distinto"  → catálogo regimenes_fiscales,
--      régimen en cada cliente, tasas por régimen (RN-38).
--   2. "¿Cuánto se guardan los borradores? Un día"  → facturas.fecha_creacion
--      y sp_depurar_borradores (RN-39).
--
--  Una base NUEVA no lo necesita: 01_esquema.sql y 03_datos.sql ya traen
--  estos cambios. Se puede correr varias veces (todo es idempotente).
--  Orden en una base existente, como postgres:
--      08_regimen_y_borradores.sql → 02_procedimientos.sql → 05_usuario_aplicacion.sql
-- =====================================================================
\set ON_ERROR_STOP on
SET search_path TO facturacion;

BEGIN;

-- 1) Catálogo de regímenes fiscales --------------------------------------------
CREATE TABLE IF NOT EXISTS regimenes_fiscales (
    clave_regimen  CHAR(3)       PRIMARY KEY CHECK (clave_regimen ~ '^[0-9]{3}$'),
    descripcion    VARCHAR(150)  NOT NULL UNIQUE,
    persona        VARCHAR(6)    NOT NULL CHECK (persona IN ('FISICA','MORAL','AMBAS')),
    retiene_isr    BOOLEAN       NOT NULL DEFAULT FALSE,
    retiene_iva    BOOLEAN       NOT NULL DEFAULT FALSE,
    estado         BOOLEAN       NOT NULL DEFAULT TRUE
);
INSERT INTO regimenes_fiscales(clave_regimen, descripcion, persona, retiene_isr, retiene_iva) VALUES
  ('601', 'General de Ley Personas Morales',                                 'MORAL',  FALSE, FALSE),
  ('603', 'Personas Morales con Fines no Lucrativos',                        'MORAL',  FALSE, FALSE),
  ('605', 'Sueldos y Salarios e Ingresos Asimilados a Salarios',             'FISICA', FALSE, FALSE),
  ('606', 'Arrendamiento',                                                   'FISICA', FALSE, FALSE),
  ('612', 'Personas Físicas con Actividades Empresariales y Profesionales',  'FISICA', FALSE, FALSE),
  ('616', 'Sin obligaciones fiscales',                                       'AMBAS',  FALSE, FALSE),
  ('621', 'Incorporación Fiscal',                                            'FISICA', FALSE, FALSE),
  ('622', 'Actividades Agrícolas, Ganaderas, Silvícolas y Pesqueras',        'MORAL',  FALSE, FALSE),
  ('626', 'Régimen Simplificado de Confianza',                               'AMBAS',  TRUE,  TRUE)
ON CONFLICT (clave_regimen) DO NOTHING;

-- 2) Régimen de cada cliente (mismos valores que 03_datos.sql) -----------------
ALTER TABLE clientes ADD COLUMN IF NOT EXISTS clave_regimen CHAR(3) REFERENCES regimenes_fiscales(clave_regimen);
UPDATE clientes c
   SET clave_regimen = coalesce(
         (SELECT v.regimen
            FROM (VALUES ('EDU100505RT7', '603'), ('AGR120420ST8', '622'), ('RES230115TY5', '626'),
                         ('MERD920302PL7', '626'), ('LOPA900823MN1', '605'), ('VEGL870918RS2', '606'))
                 AS v(rfc, regimen)
           WHERE v.rfc = c.identificacion_fiscal),
         CASE WHEN length(c.identificacion_fiscal) = 12 THEN '601' ELSE '612' END)
 WHERE c.clave_regimen IS NULL;
ALTER TABLE clientes ALTER COLUMN clave_regimen SET NOT NULL;
CREATE INDEX IF NOT EXISTS ix_clientes_regimen ON clientes(clave_regimen);

-- 3) Las retenciones del cliente pasan a ser excepciones (NULL = según régimen) --
ALTER TABLE condiciones_cliente ALTER COLUMN retiene_isr DROP NOT NULL, ALTER COLUMN retiene_isr DROP DEFAULT,
                                ALTER COLUMN retiene_iva DROP NOT NULL, ALTER COLUMN retiene_iva DROP DEFAULT;

-- 4) Tasas por régimen en impuestos_historico ------------------------------------
ALTER TABLE impuestos_historico ADD COLUMN IF NOT EXISTS clave_regimen CHAR(3) REFERENCES regimenes_fiscales(clave_regimen);
ALTER TABLE impuestos_historico DROP CONSTRAINT IF EXISTS uq_impuestos_inicio;
DROP INDEX IF EXISTS uq_impuestos_inicio;
DROP INDEX IF EXISTS uq_impuesto_abierto;
CREATE UNIQUE INDEX uq_impuestos_inicio ON impuestos_historico(clave, tipo, coalesce(clave_regimen, '000'), vigente_desde);
CREATE UNIQUE INDEX uq_impuesto_abierto ON impuestos_historico(clave, tipo, coalesce(clave_regimen, '000')) WHERE vigente_hasta IS NULL;
INSERT INTO impuestos_historico(clave, tipo, tasa, vigente_desde, descripcion, clave_regimen)
SELECT 'ISR', 'RETENCION', 0.012500, DATE '2022-01-01', 'Retención de ISR RESICO 1.25 %', '626'
 WHERE NOT EXISTS (SELECT 1 FROM impuestos_historico WHERE clave_regimen = '626' AND clave = 'ISR');

-- 5) Vigencia de los borradores ---------------------------------------------------
ALTER TABLE facturas ADD COLUMN IF NOT EXISTS fecha_creacion TIMESTAMP;
-- Las existentes: su emisión si la tienen; los borradores actuales cuentan desde hoy
UPDATE facturas SET fecha_creacion = coalesce(fecha_emision, now()) WHERE fecha_creacion IS NULL;
ALTER TABLE facturas ALTER COLUMN fecha_creacion SET DEFAULT now(), ALTER COLUMN fecha_creacion SET NOT NULL;
CREATE INDEX IF NOT EXISTS ix_facturas_borrador ON facturas(fecha_creacion) WHERE estado = 'BORRADOR';

COMMIT;

-- Comprobación
SELECT r.clave_regimen, r.descripcion, count(c.id_cliente) AS clientes
  FROM regimenes_fiscales r LEFT JOIN clientes c USING (clave_regimen)
 GROUP BY r.clave_regimen, r.descripcion ORDER BY 1;
