-- =====================================================================
--  RDS 2 · ANALÍTICA FISCAL — analitica/04_usuario_aplicacion.sql
--  Usuario app_analitica (mínimo privilegio) para la Lambda.
--  SÓLO puede: ejecutar los 4 SP que expone la API y leer las vistas vw_*.
--  No lee tablas, no ve el esquema "origen" ni el servidor foráneo.
--  La contraseña la asigna scripts/configurar_analitica.py (o \password).
--  Repetir después de recargar 02_procedimientos.sql.
-- =====================================================================
\set ON_ERROR_STOP on

DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'app_analitica') THEN
        CREATE ROLE app_analitica LOGIN NOINHERIT;
    END IF;
END $$;
ALTER ROLE app_analitica SET search_path = analitica, pg_catalog;
ALTER ROLE app_analitica SET statement_timeout = '25s';
ALTER ROLE app_analitica CONNECTION LIMIT 20;

DO $$ BEGIN EXECUTE format('GRANT CONNECT ON DATABASE %I TO app_analitica', current_database()); END $$;
REVOKE ALL ON SCHEMA public FROM app_analitica;
GRANT USAGE ON SCHEMA analitica TO app_analitica;
REVOKE EXECUTE ON ALL ROUTINES IN SCHEMA analitica FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA analitica FROM app_analitica;

GRANT EXECUTE ON PROCEDURE analitica.sp_sincronizar_todo(INT, INT, JSONB)            TO app_analitica;
GRANT EXECUTE ON PROCEDURE analitica.sp_generar_snapshot_antiguedad(DATE, INT, INT)  TO app_analitica;
GRANT EXECUTE ON PROCEDURE analitica.sp_depurar_snapshots(INT, INT)                  TO app_analitica;
GRANT EXECUTE ON PROCEDURE analitica.sp_conciliar(JSONB)                             TO app_analitica;

DO $$
DECLARE r RECORD;
BEGIN
    FOR r IN SELECT format('%I.%I', schemaname, viewname) AS v
               FROM pg_views WHERE schemaname = 'analitica' AND viewname LIKE 'vw\_%'
    LOOP
        EXECUTE format('GRANT SELECT ON %s TO app_analitica', r.v);
    END LOOP;
END $$;

-- Comprobación: false, false, true, true
SELECT has_table_privilege('app_analitica', 'analitica.hechos_factura', 'SELECT')   AS lee_tabla_hechos,
       has_schema_privilege('app_analitica', 'origen', 'USAGE')                     AS usa_origen,
       has_table_privilege('app_analitica', 'analitica.vw_resumen', 'SELECT')       AS lee_vw_resumen,
       has_function_privilege('app_analitica',
           'analitica.sp_sincronizar_todo(int, int, jsonb)', 'EXECUTE')             AS sincroniza;
