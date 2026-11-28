-- =====================================================================
--  RDS 2 · ANALÍTICA FISCAL — analitica/02_procedimientos.sql
--  Procedimientos (SA-01 a SA-09) y vistas. Requiere 01_esquema.sql; los
--  SP que leen RDS 1 necesitan además el esquema "origen" (03_conexion.sql).
--  Se puede volver a ejecutar (CREATE OR REPLACE).
--
--  Todos son SECURITY DEFINER con search_path fijo: la aplicación entra
--  como app_analitica, que sólo puede ejecutar los SP expuestos y leer las
--  vistas vw_* (04_usuario_aplicacion.sql). La conexión a RDS 1 usa el
--  USER MAPPING del dueño (postgres); app_analitica nunca la ve.
--
--  Reglas de negocio de esta base (continúan la numeración de RDS 1):
--    RN-34  La fecha de corte de una fotografía no puede ser futura
--    RN-35  La rotación conserva al menos 30 días de fotografías
--    RN-36  Una sincronización es todo o nada; si falla queda registrada
--           como ERROR y no cambia ningún dato analítico
--    RN-37  Sólo una sincronización a la vez (candado consultivo)
-- =====================================================================
SET search_path TO analitica;

-- ---------------------------------------------------------------------
-- SA-01  Dimensiones: clientes y servicios desde RDS 1 (upsert)
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_sincronizar_dimensiones(
    INOUT p_clientes  INT DEFAULT NULL,
    INOUT p_servicios INT DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = analitica, pg_catalog, pg_temp
AS $$
BEGIN
    INSERT INTO dim_cliente AS d (id_cliente, cliente, activo)
    SELECT id_cliente, cliente, activo FROM origen.ex_clientes
    ON CONFLICT (id_cliente) DO UPDATE
       SET cliente = EXCLUDED.cliente, activo = EXCLUDED.activo, sincronizado_en = now()
     WHERE (d.cliente, d.activo) IS DISTINCT FROM (EXCLUDED.cliente, EXCLUDED.activo);
    GET DIAGNOSTICS p_clientes = ROW_COUNT;

    INSERT INTO dim_servicio AS d (id_servicio, codigo_servicio, nombre_servicio, categoria, precio_base, activo)
    SELECT id_servicio, codigo_servicio, nombre_servicio, categoria, precio_base, activo
      FROM origen.ex_servicios
    ON CONFLICT (id_servicio) DO UPDATE
       SET codigo_servicio = EXCLUDED.codigo_servicio, nombre_servicio = EXCLUDED.nombre_servicio,
           categoria = EXCLUDED.categoria, precio_base = EXCLUDED.precio_base,
           activo = EXCLUDED.activo, sincronizado_en = now()
     WHERE (d.codigo_servicio, d.nombre_servicio, d.categoria, d.precio_base, d.activo)
           IS DISTINCT FROM
           (EXCLUDED.codigo_servicio, EXCLUDED.nombre_servicio, EXCLUDED.categoria, EXCLUDED.precio_base, EXCLUDED.activo);
    GET DIAGNOSTICS p_servicios = ROW_COUNT;
END $$;

-- ---------------------------------------------------------------------
-- SA-02  Hechos: facturas, renglones, pagos, tarifas y cierres
--   Incremental e idempotente: inserta lo nuevo, actualiza lo que cambió
--   y borra los renglones que ya no existen (borradores editados).
--   Las tarifas y los cierres son inmutables en RDS 1: sólo se insertan.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_sincronizar_hechos(
    INOUT p_facturas INT DEFAULT NULL,
    INOUT p_detalle  INT DEFAULT NULL,
    INOUT p_pagos    INT DEFAULT NULL,
    INOUT p_tarifas  INT DEFAULT NULL,
    INOUT p_cierres  INT DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = analitica, pg_catalog, pg_temp
AS $$
DECLARE n INT;
BEGIN
    -- Una sola lectura remota por vista; postgres_fdw usa REPEATABLE READ en
    -- RDS 1, así que las cinco lecturas ven la misma fotografía de los datos
    IF to_regclass('pg_temp.tmp_facturas') IS NOT NULL THEN        -- 2a corrida en la misma transacción
        DROP TABLE pg_temp.tmp_facturas, pg_temp.tmp_detalle, pg_temp.tmp_pagos;
    END IF;
    CREATE TEMP TABLE tmp_facturas ON COMMIT DROP AS SELECT * FROM origen.ex_facturas;
    CREATE TEMP TABLE tmp_detalle  ON COMMIT DROP AS SELECT * FROM origen.ex_detalle;
    CREATE TEMP TABLE tmp_pagos    ON COMMIT DROP AS SELECT * FROM origen.ex_pagos;

    INSERT INTO hechos_factura AS h (id_factura, folio, id_cliente, estado, fecha_emision, fecha_vencimiento,
                                     subtotal, iva, retenciones, total, pagado)
    SELECT id_factura, folio, id_cliente, estado, fecha_emision, fecha_vencimiento,
           subtotal, iva, retenciones, total, pagado
      FROM pg_temp.tmp_facturas
    ON CONFLICT (id_factura) DO UPDATE
       SET folio = EXCLUDED.folio, id_cliente = EXCLUDED.id_cliente, estado = EXCLUDED.estado,
           fecha_emision = EXCLUDED.fecha_emision, fecha_vencimiento = EXCLUDED.fecha_vencimiento,
           subtotal = EXCLUDED.subtotal, iva = EXCLUDED.iva, retenciones = EXCLUDED.retenciones,
           total = EXCLUDED.total, pagado = EXCLUDED.pagado, sincronizado_en = now()
     WHERE (h.estado, h.fecha_emision, h.fecha_vencimiento, h.subtotal, h.iva, h.retenciones, h.total, h.pagado)
           IS DISTINCT FROM
           (EXCLUDED.estado, EXCLUDED.fecha_emision, EXCLUDED.fecha_vencimiento, EXCLUDED.subtotal,
            EXCLUDED.iva, EXCLUDED.retenciones, EXCLUDED.total, EXCLUDED.pagado);
    GET DIAGNOSTICS p_facturas = ROW_COUNT;

    -- Borradores que RDS 1 depuró por vencidos (RN-39): se quitan aquí también
    -- (sus renglones se borran en cascada; un borrador no tiene pagos)
    DELETE FROM hechos_factura h
     WHERE h.estado = 'BORRADOR'
       AND NOT EXISTS (SELECT 1 FROM pg_temp.tmp_facturas t WHERE t.id_factura = h.id_factura);
    GET DIAGNOSTICS n = ROW_COUNT;
    p_facturas := p_facturas + n;

    DELETE FROM hechos_detalle h
     WHERE NOT EXISTS (SELECT 1 FROM pg_temp.tmp_detalle t WHERE t.id_detalle = h.id_detalle);
    GET DIAGNOSTICS n = ROW_COUNT;
    INSERT INTO hechos_detalle AS h (id_detalle, id_factura, id_servicio, cantidad, precio_unitario, descuento, subtotal)
    SELECT id_detalle, id_factura, id_servicio, cantidad, precio_unitario, descuento, subtotal
      FROM pg_temp.tmp_detalle
    ON CONFLICT (id_detalle) DO UPDATE
       SET cantidad = EXCLUDED.cantidad, precio_unitario = EXCLUDED.precio_unitario,
           descuento = EXCLUDED.descuento, subtotal = EXCLUDED.subtotal
     WHERE (h.cantidad, h.precio_unitario, h.descuento, h.subtotal)
           IS DISTINCT FROM (EXCLUDED.cantidad, EXCLUDED.precio_unitario, EXCLUDED.descuento, EXCLUDED.subtotal);
    GET DIAGNOSTICS p_detalle = ROW_COUNT;
    p_detalle := p_detalle + n;

    INSERT INTO hechos_pago AS h (id_pago, id_factura, metodo, fecha_pago, monto, estado)
    SELECT id_pago, id_factura, metodo, fecha_pago, monto, estado FROM pg_temp.tmp_pagos
    ON CONFLICT (id_pago) DO UPDATE SET estado = EXCLUDED.estado
     WHERE h.estado IS DISTINCT FROM EXCLUDED.estado;
    GET DIAGNOSTICS p_pagos = ROW_COUNT;

    INSERT INTO hechos_tarifa (id_auditoria, id_servicio, precio_anterior, precio_nuevo, fecha_cambio)
    SELECT id_auditoria, id_servicio, precio_anterior, precio_nuevo, fecha_cambio FROM origen.ex_tarifas
    ON CONFLICT (id_auditoria) DO NOTHING;
    GET DIAGNOSTICS p_tarifas = ROW_COUNT;

    INSERT INTO cierres_fiscales_hist
    SELECT id_cierre, tipo, periodo_inicio, periodo_fin, facturas_emitidas, facturas_canceladas, subtotal,
           iva_trasladado, retenciones, total_facturado, total_cobrado, fecha_cierre
      FROM origen.ex_cierres
    ON CONFLICT (id_cierre) DO NOTHING;
    GET DIAGNOSTICS p_cierres = ROW_COUNT;
END $$;

-- ---------------------------------------------------------------------
-- SA-03  Ventas diarias por categoría (rango opcional; NULL = todo)
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_calcular_ventas_diarias(
    p_desde      DATE DEFAULT NULL,
    p_hasta      DATE DEFAULT NULL,
    INOUT p_filas INT DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = analitica, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_desde IS NOT NULL AND p_hasta IS NOT NULL AND p_hasta < p_desde THEN
        RAISE EXCEPTION 'El rango de fechas está invertido (% > %)', p_desde, p_hasta;
    END IF;
    DELETE FROM ventas_diarias
     WHERE (p_desde IS NULL OR fecha >= p_desde) AND (p_hasta IS NULL OR fecha <= p_hasta);
    INSERT INTO ventas_diarias (fecha, categoria, facturas, renglones, venta_neta)
    SELECT f.fecha_emision, s.categoria, count(DISTINCT f.id_factura), count(*), sum(d.subtotal)
      FROM hechos_factura f
      JOIN hechos_detalle d USING (id_factura)
      JOIN dim_servicio s   USING (id_servicio)
     WHERE f.estado IN ('EMITIDA','PAGADA')
       AND (p_desde IS NULL OR f.fecha_emision >= p_desde)
       AND (p_hasta IS NULL OR f.fecha_emision <= p_hasta)
     GROUP BY f.fecha_emision, s.categoria;
    GET DIAGNOSTICS p_filas = ROW_COUNT;
END $$;

-- ---------------------------------------------------------------------
-- SA-04  Cobranza mensual por método de pago
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_calcular_cobranza_mensual(INOUT p_filas INT DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = analitica, pg_catalog, pg_temp
AS $$
BEGIN
    DELETE FROM cobranza_mensual;
    INSERT INTO cobranza_mensual (periodo, metodo, pagos, cobrado)
    SELECT date_trunc('month', fecha_pago)::DATE, metodo, count(*), sum(monto)
      FROM hechos_pago
     WHERE estado = 'APLICADO'
     GROUP BY 1, 2;
    GET DIAGNOSTICS p_filas = ROW_COUNT;
END $$;

-- ---------------------------------------------------------------------
-- SA-05  KPI por cliente y segmentación ABC (Pareto sobre lo facturado:
--        A hasta el 80 % acumulado, B hasta el 95 %, C el resto)
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_calcular_kpi_clientes(INOUT p_filas INT DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = analitica, pg_catalog, pg_temp
AS $$
BEGIN
    DELETE FROM kpi_clientes;
    INSERT INTO kpi_clientes (id_cliente, facturas, facturado, cobrado, saldo, ticket_promedio,
                              dias_promedio_cobro, segmento)
    WITH ultimo_pago AS (
        SELECT id_factura, max(fecha_pago) AS fecha
          FROM hechos_pago WHERE estado = 'APLICADO' GROUP BY id_factura),
    por_cliente AS (
        SELECT f.id_cliente, count(*) AS facturas, sum(f.total) AS facturado, sum(f.pagado) AS cobrado,
               sum(f.saldo) AS saldo, round(avg(f.total), 2) AS ticket,
               round(avg(u.fecha - f.fecha_emision) FILTER (WHERE f.estado = 'PAGADA'), 1) AS dias
          FROM hechos_factura f
          LEFT JOIN ultimo_pago u USING (id_factura)
         WHERE f.estado IN ('EMITIDA','PAGADA')
         GROUP BY f.id_cliente),
    acumulado AS (
        -- participación acumulada ANTES de este cliente: el que cruza el 80 % sigue siendo A
        SELECT *, (sum(facturado) OVER (ORDER BY facturado DESC, id_cliente) - facturado)
                  / nullif(sum(facturado) OVER (), 0) AS previo
          FROM por_cliente)
    SELECT id_cliente, facturas, facturado, cobrado, saldo, ticket, dias,
           CASE WHEN previo IS NULL OR previo < 0.80 THEN 'A'
                WHEN previo < 0.95 THEN 'B' ELSE 'C' END
      FROM acumulado;
    GET DIAGNOSTICS p_filas = ROW_COUNT;
END $$;

-- ---------------------------------------------------------------------
-- SA-06  Fotografía de antigüedad de saldos a una fecha de corte
--   Mismos rangos que facturacion.fn_antiguedad_saldos de RDS 1.
--   Si ya hay una fotografía de esa fecha, se reemplaza.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_generar_snapshot_antiguedad(
    p_fecha_corte DATE,
    p_id_usuario  INT,
    INOUT p_id_snapshot INT DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = analitica, pg_catalog, pg_temp
AS $$
DECLARE v_hoy DATE := (now() AT TIME ZONE 'America/Mexico_City')::DATE;
BEGIN
    p_fecha_corte := coalesce(p_fecha_corte, v_hoy);
    IF p_fecha_corte > v_hoy THEN
        RAISE EXCEPTION 'RN-34: La fecha de corte (%) no puede ser futura', p_fecha_corte;
    END IF;
    DELETE FROM snapshots_antiguedad WHERE fecha_corte = p_fecha_corte;   -- detalle en cascada

    INSERT INTO snapshots_antiguedad (fecha_corte, clientes, saldo_total, id_usuario)
    VALUES (p_fecha_corte, 0, 0, p_id_usuario)
    RETURNING id_snapshot INTO p_id_snapshot;

    INSERT INTO snapshot_antiguedad_detalle (id_snapshot, id_cliente, facturas, por_vencer, dias_1_30,
                                             dias_31_60, dias_61_90, mas_de_90, saldo_total)
    WITH s AS (
        SELECT id_cliente, saldo, p_fecha_corte - fecha_vencimiento AS dias
          FROM hechos_factura
         WHERE estado = 'EMITIDA' AND saldo > 0 AND fecha_emision <= p_fecha_corte)
    SELECT p_id_snapshot, id_cliente, count(*),
           coalesce(sum(saldo) FILTER (WHERE dias <= 0), 0),
           coalesce(sum(saldo) FILTER (WHERE dias BETWEEN 1  AND 30), 0),
           coalesce(sum(saldo) FILTER (WHERE dias BETWEEN 31 AND 60), 0),
           coalesce(sum(saldo) FILTER (WHERE dias BETWEEN 61 AND 90), 0),
           coalesce(sum(saldo) FILTER (WHERE dias > 90), 0),
           sum(saldo)
      FROM s GROUP BY id_cliente;

    UPDATE snapshots_antiguedad
       SET (clientes, saldo_total) = (SELECT count(*), coalesce(sum(saldo_total), 0)
                                        FROM snapshot_antiguedad_detalle WHERE id_snapshot = p_id_snapshot)
     WHERE id_snapshot = p_id_snapshot;
END $$;

-- ---------------------------------------------------------------------
-- SA-07  Rotación de fotografías (historización): borra las más viejas
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_depurar_snapshots(
    p_conservar_dias INT,
    INOUT p_borrados INT DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = analitica, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_conservar_dias IS NULL OR p_conservar_dias < 30 THEN
        RAISE EXCEPTION 'RN-35: Se deben conservar al menos 30 días de fotografías';
    END IF;
    DELETE FROM snapshots_antiguedad
     WHERE fecha_corte < (now() AT TIME ZONE 'America/Mexico_City')::DATE - p_conservar_dias;
    GET DIAGNOSTICS p_borrados = ROW_COUNT;
END $$;

-- ---------------------------------------------------------------------
-- SA-08  Sincronización completa RDS 1 → RDS 2 (la que llama la app)
--   RN-36 Todo o nada: el bloque interno es una subtransacción; si algo
--         falla se deshace y queda una fila ERROR con el motivo.
--   RN-37 Candado consultivo: dos sincronizaciones no corren a la vez.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_sincronizar_todo(
    p_id_usuario INT,
    INOUT p_id_sincronizacion INT DEFAULT NULL,
    INOUT p_resumen JSONB DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = analitica, pg_catalog, pg_temp
AS $$
DECLARE
    v_inicio TIMESTAMPTZ := clock_timestamp();
    c INT; s INT; f INT; d INT; p INT; t INT; ci INT; vd INT; cm INT; k INT; v_snap INT;
    v_msg TEXT;
BEGIN
    IF NOT pg_try_advisory_xact_lock(hashtext('analitica.sp_sincronizar_todo')) THEN
        RAISE EXCEPTION 'RN-37: Ya hay una sincronización en curso; intenta en unos segundos';
    END IF;
    BEGIN
        CALL sp_sincronizar_dimensiones(c, s);
        CALL sp_sincronizar_hechos(f, d, p, t, ci);
        CALL sp_calcular_ventas_diarias(NULL, NULL, vd);
        CALL sp_calcular_cobranza_mensual(cm);
        CALL sp_calcular_kpi_clientes(k);
        CALL sp_generar_snapshot_antiguedad(NULL, p_id_usuario, v_snap);
        p_resumen := jsonb_build_object(
            'clientes', c, 'servicios', s, 'facturas', f, 'renglones', d, 'pagos', p,
            'tarifas', t, 'cierres', ci, 'ventas_diarias', vd, 'cobranza_mensual', cm,
            'kpi_clientes', k, 'id_snapshot', v_snap,
            'milisegundos', round(extract(epoch FROM clock_timestamp() - v_inicio) * 1000));
        INSERT INTO sincronizaciones (id_usuario, iniciado_en, terminado_en, estado, resumen)
        VALUES (p_id_usuario, v_inicio, clock_timestamp(), 'OK', p_resumen)
        RETURNING id_sincronizacion INTO p_id_sincronizacion;
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT;
        p_resumen := jsonb_build_object('error', left(v_msg, 400));
        INSERT INTO sincronizaciones (id_usuario, iniciado_en, terminado_en, estado, resumen, mensaje)
        VALUES (p_id_usuario, v_inicio, clock_timestamp(), 'ERROR', p_resumen, left(v_msg, 500))
        RETURNING id_sincronizacion INTO p_id_sincronizacion;
    END;
END $$;

-- ---------------------------------------------------------------------
-- SA-09  Conciliación RDS 1 ↔ RDS 2: compara conteos e importes en vivo
--        (comprueba la interconexión y que la analítica esté al día)
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_conciliar(INOUT p_resultado JSONB DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = analitica, pg_catalog, pg_temp
AS $$
DECLARE o RECORD; a RECORD;
BEGIN
    SELECT count(*) AS facturas, coalesce(sum(total), 0) AS total, coalesce(sum(pagado), 0) AS pagado
      INTO o FROM origen.ex_facturas;
    SELECT count(*) AS facturas, coalesce(sum(total), 0) AS total, coalesce(sum(pagado), 0) AS pagado
      INTO a FROM hechos_factura;
    p_resultado := jsonb_build_object(
        'transaccional', to_jsonb(o),
        'analitica',     to_jsonb(a),
        'cuadra',        (o.facturas = a.facturas AND o.total = a.total AND o.pagado = a.pagado),
        'revisado_en',   now());
END $$;

-- =====================================================================
--  VISTAS (lo único que lee la aplicación)
-- =====================================================================

-- VA1 Resumen ejecutivo (una fila)
CREATE OR REPLACE VIEW vw_resumen AS
WITH hoy AS (SELECT (now() AT TIME ZONE 'America/Mexico_City')::DATE AS d),
     ultima AS (SELECT * FROM sincronizaciones ORDER BY id_sincronizacion DESC LIMIT 1),
     ultima_ok AS (SELECT * FROM sincronizaciones WHERE estado = 'OK' ORDER BY id_sincronizacion DESC LIMIT 1)
SELECT (SELECT terminado_en FROM ultima_ok)                    AS ultima_sincronizacion_ok,
       (SELECT estado FROM ultima)                             AS estado_ultima,
       (SELECT count(*) FROM hechos_factura)                   AS facturas,
       (SELECT coalesce(sum(total), 0) FROM hechos_factura, hoy
         WHERE estado IN ('EMITIDA','PAGADA') AND date_trunc('month', fecha_emision) = date_trunc('month', hoy.d))
                                                               AS facturado_mes,
       (SELECT coalesce(sum(monto), 0) FROM hechos_pago, hoy
         WHERE estado = 'APLICADO' AND date_trunc('month', fecha_pago) = date_trunc('month', hoy.d))
                                                               AS cobrado_mes,
       (SELECT coalesce(sum(saldo), 0) FROM hechos_factura)    AS saldo_total,
       (SELECT count(*) FROM hechos_factura, hoy
         WHERE estado = 'EMITIDA' AND fecha_vencimiento < hoy.d) AS facturas_vencidas,
       (SELECT count(*) FROM kpi_clientes WHERE saldo > 0)     AS clientes_con_saldo;

-- VA2 Ventas por mes y categoría
CREATE OR REPLACE VIEW vw_ventas_mensuales AS
SELECT date_trunc('month', fecha)::DATE AS periodo, categoria,
       sum(facturas)::INT AS facturas, sum(venta_neta) AS venta_neta
  FROM ventas_diarias
 GROUP BY 1, 2
 ORDER BY 1 DESC, venta_neta DESC;

-- VA3 Ventas diarias (últimos 90 días)
CREATE OR REPLACE VIEW vw_ventas_diarias AS
SELECT fecha, categoria, facturas, renglones, venta_neta
  FROM ventas_diarias
 WHERE fecha >= (now() AT TIME ZONE 'America/Mexico_City')::DATE - 90
 ORDER BY fecha DESC, venta_neta DESC;

-- VA4 Cobranza mensual
CREATE OR REPLACE VIEW vw_cobranza_mensual AS
SELECT periodo, metodo, pagos, cobrado FROM cobranza_mensual ORDER BY periodo DESC, cobrado DESC;

-- VA5 KPI por cliente
CREATE OR REPLACE VIEW vw_kpi_clientes AS
SELECT k.id_cliente, c.cliente, k.segmento, k.facturas, k.facturado, k.cobrado, k.saldo,
       k.ticket_promedio, k.dias_promedio_cobro, k.calculado_en
  FROM kpi_clientes k JOIN dim_cliente c USING (id_cliente)
 ORDER BY k.facturado DESC;

-- VA6 Fotografías de antigüedad
CREATE OR REPLACE VIEW vw_snapshots AS
SELECT id_snapshot, fecha_corte, clientes, saldo_total, id_usuario, generado_en
  FROM snapshots_antiguedad ORDER BY fecha_corte DESC;

-- VA7 Detalle de una fotografía
CREATE OR REPLACE VIEW vw_snapshot_detalle AS
SELECT d.id_snapshot, s.fecha_corte, d.id_cliente, c.cliente, d.facturas, d.por_vencer, d.dias_1_30,
       d.dias_31_60, d.dias_61_90, d.mas_de_90, d.saldo_total
  FROM snapshot_antiguedad_detalle d
  JOIN snapshots_antiguedad s USING (id_snapshot)
  JOIN dim_cliente c USING (id_cliente)
 ORDER BY d.saldo_total DESC;

-- VA8 Bitácora de sincronizaciones (últimas 50)
CREATE OR REPLACE VIEW vw_sincronizaciones AS
SELECT id_sincronizacion, id_usuario, iniciado_en, terminado_en, estado, resumen, mensaje
  FROM sincronizaciones ORDER BY id_sincronizacion DESC LIMIT 50;

-- VA9 Variación de tarifas por categoría
CREATE OR REPLACE VIEW vw_tarifas_categoria AS
SELECT s.categoria, count(*) AS cambios,
       round(avg((t.precio_nuevo - t.precio_anterior) / t.precio_anterior * 100), 2) AS variacion_promedio_pct,
       max(t.fecha_cambio) AS ultimo_cambio
  FROM hechos_tarifa t JOIN dim_servicio s USING (id_servicio)
 GROUP BY s.categoria
 ORDER BY cambios DESC;

-- VA10 Cierres fiscales históricos
CREATE OR REPLACE VIEW vw_cierres AS
SELECT * FROM cierres_fiscales_hist ORDER BY periodo_inicio DESC, tipo;
