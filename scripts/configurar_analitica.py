"""Despliega y conecta la base analítica (RDS 2) con la transaccional (RDS 1).

Uso (desde la raíz del repositorio, con el .venv activo):
    python scripts/configurar_analitica.py                 # despliega / actualiza y prueba
    python scripts/configurar_analitica.py --forzar        # borra y recrea el esquema analitica
    python scripts/configurar_analitica.py --solo-pruebas  # sólo corre analitica/05_pruebas.sql
    python scripts/configurar_analitica.py --rotar-claves  # nuevas contraseñas de analitica_lector y app_analitica

Lee de .env:
    RDS 1 (como postgres):  PGHOST, PGPORT, PGDATABASE, PGUSER, PGPASSWORD, PGSSLMODE, PGSSLROOTCERT
    RDS 2 (como postgres):  ANALITICA_PGHOST, ANALITICA_PGPORT, ANALITICA_PGDATABASE,
                            ANALITICA_PGUSER, ANALITICA_PGPASSWORD

Qué hace:
  1. RDS 1: database/07_exportacion_analitica.sql (esquema exportacion + rol analitica_lector).
  2. RDS 2: database/analitica/01 (sólo si no existe o con --forzar), 02 y 04.
  3. Interconexión (equivalente a analitica/03_conexion.sql): postgres_fdw hacia la IP
     privada de RDS 1 (se consulta con inet_server_addr() en cada ejecución).
     La contraseña de analitica_lector se genera aquí, aleatoria, y NUNCA se imprime:
     en RDS 1 se envía ya convertida en verificador SCRAM-SHA-256 y en RDS 2 queda
     sólo dentro del USER MAPPING (visible únicamente para su dueño).
  4. Contraseña de app_analitica (usuario de la Lambda): se genera la primera vez
     (o con --rotar-claves) y se escribe en build/variables_lambda_analitica.txt
     (build/ está en .gitignore) para pegarla en las variables de la función.
  5. Primera sincronización y pruebas (analitica/05_pruebas.sql →
     database/analitica/resultado_pruebas.txt).
"""
import argparse
import base64
import hashlib
import hmac
import os
import secrets
import sys
from pathlib import Path

import psycopg
from psycopg import sql

RAIZ = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(RAIZ / "src"))
from app.config import cargar_entorno  # noqa: E402

DB = RAIZ / "database"
# scripts/aws/desplegar_todo.py usa un archivo por cuenta de AWS para no pisar éste
VARIABLES = Path(os.environ.get("VARIABLES_LAMBDA_ANALITICA", RAIZ / "build" / "variables_lambda_analitica.txt"))


# --- Utilidades -----------------------------------------------------------------
def verificador_scram(clave: str, iteraciones: int = 4096) -> str:
    """Verificador SCRAM-SHA-256 como lo guarda PostgreSQL. Con él, ALTER ROLE
    ... PASSWORD nunca transporta la contraseña en claro (ni queda en logs)."""
    sal = secrets.token_bytes(16)
    salada = hashlib.pbkdf2_hmac("sha256", clave.encode(), sal, iteraciones)
    llave_cliente = hmac.new(salada, b"Client Key", hashlib.sha256).digest()
    llave_guardada = hashlib.sha256(llave_cliente).digest()
    llave_servidor = hmac.new(salada, b"Server Key", hashlib.sha256).digest()
    b64 = lambda b: base64.b64encode(b).decode()  # noqa: E731
    return f"SCRAM-SHA-256${iteraciones}:{b64(sal)}${b64(llave_guardada)}:{b64(llave_servidor)}"


def conectar(prefijo: str) -> psycopg.Connection:
    v = lambda k, d=None: os.environ.get(prefijo + k, d)  # noqa: E731
    faltan = [prefijo + k for k in ("PGHOST", "PGPASSWORD") if not v(k)]
    if faltan:
        sys.exit(f"Faltan en .env: {', '.join(faltan)} (ver .env.example)")
    return psycopg.connect(
        host=v("PGHOST"), port=v("PGPORT", "5432"), dbname=v("PGDATABASE"), user=v("PGUSER", "postgres"),
        password=v("PGPASSWORD"), sslmode=os.environ.get("PGSSLMODE", "verify-full"),
        sslrootcert=os.environ.get("PGSSLROOTCERT"), autocommit=True, connect_timeout=15,
        application_name="configurar_analitica")


def ejecutar_archivo(con: psycopg.Connection, archivo: Path, mostrar: bool = True) -> list[str]:
    """Ejecuta un .sql completo (sin las líneas de psql que empiezan con \\).
    Devuelve los NOTICE y muestra las tablas de resultados."""
    avisos: list[str] = []
    manejador = lambda d: avisos.append(d.message_primary or "")  # noqa: E731
    con.add_notice_handler(manejador)
    texto = "\n".join(l for l in archivo.read_text(encoding="utf-8").splitlines() if not l.lstrip().startswith("\\"))
    print(f"→ {archivo.relative_to(RAIZ).as_posix()}")
    with con.cursor() as cur:
        cur.execute(texto)
        while True:
            if mostrar and cur.description:
                columnas = [c.name for c in cur.description]
                filas = cur.fetchall()
                print("   " + " | ".join(columnas))
                for f in filas:
                    print("   " + " | ".join("" if x is None else str(x) for x in f))
            if not cur.nextset():
                break
    con.remove_notice_handler(manejador)
    return avisos


# --- Pasos ------------------------------------------------------------------------
def ip_privada(rds1) -> str:
    """IP privada de RDS 1 dentro de la VPC. Desde otra instancia RDS el endpoint
    público resuelve a la IP pública, y los security groups que se referencian
    entre sí sólo aplican al tráfico privado. Se consulta en cada ejecución (no
    se escribe en el código): si AWS la cambia, basta con volver a correr esto."""
    ip = rds1.execute("SELECT host(inet_server_addr())").fetchone()[0]
    if not ip or not ip.startswith(("10.", "172.", "192.168.")):
        sys.exit(f"RDS 1 no reportó una IP privada ({ip}); revisa la VPC")
    return ip


def preparar_rds1(rds1, clave_lector: str | None) -> None:
    ejecutar_archivo(rds1, DB / "07_exportacion_analitica.sql")
    if clave_lector:
        rds1.execute(sql.SQL("ALTER ROLE analitica_lector PASSWORD {}").format(
            sql.Literal(verificador_scram(clave_lector))))
        print("   contraseña de analitica_lector actualizada (no se muestra)")


def preparar_rds2(rds2, forzar: bool, clave_lector: str | None, host_rds1: str) -> None:
    existe = rds2.execute("SELECT to_regnamespace('analitica') IS NOT NULL").fetchone()[0]
    if existe and not forzar:
        print("   el esquema analitica ya existe: se conserva (usa --forzar para recrearlo)")
    else:
        ejecutar_archivo(rds2, DB / "analitica" / "01_esquema.sql")
    ejecutar_archivo(rds2, DB / "analitica" / "02_procedimientos.sql")

    hay_servidor = rds2.execute("SELECT count(*) FROM pg_foreign_server WHERE srvname = 'srv_transaccional'").fetchone()[0]
    if clave_lector or not hay_servidor:
        if not clave_lector:
            sys.exit("No existe la conexión a RDS 1 y no hay contraseña nueva: corre con --rotar-claves")
        print("→ interconexión postgres_fdw (equivalente a analitica/03_conexion.sql)")
        rds2.execute("CREATE EXTENSION IF NOT EXISTS postgres_fdw")
        rds2.execute("DROP SERVER IF EXISTS srv_transaccional CASCADE")
        rds2.execute(sql.SQL(
            "CREATE SERVER srv_transaccional FOREIGN DATA WRAPPER postgres_fdw OPTIONS ("
            "host {}, port '5432', dbname 'billing', sslmode 'require', fetch_size '2000', "
            "application_name 'billing_analitica_fdw')").format(sql.Literal(host_rds1)))
        rds2.execute(sql.SQL("CREATE USER MAPPING FOR postgres SERVER srv_transaccional "
                             "OPTIONS (user 'analitica_lector', password {})").format(sql.Literal(clave_lector)))
        rds2.execute("DROP SCHEMA IF EXISTS origen CASCADE")
        rds2.execute("CREATE SCHEMA origen")
        rds2.execute("REVOKE ALL ON SCHEMA origen FROM PUBLIC")
    else:
        print("→ interconexión existente: se actualiza la IP y se reimportan las tablas foráneas")
        rds2.execute(sql.SQL("ALTER SERVER srv_transaccional OPTIONS (SET host {})").format(sql.Literal(host_rds1)))
        rds2.execute("DROP SCHEMA IF EXISTS origen CASCADE")
        rds2.execute("CREATE SCHEMA origen")
        rds2.execute("REVOKE ALL ON SCHEMA origen FROM PUBLIC")
    rds2.execute("IMPORT FOREIGN SCHEMA exportacion FROM SERVER srv_transaccional INTO origen")
    n = rds2.execute("SELECT count(*) FROM origen.ex_facturas").fetchone()[0]
    print(f"   RDS 2 lee RDS 1: {n} facturas visibles por postgres_fdw")

    ejecutar_archivo(rds2, DB / "analitica" / "04_usuario_aplicacion.sql")


def clave_app(rds2, rotar: bool) -> None:
    if VARIABLES.exists() and not rotar:
        print(f"   app_analitica conserva su contraseña ({VARIABLES.relative_to(RAIZ).as_posix()})")
        return
    clave = secrets.token_urlsafe(32)
    rds2.execute(sql.SQL("ALTER ROLE app_analitica PASSWORD {}").format(sql.Literal(verificador_scram(clave))))
    VARIABLES.parent.mkdir(exist_ok=True)
    VARIABLES.write_text(
        "# Variables NUEVAS de la Lambda facturacion-app para la base analítica (RDS 2).\n"
        "# NO subir a git (build/ está ignorado). Pégalas en Configuration → Environment variables\n"
        "# Consérvalo: si se borra, la siguiente ejecución genera otra contraseña.\n"
        f"ANALITICA_PGHOST={os.environ['ANALITICA_PGHOST']}\n"
        f"ANALITICA_PGPORT={os.environ.get('ANALITICA_PGPORT', '5432')}\n"
        f"ANALITICA_PGDATABASE={os.environ.get('ANALITICA_PGDATABASE', 'billing_analitica')}\n"
        "ANALITICA_PGUSER=app_analitica\n"
        f"ANALITICA_PGPASSWORD={clave}\n", encoding="utf-8")
    print(f"   contraseña nueva de app_analitica en {VARIABLES.relative_to(RAIZ).as_posix()} (no se muestra)")


def sincronizar(rds2) -> None:
    r = rds2.execute("CALL analitica.sp_sincronizar_todo(NULL, NULL, NULL)").fetchone()
    print(f"→ sincronización #{r[0]}: {r[1]}")


def pruebas(rds2) -> bool:
    avisos = ejecutar_archivo(rds2, DB / "analitica" / "05_pruebas.sql")
    ok = [a for a in avisos if a.startswith("OK")]
    fallas = [a for a in avisos if a.startswith("FALLA")]
    for a in avisos:
        print("   NOTICE: " + a)
    resumen = f"{len(ok)} OK, {len(fallas)} fallas"
    (DB / "analitica" / "resultado_pruebas.txt").write_text(
        "Pruebas de la base analítica (RDS 2) — database/analitica/05_pruebas.sql\n"
        + "\n".join("NOTICE:  " + a for a in avisos) + f"\n\nResultado: {resumen}\n", encoding="utf-8")
    print(f"Resultado: {resumen}")
    return not fallas


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--forzar", action="store_true", help="recrea el esquema analitica (borra sus datos)")
    p.add_argument("--solo-pruebas", action="store_true")
    p.add_argument("--rotar-claves", action="store_true", help="contraseñas nuevas para analitica_lector y app_analitica")
    a = p.parse_args()
    sys.stdout.reconfigure(encoding="utf-8")       # consola de Windows (cp1252)
    cargar_entorno()
    os.environ.setdefault("ANALITICA_PGDATABASE", "billing_analitica")

    with conectar("ANALITICA_") as rds2:
        if a.solo_pruebas:
            sys.exit(0 if pruebas(rds2) else 1)
        hay_servidor = rds2.execute(
            "SELECT count(*) FROM pg_foreign_server WHERE srvname = 'srv_transaccional'").fetchone()[0]
        clave_lector = secrets.token_urlsafe(32) if (a.rotar_claves or not hay_servidor) else None
        with conectar("") as rds1:
            preparar_rds1(rds1, clave_lector)
            host_rds1 = ip_privada(rds1)
        print(f"   RDS 1 en la VPC: {host_rds1}")
        preparar_rds2(rds2, a.forzar, clave_lector, host_rds1)
        clave_app(rds2, a.rotar_claves)
        sincronizar(rds2)
        sys.exit(0 if pruebas(rds2) else 1)


if __name__ == "__main__":
    main()
