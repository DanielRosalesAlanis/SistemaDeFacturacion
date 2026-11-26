"""Las pruebas usan la base real (la de .env) dentro de una transacción que
se revierte al final de cada prueba: no dejan datos."""
import os
import sys
from pathlib import Path

import psycopg
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from app import create_app                  # noqa: E402
from app.config import cargar_entorno        # noqa: E402
from app.seguridad import emitir_token       # noqa: E402

CUENTAS = {  # usuario: (id_usuario, id_empleado, rol, nombre)
    "laura.mendez": (1, 1, "Gerente", "Laura Méndez Ríos"),
    "ana.torres": (2, 2, "Facturista", "Ana Torres Vega"),
    "carlos.ruiz": (3, 3, "Cajero", "Carlos Ruiz Pineda"),
    "diego.salas": (4, 4, "Auxiliar", "Diego Salas Ortega"),
}
# En RDS las cuentas de demo tienen otra contraseña (scripts/cambiar_contrasenas_demo.py);
# va en CONTRASENA_DEMO de .env. Demo2026! sólo sirve en una base recién cargada.
cargar_entorno()
CONTRASENA_DEMO = os.environ.get("CONTRASENA_DEMO") or "Demo2026!"


@pytest.fixture(scope="session")
def conexion_sesion():
    cargar_entorno()
    con = psycopg.connect("", autocommit=False, options="-c TimeZone=UTC")
    yield con
    con.rollback()
    con.close()


@pytest.fixture
def conexion(conexion_sesion):
    conexion_sesion.execute("SELECT 1")      # abre la transacción externa de la prueba
    yield conexion_sesion
    conexion_sesion.rollback()               # deshace todo lo que hizo la prueba


REAJUSTAR_SECUENCIAS = """
SELECT setval(pg_get_serial_sequence('analitica.sincronizaciones', 'id_sincronizacion'),
              coalesce((SELECT max(id_sincronizacion) FROM analitica.sincronizaciones), 0) + 1, false),
       setval(pg_get_serial_sequence('analitica.snapshots_antiguedad', 'id_snapshot'),
              coalesce((SELECT max(id_snapshot) FROM analitica.snapshots_antiguedad), 0) + 1, false)"""


@pytest.fixture(scope="session")
def conexion_analitica_sesion():
    """RDS 2 (base analítica). Si .env no la define, sus pruebas se omiten."""
    from app.config import analitica
    datos = analitica()
    if not datos or not datos["password"]:
        yield None
        return
    con = psycopg.connect(**{k: v for k, v in datos.items() if v}, autocommit=False, options="-c TimeZone=UTC")
    yield con
    con.rollback()
    con.close()


@pytest.fixture
def conexion_analitica(conexion_analitica_sesion):
    if conexion_analitica_sesion is None:
        yield None
        return
    conexion_analitica_sesion.execute("SELECT 1")
    yield conexion_analitica_sesion
    conexion_analitica_sesion.rollback()
    # El rollback no regresa las secuencias: se reajustan para que las pruebas
    # no dejen saltos en la numeración real (sincronizaciones y fotografías)
    conexion_analitica_sesion.execute(REAJUSTAR_SECUENCIAS)
    conexion_analitica_sesion.commit()


@pytest.fixture
def app(conexion, conexion_analitica):
    return create_app({"TESTING": True, "CONEXION_FIJA": conexion, "COOKIE_SEGURA": False,
                       "CONEXION_ANALITICA_FIJA": conexion_analitica})


@pytest.fixture
def con_analitica(conexion_analitica):
    if conexion_analitica is None:
        pytest.skip("RDS 2 no configurada en .env (ANALITICA_PGHOST / ANALITICA_PGPASSWORD)")
    return conexion_analitica


@pytest.fixture
def cliente(app):
    return app.test_client()


@pytest.fixture
def token(app):
    """token('ana.torres') → JWT firmado sin pasar por bcrypt (más rápido)."""
    def _token(usuario: str) -> dict:
        id_usuario, id_empleado, rol, nombre = CUENTAS[usuario]
        with app.app_context():
            jwt, _ = emitir_token({"id_usuario": id_usuario, "id_empleado": id_empleado, "rol": rol,
                                   "nombre": nombre, "usuario": usuario})
        return {"Authorization": f"Bearer {jwt}"}
    return _token


@pytest.fixture
def sesion_web(cliente):
    """Inicia sesión por el formulario y devuelve el cliente con su cookie."""
    def _entrar(usuario: str):
        r = cliente.post("/login", data={"usuario": usuario, "contrasena": CONTRASENA_DEMO})
        assert r.status_code == 302, r.data
        return cliente
    return _entrar
