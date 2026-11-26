-- =====================================================================
--  RDS 2 · ANALÍTICA FISCAL — analitica/03_conexion.sql
--  Interconexión RDS 2 → RDS 1 con postgres_fdw.
--
--  Lo normal es NO correr este archivo a mano: scripts/configurar_analitica.py
--  hace lo mismo, genera la contraseña de analitica_lector (aleatoria, nunca
--  se imprime) y la pone en ambos lados.
--
--  Con psql (conectado a billing_analitica como postgres):
--    psql -X -v host_transaccional=<endpoint de RDS 1> \
--            -v clave_lector=<contraseña de analitica_lector> \
--            -f database/analitica/03_conexion.sql
--
--  Red: secg-db-facturacion (RDS 1) acepta el 5432 desde secg-db-analitica
--  (RDS 2). Dentro de la VPC el endpoint resuelve a la IP privada.
--  TLS: sslmode=require (RDS 1 tiene rds.force_ssl=1).
-- =====================================================================
\set ON_ERROR_STOP on

CREATE EXTENSION IF NOT EXISTS postgres_fdw;

DROP SERVER IF EXISTS srv_transaccional CASCADE;      -- también borra el user mapping y "origen"
CREATE SERVER srv_transaccional FOREIGN DATA WRAPPER postgres_fdw
    OPTIONS (host :'host_transaccional', port '5432', dbname 'billing',
             sslmode 'require', fetch_size '2000', application_name 'billing_analitica_fdw');

-- Sólo el dueño de los SP (postgres) tiene mapping: app_analitica no puede
-- leer RDS 1 directamente, únicamente a través de los SP SECURITY DEFINER.
CREATE USER MAPPING FOR postgres SERVER srv_transaccional
    OPTIONS (user 'analitica_lector', password :'clave_lector');

DROP SCHEMA IF EXISTS origen CASCADE;
CREATE SCHEMA origen;
REVOKE ALL ON SCHEMA origen FROM PUBLIC;
IMPORT FOREIGN SCHEMA exportacion FROM SERVER srv_transaccional INTO origen;

-- Comprobación: debe listar las 7 tablas foráneas y contar facturas de RDS 1
SELECT foreign_table_name FROM information_schema.foreign_tables WHERE foreign_table_schema = 'origen' ORDER BY 1;
SELECT count(*) AS facturas_en_rds1 FROM origen.ex_facturas;
