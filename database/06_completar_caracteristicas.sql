-- =====================================================================
--  SISTEMA DE FACTURACIÓN DE SERVICIOS  ·  Modelo del Equipo 3
--  06_completar_caracteristicas.sql — los 100 servicios con las 50
--  características
--
--  Se corre DESPUÉS de 03_datos.sql (cargar_bd lo hace solo) o, sobre
--  una base ya cargada en RDS, por sí solo:
--      psql -h <endpoint> -U <admin> -d billing -f database/06_completar_caracteristicas.sql
--
--  Qué hace: 03_datos.sql asigna a cada servicio sus valores reales
--  (8 comunes + 3 a 5 de su categoría). Este script agrega a cada
--  servicio las características que le faltan, con un valor neutro
--  según el tipo de dato, para que los 100 servicios tengan las 50:
--      ENTERO / DECIMAL → 0        BOOLEANO → NO
--      TEXTO            → No aplica  FECHA  → 2027-12-31
--
--  · No sobrescribe ningún valor existente: sólo inserta lo que falta.
--  · Se puede correr las veces que se quiera (la segunda vez no hace nada).
--  · Usa el SP19 sp_asignar_caracteristicas_masivo, así que cada valor
--    pasa por la validación de tipo (RN-06) y todo se aplica o nada (RN-31).
-- =====================================================================

SET search_path TO facturacion;

DO $$
DECLARE
    v_asignaciones JSONB;
    v_total        INT;
BEGIN
    SELECT jsonb_agg(jsonb_build_object(
               'id_servicio',       s.id_servicio,
               'id_caracteristica', c.id_caracteristica,
               'valor', CASE c.tipo_dato
                            WHEN 'ENTERO'   THEN '0'
                            WHEN 'DECIMAL'  THEN '0'
                            WHEN 'BOOLEANO' THEN 'NO'
                            WHEN 'FECHA'    THEN '2027-12-31'
                            ELSE 'No aplica'
                        END)
           ORDER BY s.id_servicio, c.id_caracteristica)
      INTO v_asignaciones
      FROM servicios s
     CROSS JOIN caracteristicas c
     WHERE NOT EXISTS (SELECT 1 FROM servicio_caracteristicas sc
                        WHERE sc.id_servicio = s.id_servicio
                          AND sc.id_caracteristica = c.id_caracteristica);

    IF v_asignaciones IS NULL THEN
        RAISE NOTICE 'Todos los servicios ya tienen las % características; no hay nada que agregar',
                     (SELECT count(*) FROM caracteristicas);
        RETURN;
    END IF;

    CALL sp_asignar_caracteristicas_masivo(v_asignaciones, v_total);
    RAISE NOTICE 'Se agregaron % valores; servicio_caracteristicas tiene ahora % filas',
                 v_total, (SELECT count(*) FROM servicio_caracteristicas);
END $$;

-- Comprobación: debe dar 100 servicios, todos con 50 características
SELECT count(*)                     AS servicios,
       min(n)                       AS minimo_por_servicio,
       max(n)                       AS maximo_por_servicio,
       sum(n)                       AS valores_totales
  FROM (SELECT s.id_servicio, count(sc.id_caracteristica) AS n
          FROM servicios s
          LEFT JOIN servicio_caracteristicas sc USING (id_servicio)
         GROUP BY s.id_servicio) t;
