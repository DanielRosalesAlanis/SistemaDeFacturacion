-- =====================================================================
--  RDS 2 · ANALÍTICA FISCAL — analitica/05_pruebas.sql
--  Ejecutar después de 01 a 04 (configurar_analitica.py las corre solas).
--  Cada prueba corre en su propia subtransacción y no deja datos.
--  Cada "NOTICE: OK" es una prueba aprobada; no debe aparecer "FALLA".
-- =====================================================================
SET search_path TO analitica;

-- 1) Inventario --------------------------------------------------------------
SELECT 'Tablas analitica' AS objeto, count(*) AS cantidad
  FROM information_schema.tables WHERE table_schema = 'analitica' AND table_type = 'BASE TABLE'
UNION ALL SELECT 'Procedimientos', count(*)
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'analitica' AND p.prokind = 'p'
UNION ALL SELECT 'Vistas', count(*) FROM information_schema.views WHERE table_schema = 'analitica'
UNION ALL SELECT 'Tablas foráneas (RDS 1)', count(*) FROM information_schema.foreign_tables WHERE foreign_table_schema = 'origen';

CREATE OR REPLACE PROCEDURE pg_temp.debe_fallar(p_sql TEXT, p_regla TEXT)
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE p_sql;
    RAISE NOTICE 'FALLA LA PRUEBA  % : la instrucción NO fue rechazada', p_regla;
EXCEPTION WHEN raise_exception THEN
    IF SQLERRM LIKE p_regla || '%' THEN RAISE NOTICE 'OK  %', SQLERRM;
    ELSE RAISE NOTICE 'FALLA LA PRUEBA  % : se obtuvo "%"', p_regla, SQLERRM; END IF;
END $$;

CREATE OR REPLACE PROCEDURE pg_temp.verificar(p_sql TEXT, p_descripcion TEXT)
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE p_sql;
    RAISE NOTICE 'FALLA LA PRUEBA  % : el bloque no llegó a la verificación', p_descripcion;
EXCEPTION WHEN raise_exception THEN
    IF SQLERRM = 'VERIFICADO' THEN RAISE NOTICE 'OK  %', p_descripcion;
    ELSE RAISE NOTICE 'FALLA LA PRUEBA  % : %', p_descripcion, SQLERRM; END IF;
END $$;

-- 2) Reglas que deben rechazar ----------------------------------------------
CALL pg_temp.debe_fallar($q$CALL sp_generar_snapshot_antiguedad(current_date + 30, 1, NULL)$q$, 'RN-34');
CALL pg_temp.debe_fallar($q$CALL sp_depurar_snapshots(7, NULL)$q$, 'RN-35');
CALL pg_temp.debe_fallar($q$CALL sp_depurar_snapshots(NULL, NULL)$q$, 'RN-35');

-- 3) Procesos ------------------------------------------------------------------
CALL pg_temp.verificar($q$DO $d$ DECLARE i INT; r JSONB; c JSONB; BEGIN
      CALL sp_sincronizar_todo(1, i, r);
      IF (SELECT estado FROM sincronizaciones WHERE id_sincronizacion = i) <> 'OK' THEN
          RAISE EXCEPTION 'la sincronización terminó en %', r; END IF;
      CALL sp_conciliar(c);
      IF NOT (c->>'cuadra')::BOOLEAN THEN RAISE EXCEPTION 'no cuadra con RDS 1: %', c; END IF;
      IF (SELECT count(*) FROM dim_servicio) < 100 THEN RAISE EXCEPTION 'faltan servicios'; END IF;
      RAISE EXCEPTION 'VERIFICADO'; END $d$$q$,
  'SA-08 + SA-09: sincronización completa y conciliación con RDS 1 (conteo, total y pagado cuadran)');

CALL pg_temp.verificar($q$DO $d$ DECLARE i INT; r JSONB; BEGIN
      CALL sp_sincronizar_todo(1, i, r);
      CALL sp_sincronizar_todo(1, i, r);
      IF (r->>'facturas')::INT <> 0 OR (r->>'renglones')::INT <> 0 OR (r->>'pagos')::INT <> 0 THEN
          RAISE EXCEPTION 'la segunda corrida cambió datos: %', r; END IF;
      RAISE EXCEPTION 'VERIFICADO'; END $d$$q$,
  'SA-02: la sincronización es idempotente (la segunda corrida no cambia hechos)');

CALL pg_temp.verificar($q$DO $d$ DECLARE i INT; r JSONB; BEGIN
      CALL sp_sincronizar_todo(1, i, r);
      -- Un borrador que ya no existe en RDS 1 (lo depuró RN-39)
      INSERT INTO hechos_factura (id_factura, folio, id_cliente, estado, subtotal, iva, retenciones, total, pagado)
      SELECT -7, 'F-BORRADO', min(id_cliente), 'BORRADOR', 0, 0, 0, 0, 0 FROM dim_cliente;
      CALL sp_sincronizar_todo(1, i, r);
      IF EXISTS (SELECT 1 FROM hechos_factura WHERE id_factura = -7) THEN
          RAISE EXCEPTION 'el borrador depurado en RDS 1 sigue en RDS 2'; END IF;
      RAISE EXCEPTION 'VERIFICADO'; END $d$$q$,
  'SA-02 + RN-39: un borrador depurado en RDS 1 también sale de RDS 2');

CALL pg_temp.verificar($q$DO $d$ DECLARE i INT; r JSONB; o NUMERIC; a NUMERIC; BEGIN
      CALL sp_sincronizar_todo(1, i, r);
      SELECT coalesce(sum(venta_neta), 0) INTO a FROM ventas_diarias;
      SELECT coalesce(sum(d.subtotal), 0) INTO o
        FROM origen.ex_detalle d JOIN origen.ex_facturas f USING (id_factura)
       WHERE f.estado IN ('EMITIDA','PAGADA');
      IF a <> o THEN RAISE EXCEPTION 'ventas diarias % ≠ RDS 1 %', a, o; END IF;
      SELECT coalesce(sum(cobrado), 0) INTO a FROM cobranza_mensual;
      SELECT coalesce(sum(monto), 0) INTO o FROM origen.ex_pagos WHERE estado = 'APLICADO';
      IF a <> o THEN RAISE EXCEPTION 'cobranza % ≠ RDS 1 %', a, o; END IF;
      RAISE EXCEPTION 'VERIFICADO'; END $d$$q$,
  'SA-03 + SA-04: ventas diarias y cobranza mensual cuadran con RDS 1');

CALL pg_temp.verificar($q$DO $d$ DECLARE i INT; r JSONB; s INT; BEGIN
      CALL sp_sincronizar_todo(1, i, r);
      CALL sp_generar_snapshot_antiguedad(current_date, 1, s);
      IF (SELECT saldo_total FROM snapshots_antiguedad WHERE id_snapshot = s)
         <> (SELECT coalesce(sum(saldo), 0) FROM hechos_factura WHERE estado = 'EMITIDA') THEN
          RAISE EXCEPTION 'la fotografía no suma el saldo de las facturas emitidas'; END IF;
      IF (SELECT count(*) FROM snapshots_antiguedad WHERE fecha_corte = current_date) <> 1 THEN
          RAISE EXCEPTION 'no reemplazó la fotografía del mismo día'; END IF;
      RAISE EXCEPTION 'VERIFICADO'; END $d$$q$,
  'SA-06: fotografía de antigüedad cuadra con el saldo y reemplaza la del mismo día');

CALL pg_temp.verificar($q$DO $d$ DECLARE i INT; r JSONB; BEGIN
      CALL sp_sincronizar_todo(1, i, r);
      IF EXISTS (SELECT 1 FROM kpi_clientes WHERE segmento NOT IN ('A','B','C')) THEN
          RAISE EXCEPTION 'segmento inválido'; END IF;
      IF (SELECT segmento FROM kpi_clientes ORDER BY facturado DESC LIMIT 1) <> 'A' THEN
          RAISE EXCEPTION 'el cliente con más facturación no es A'; END IF;
      IF (SELECT sum(facturado) FROM kpi_clientes)
         <> (SELECT coalesce(sum(total), 0) FROM hechos_factura WHERE estado IN ('EMITIDA','PAGADA')) THEN
          RAISE EXCEPTION 'KPI no suma lo facturado'; END IF;
      RAISE EXCEPTION 'VERIFICADO'; END $d$$q$,
  'SA-05: KPI por cliente y segmentación ABC');

CALL pg_temp.verificar($q$DO $d$ DECLARE n INT; BEGIN
      INSERT INTO snapshots_antiguedad (fecha_corte, clientes, saldo_total) VALUES (current_date - 400, 0, 0);
      CALL sp_depurar_snapshots(365, n);
      IF n < 1 OR EXISTS (SELECT 1 FROM snapshots_antiguedad WHERE fecha_corte = current_date - 400) THEN
          RAISE EXCEPTION 'no rotó la fotografía vieja'; END IF;
      RAISE EXCEPTION 'VERIFICADO'; END $d$$q$,
  'SA-07: rotación de fotografías más viejas que el periodo a conservar');

CALL pg_temp.verificar($q$DO $d$ BEGIN
      BEGIN
          INSERT INTO hechos_factura (id_factura, folio, id_cliente, estado, subtotal, iva, retenciones, total, pagado)
          VALUES (-1, 'PRUEBA', -1, 'BORRADOR', 0, 0, 0, 0, 0);
          RAISE EXCEPTION 'aceptó una factura de un cliente inexistente';
      EXCEPTION WHEN foreign_key_violation THEN NULL;
      END;
      BEGIN
          INSERT INTO hechos_factura (id_factura, folio, id_cliente, estado, subtotal, iva, retenciones, total, pagado)
          SELECT -1, 'PRUEBA', min(id_cliente), 'EMITIDA', 0, 0, 0, 0, 0 FROM dim_cliente;
          RAISE EXCEPTION 'aceptó una factura emitida sin fecha';
      EXCEPTION WHEN check_violation THEN NULL;
      END;
      RAISE EXCEPTION 'VERIFICADO'; END $d$$q$,
  'Integridad: FK a dim_cliente y emisión con fecha obligatoria');

-- RN-36: una sincronización con error se registra y no deja datos a medias
CALL pg_temp.verificar($q$DO $d$ DECLARE i INT; r JSONB; antes INT; BEGIN
      SELECT count(*) INTO antes FROM hechos_factura;
      -- Simula que RDS 1 falla a media lectura (la conexión FDW ya abierta sigue viva)
      ALTER FOREIGN TABLE origen.ex_pagos OPTIONS (SET table_name 'no_existe');
      CALL sp_sincronizar_todo(1, i, r);
      IF (SELECT estado FROM sincronizaciones WHERE id_sincronizacion = i) <> 'ERROR' THEN
          RAISE EXCEPTION 'debió registrarse como ERROR'; END IF;
      IF (SELECT count(*) FROM hechos_factura) <> antes THEN RAISE EXCEPTION 'dejó datos a medias'; END IF;
      RAISE EXCEPTION 'VERIFICADO'; END $d$$q$,
  'RN-36: si RDS 1 no responde, la sincronización queda en ERROR y no cambia nada');

-- 4) Permisos de app_analitica ---------------------------------------------------
CALL pg_temp.verificar($q$DO $d$ BEGIN
      IF has_table_privilege('app_analitica', 'analitica.hechos_factura', 'SELECT')
         OR has_schema_privilege('app_analitica', 'origen', 'USAGE')
         OR has_function_privilege('app_analitica', 'analitica.sp_sincronizar_hechos(int,int,int,int,int)', 'EXECUTE')
         OR NOT has_table_privilege('app_analitica', 'analitica.vw_resumen', 'SELECT')
         OR NOT has_function_privilege('app_analitica', 'analitica.sp_sincronizar_todo(int,int,jsonb)', 'EXECUTE') THEN
          RAISE EXCEPTION 'permisos de app_analitica incorrectos'; END IF;
      RAISE EXCEPTION 'VERIFICADO'; END $d$$q$,
  'Mínimo privilegio: app_analitica sólo ejecuta los SP expuestos y lee vistas');

-- 5) Reportes ----------------------------------------------------------------------
SELECT * FROM vw_resumen;
SELECT * FROM vw_ventas_mensuales LIMIT 10;
SELECT * FROM vw_cobranza_mensual LIMIT 10;
SELECT id_cliente, cliente, segmento, facturado, saldo FROM vw_kpi_clientes LIMIT 10;
SELECT * FROM vw_tarifas_categoria;

-- 6) Las pruebas se revierten, pero PostgreSQL no regresa las secuencias:
--    se reajustan para que la numeración real no tenga saltos por las pruebas.
SELECT setval(pg_get_serial_sequence('analitica.sincronizaciones', 'id_sincronizacion'),
              coalesce((SELECT max(id_sincronizacion) FROM analitica.sincronizaciones), 0) + 1, false) AS siguiente_sincronizacion,
       setval(pg_get_serial_sequence('analitica.snapshots_antiguedad', 'id_snapshot'),
              coalesce((SELECT max(id_snapshot) FROM analitica.snapshots_antiguedad), 0) + 1, false) AS siguiente_snapshot;
