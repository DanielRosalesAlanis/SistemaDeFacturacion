"""Acceso a PostgreSQL: RDS 1 (transaccional, esquema facturacion) y
RDS 2 (analítica, esquema analitica; ver database/analitica/).

Reglas de esta capa:
- Sólo se escribe con CALL facturacion.sp_* y sólo se lee de vistas
  facturacion.vw_* (o de las funciones de reporte).
- Los nombres de procedimientos y vistas salen de listas fijas en este
  archivo; los valores del usuario viajan SIEMPRE como parámetros
  enlazados (%s), nunca concatenados: no hay inyección SQL posible.
- Cada operación corre en su propia transacción; si un SP lanza una
  excepción, PostgreSQL revierte todo.
"""
import json
import logging
import threading
from decimal import Decimal

from flask import current_app, g
from psycopg import errors as pgerr
from psycopg import sql
from psycopg.conninfo import make_conninfo
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb, set_json_loads
from psycopg_pool import ConnectionPool, PoolTimeout

log = logging.getLogger(__name__)

# Importes dentro de JSONB (comprobantes) como Decimal exacto, nunca float
set_json_loads(lambda texto: json.loads(texto, parse_float=Decimal))

# Firma de cada procedimiento que la aplicación puede llamar (sin los INOUT).
# sp_recalcular_totales y sp_contabilizar son internos y no se exponen.
SP_FIRMAS = {
    "sp_registrar_cliente": ("varchar", "varchar", "varchar", "varchar", "varchar", "varchar", "varchar"),
    "sp_registrar_servicio": ("int", "varchar", "varchar", "varchar", "numeric", "varchar"),
    "sp_asignar_caracteristica": ("int", "int", "varchar"),
    "sp_asignar_caracteristicas_masivo": ("jsonb",),
    "sp_actualizar_precio": ("int", "numeric", "int"),
    "sp_cambiar_estado_servicio": ("int", "boolean"),
    "sp_crear_factura": ("int", "int"),
    "sp_agregar_detalle": ("int", "int", "int", "numeric"),
    "sp_eliminar_detalle": ("int",),
    "sp_aplicar_descuentos": ("int",),
    "sp_emitir_factura": ("int", "int"),
    "sp_cancelar_factura": ("int", "int"),
    "sp_registrar_pago": ("int", "int", "numeric", "varchar", "int"),
    "sp_cancelar_pago": ("int", "int"),
    "sp_generar_comprobante": ("int",),
    "sp_cierre_fiscal": ("varchar", "date", "int"),
    "sp_registrar_tasa_impuesto": ("varchar", "varchar", "numeric", "date", "int"),
    "sp_registrar_usuario": ("int", "varchar", "varchar", "varchar", "int"),
    "sp_registrar_intento_acceso": ("int", "boolean"),
    "sp_depurar_borradores": ("int",),
}

VISTAS = {
    "vw_catalogo_servicios", "vw_ficha_servicio", "vw_facturas", "vw_ventas_categoria",
    "vw_cobranza_metodo", "vw_antiguedad_saldos", "vw_auditoria_tarifas", "vw_polizas",
    "vw_balanza", "vw_usuarios", "vw_impuestos", "vw_clientes", "vw_detalle_factura",
    "vw_pagos", "vw_metodos_pago", "vw_comprobantes", "vw_cierres_fiscales",
    "vw_caracteristicas", "vw_categorias", "vw_factura_impuestos", "vw_empleados", "vw_regimenes",
}


# RDS 2 · base analítica: SP que la app puede llamar y vistas que puede leer
SP_ANALITICA = {
    "sp_sincronizar_todo": ("int",),
    "sp_generar_snapshot_antiguedad": ("date", "int"),
    "sp_depurar_snapshots": ("int",),
    "sp_conciliar": (),
}

VISTAS_ANALITICA = {
    "vw_resumen", "vw_ventas_mensuales", "vw_ventas_diarias", "vw_cobranza_mensual", "vw_kpi_clientes",
    "vw_snapshots", "vw_snapshot_detalle", "vw_sincronizaciones", "vw_tarifas_categoria", "vw_cierres",
}


class ErrorNegocio(Exception):
    """Error que se muestra al usuario tal cual, con su código HTTP."""

    def __init__(self, mensaje: str, estado: int = 400):
        super().__init__(mensaje)
        self.mensaje = mensaje
        self.estado = estado


_pools: dict[str, ConnectionPool] = {}
_candado = threading.Lock()


def _obtener_pool(nombre: str) -> ConnectionPool:
    with _candado:
        if nombre not in _pools:
            if nombre == "analitica":
                datos = current_app.config.get("ANALITICA")
                if not datos or not datos.get("password"):
                    raise ErrorNegocio("La base analítica (RDS 2) no está configurada", 503)
                conninfo, timeout = make_conninfo(**{k: v for k, v in datos.items() if v}), 25000
            else:
                # conninfo vacío: libpq toma PGHOST, PGPASSWORD, PGSSLMODE... del entorno
                conninfo, timeout = "", 15000
            _pools[nombre] = ConnectionPool(
                conninfo=conninfo,
                min_size=1,
                max_size=current_app.config["POOL_MAX"],
                # UTC fijo: así se guardan todas las fechas, sin importar el servidor
                kwargs={"autocommit": True, "options": f"-c statement_timeout={timeout} -c TimeZone=UTC"},
                name=nombre,
                open=True,
                timeout=15,
                # Lambda congela la función entre peticiones y la conexión puede
                # quedar cortada: se verifica cada una antes de entregarla.
                check=ConnectionPool.check_connection,
                max_idle=300,
            )
    return _pools[nombre]


def _tomar(nombre: str):
    try:
        return _obtener_pool(nombre).getconn()
    except PoolTimeout:
        # Instancia RDS detenida, security group o red: el detalle va a CloudWatch
        log.error("No hay conexión con la base %s (¿instancia RDS detenida o sin acceso de red?)", nombre)
        raise ErrorNegocio("La base de datos no responde; intenta más tarde", 503) from None


def conexion():
    fija = current_app.config.get("CONEXION_FIJA")      # sólo en pruebas automatizadas
    if fija is not None:
        return fija
    if "db" not in g:
        g.db = _tomar("facturacion")
    return g.db


def conexion_analitica():
    fija = current_app.config.get("CONEXION_ANALITICA_FIJA")   # sólo en pruebas automatizadas
    if fija is not None:
        return fija
    if "db_analitica" not in g:
        g.db_analitica = _tomar("analitica")
    return g.db_analitica


def analitica_configurada() -> bool:
    if current_app.config.get("CONEXION_ANALITICA_FIJA") is not None:
        return True
    datos = current_app.config.get("ANALITICA")
    return bool(datos and datos.get("password"))


def liberar(_exc=None) -> None:
    for clave, nombre in (("db", "facturacion"), ("db_analitica", "analitica")):
        con = g.pop(clave, None)
        if con is not None and nombre in _pools:
            _pools[nombre].putconn(con)


def traducir(e: Exception) -> ErrorNegocio:
    if isinstance(e, pgerr.RaiseException):
        mensaje = e.diag.message_primary or "Operación rechazada"
        if mensaje.startswith("RN-"):
            return ErrorNegocio(mensaje, 422)
        if "no existe" in mensaje:
            return ErrorNegocio(mensaje, 404)
        return ErrorNegocio(mensaje, 400)
    if isinstance(e, pgerr.UniqueViolation):
        return ErrorNegocio("El registro ya existe", 409)
    if isinstance(e, pgerr.IntegrityError):
        return ErrorNegocio("Los datos no cumplen las restricciones de la base", 422)
    if isinstance(e, pgerr.DataError):
        return ErrorNegocio("Dato con formato o tamaño inválido", 400)
    if isinstance(e, pgerr.OperationalError):
        log.warning("Conexión con la base perdida: %s", e)
        return ErrorNegocio("Se perdió la conexión con la base de datos; intenta de nuevo", 503)
    codigo = getattr(e, "sqlstate", None) or "desconocido"
    # El SQLSTATE (p. ej. 42883 = función inexistente) sólo va al log de
    # CloudWatch; al cliente no se le dice qué motor ni qué falló.
    log.exception("Error de base de datos no previsto (SQLSTATE %s)", codigo)
    return ErrorNegocio("Error interno; intenta de nuevo más tarde", 500)


def _llamar(con, esquema: str, firmas: dict, nombre: str, args: tuple) -> dict:
    firma = firmas[nombre]
    if len(args) != len(firma):
        raise ValueError(f"{nombre} espera {len(firma)} parámetros")
    marcadores = sql.SQL(", ").join(sql.SQL("%s::" + tipo) for tipo in firma)
    consulta = sql.SQL("CALL {}.{}({})").format(sql.Identifier(esquema), sql.Identifier(nombre), marcadores)
    valores = [Jsonb(v) if t == "jsonb" else v for v, t in zip(args, firma)]
    try:
        with con.transaction(), con.cursor(row_factory=dict_row) as cur:
            cur.execute(consulta, valores)
            return (cur.fetchone() or {}) if cur.description else {}
    except pgerr.Error as e:
        raise traducir(e) from e


def llamar(nombre: str, *args) -> dict:
    """CALL facturacion.<nombre>(...) en RDS 1; devuelve los parámetros INOUT como dict."""
    return _llamar(conexion(), "facturacion", SP_FIRMAS, nombre, args)


def llamar_analitica(nombre: str, *args) -> dict:
    """CALL analitica.<nombre>(...) en RDS 2; devuelve los parámetros INOUT como dict."""
    return _llamar(conexion_analitica(), "analitica", SP_ANALITICA, nombre, args)


def _select_vista(esquema: str, vista: str, filtros: dict | None):
    consulta = sql.SQL("SELECT * FROM {}.{}").format(sql.Identifier(esquema), sql.Identifier(vista))
    filtros = {k: v for k, v in (filtros or {}).items() if v is not None}
    if filtros:
        consulta += sql.SQL(" WHERE ") + sql.SQL(" AND ").join(
            sql.SQL("{} = %s").format(sql.Identifier(c)) for c in filtros)
    return consulta, list(filtros.values())


def consultar(vista: str, filtros: dict | None = None, uno: bool = False):
    """SELECT * FROM facturacion.<vista> WHERE columna = %s AND ...  (RDS 1)"""
    if vista not in VISTAS:
        raise ValueError(f"Vista no permitida: {vista}")
    consulta, valores = _select_vista("facturacion", vista, filtros)
    return ejecutar_lectura(consulta, valores, uno)


def consultar_analitica(vista: str, filtros: dict | None = None, uno: bool = False):
    """SELECT * FROM analitica.<vista> WHERE columna = %s AND ...  (RDS 2)"""
    if vista not in VISTAS_ANALITICA:
        raise ValueError(f"Vista no permitida: {vista}")
    consulta, valores = _select_vista("analitica", vista, filtros)
    return ejecutar_lectura(consulta, valores, uno, con=conexion_analitica())


def ejecutar_lectura(consulta, parametros=(), uno: bool = False, con=None):
    """Lectura con SQL fijo definido en el código y parámetros enlazados."""
    con = con if con is not None else conexion()
    try:
        with con.transaction(), con.cursor(row_factory=dict_row) as cur:
            cur.execute(consulta, parametros)
            return cur.fetchone() if uno else cur.fetchall()
    except pgerr.Error as e:
        raise traducir(e) from e
