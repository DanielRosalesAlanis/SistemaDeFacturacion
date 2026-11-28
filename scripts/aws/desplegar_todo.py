"""Despliega el Sistema de Facturación COMPLETO en una cuenta de AWS Academy Learner Lab.

Sirve para mudar el proyecto a la cuenta de otro integrante (por ejemplo, si se
acaban los créditos) o para recrearlo desde cero. Crea o reutiliza:

  red       security groups secg-db-facturacion, secg-db-analitica, secg-lambda-facturacion
            (sin 0.0.0.0/0) y el endpoint Gateway de DynamoDB en la VPC por omisión
  RDS 1     db-billing-postgres   · base billing            · db.t3.micro · 20 GiB gp2
  RDS 2     db-billing-analitica  · base billing_analitica  · db.t3.micro · 20 GiB gp2
  DynamoDB  facturacion-eventos (On-Demand, 2 GSI) desde database/dynamodb/eventos_auditoria.json
  bases     01 → 02 → 03 → 06 → 05 en RDS 1 y scripts/configurar_analitica.py (RDS 2 + postgres_fdw)
  Lambda    facturacion-app · Python 3.12 · 256 MB · 30 s · rol LabRole · en la VPC
  API       facturacion-api (HTTP API, stage $default, 50 req/s) → Lambda

Uso, desde la raíz del repositorio y con el .venv activo:
  1. Learner Lab → Start Lab → "AWS Details" → "AWS CLI: Show". Copia ese bloque en
     C:\\Users\\<tú>\\.aws\\credentials (Windows) o ~/.aws/credentials (macOS/Linux).
     Son credenciales TEMPORALES: si la sesión del lab vence, cópialas otra vez.
  2. python scripts/aws/desplegar_todo.py                 # despliega (tarda unos 20 min)
     python scripts/aws/desplegar_todo.py --solo-revisar  # sólo muestra qué hay y qué falta
  3. Cambia el destino del vercel.json por la URL que se imprime al final.

Se puede correr las veces que haga falta: cada paso revisa si su recurso ya
existe y sólo crea lo que falta, así que si algo se interrumpe (credenciales
vencidas, red) basta con volver a correrlo.

Secretos: las contraseñas maestras, la de app_facturacion y el JWT_SECRETO se
generan aquí al azar, NO se imprimen y se guardan sólo en
build/cuentas/<cuenta>/.env (build/ está en .gitignore) y en la Lambda.
Con ese archivo puedes correr la app local contra esa cuenta:
  ARCHIVO_ENV=build/cuentas/<cuenta>/.env flask --app src/wsgi.py run
"""
import argparse
import importlib.util
import json
import os
import secrets
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

import boto3
from botocore.exceptions import ClientError, NoCredentialsError

RAIZ = Path(__file__).resolve().parents[2]
REGION = "us-east-1"
N = {
    "rds1": "db-billing-postgres", "rds2": "db-billing-analitica",
    "sg_db1": "secg-db-facturacion", "sg_db2": "secg-db-analitica", "sg_lambda": "secg-lambda-facturacion",
    "subredes": "facturacion-subredes", "tabla": "facturacion-eventos",
    "funcion": "facturacion-app", "api": "facturacion-api",
}
ETIQUETAS = [{"Key": "Proyecto", "Value": "Facturacion-Equipo3"}]
CERT = RAIZ / "certs" / "global-bundle.pem"
ZIP = RAIZ / "build" / "facturacion_lambda.zip"
# Lambda no tiene capacidad en esta zona de us-east-1: sus subredes se excluyen
ZONAS_SIN_LAMBDA = {"use1-az3"}


def paso(texto: str) -> None:
    print(f"\n▶ {texto}", flush=True)


def ok(texto: str) -> None:
    print(f"  ✓ {texto}", flush=True)


def _cargar_configurar():
    """Reutiliza utilidades de scripts/configurar_analitica.py (SCRAM y ejecución de .sql)."""
    spec = importlib.util.spec_from_file_location("configurar_analitica", RAIZ / "scripts" / "configurar_analitica.py")
    modulo = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(modulo)
    return modulo


class Despliegue:
    def __init__(self, sesion: boto3.Session, solo_revisar: bool = False):
        self.s = sesion
        self.solo_revisar = solo_revisar
        c = lambda nombre: sesion.client(nombre, region_name=REGION)  # noqa: E731
        self.sts, self.ec2, self.rds, self.ddb = c("sts"), c("ec2"), c("rds"), c("dynamodb")
        self.lam, self.apigw = c("lambda"), c("apigatewayv2")
        self.cuenta = self.sts.get_caller_identity()["Account"]
        self.dir = RAIZ / "build" / "cuentas" / self.cuenta
        self.env_archivo = self.dir / ".env"

    # --- Secretos de la cuenta (se generan una vez y se reutilizan) -------------------------
    def secretos(self) -> dict:
        datos = {}
        if self.env_archivo.exists():
            for linea in self.env_archivo.read_text(encoding="utf-8").splitlines():
                if "=" in linea and not linea.startswith("#"):
                    k, v = linea.split("=", 1)
                    datos[k] = v
        nuevos = {
            "PGPASSWORD": lambda: secrets.token_urlsafe(24),             # maestra de RDS 1
            "ANALITICA_PGPASSWORD": lambda: secrets.token_urlsafe(24),   # maestra de RDS 2
            "APP_FACTURACION_PASSWORD": lambda: secrets.token_urlsafe(32),
            "JWT_SECRETO": lambda: secrets.token_urlsafe(48),
        }
        for k, generar in nuevos.items():
            if not datos.get(k):
                datos[k] = generar()
        return datos

    def guardar_env(self, datos: dict) -> None:
        self.dir.mkdir(parents=True, exist_ok=True)
        orden = ["PGHOST", "PGPORT", "PGDATABASE", "PGUSER", "PGPASSWORD", "PGSSLMODE", "PGSSLROOTCERT",
                 "ANALITICA_PGHOST", "ANALITICA_PGPORT", "ANALITICA_PGDATABASE", "ANALITICA_PGUSER",
                 "ANALITICA_PGPASSWORD", "JWT_SECRETO", "JWT_MINUTOS", "COOKIE_SEGURA", "DDB_TABLA_EVENTOS",
                 "AWS_REGION", "APP_FACTURACION_PASSWORD", "CONTRASENA_DEMO"]
        lineas = [f"# Cuenta AWS {self.cuenta} · generado por scripts/aws/desplegar_todo.py · NO subir a git"]
        lineas += [f"{k}={datos.get(k, '')}" for k in orden]
        self.env_archivo.write_text("\n".join(lineas) + "\n", encoding="utf-8")

    # --- Red ---------------------------------------------------------------------------------
    def red(self) -> tuple[str, list[dict], list[str]]:
        vpcs = self.ec2.describe_vpcs(Filters=[{"Name": "is-default", "Values": ["true"]}])["Vpcs"]
        if not vpcs:
            sys.exit("La cuenta no tiene VPC por omisión (el Learner Lab normalmente sí la trae).")
        vpc = vpcs[0]["VpcId"]
        subredes = self.ec2.describe_subnets(Filters=[{"Name": "vpc-id", "Values": [vpc]}])["Subnets"]
        tablas = [t["RouteTableId"] for t in self.ec2.describe_route_tables(
            Filters=[{"Name": "vpc-id", "Values": [vpc]}])["RouteTables"]]
        ok(f"VPC por omisión {vpc} · {len(subredes)} subredes")
        return vpc, subredes, tablas

    def sg(self, nombre: str, descripcion: str, vpc: str) -> str | None:
        hay = self.ec2.describe_security_groups(Filters=[{"Name": "group-name", "Values": [nombre]},
                                                         {"Name": "vpc-id", "Values": [vpc]}])["SecurityGroups"]
        if hay:
            ok(f"{nombre} ya existe ({hay[0]['GroupId']})")
            return hay[0]["GroupId"]
        if self.solo_revisar:
            print(f"  · falta {nombre}")
            return None
        gid = self.ec2.create_security_group(GroupName=nombre, Description=descripcion, VpcId=vpc,
                                             TagSpecifications=[{"ResourceType": "security-group",
                                                                 "Tags": ETIQUETAS}])["GroupId"]
        ok(f"{nombre} creado ({gid})")
        return gid

    def regla(self, sg: str, descripcion: str, origen_sg: str | None = None, cidr: str | None = None) -> None:
        permiso = {"IpProtocol": "tcp", "FromPort": 5432, "ToPort": 5432}
        if origen_sg:
            permiso["UserIdGroupPairs"] = [{"GroupId": origen_sg, "Description": descripcion}]
        else:
            permiso["IpRanges"] = [{"CidrIp": cidr, "Description": descripcion}]
        try:
            self.ec2.authorize_security_group_ingress(GroupId=sg, IpPermissions=[permiso])
            ok(f"regla 5432 ← {origen_sg or cidr} en {sg}")
        except ClientError as e:
            if e.response["Error"]["Code"] != "InvalidPermission.Duplicate":
                raise

    def endpoint_dynamodb(self, vpc: str, tablas: list[str]) -> None:
        servicio = f"com.amazonaws.{REGION}.dynamodb"
        hay = self.ec2.describe_vpc_endpoints(Filters=[{"Name": "vpc-id", "Values": [vpc]},
                                                       {"Name": "service-name", "Values": [servicio]}])["VpcEndpoints"]
        if hay:
            ok(f"endpoint de DynamoDB ya existe ({hay[0]['VpcEndpointId']})")
            return
        if self.solo_revisar:
            print("  · falta el endpoint Gateway de DynamoDB")
            return
        e = self.ec2.create_vpc_endpoint(VpcId=vpc, ServiceName=servicio, VpcEndpointType="Gateway",
                                         RouteTableIds=tablas)["VpcEndpoint"]
        ok(f"endpoint Gateway de DynamoDB creado ({e['VpcEndpointId']}, sin costo)")

    # --- RDS ---------------------------------------------------------------------------------
    def version_postgres(self) -> str:
        """18.3 (la que se probó); si ya no existe, la más nueva de 18, 17 o 16."""
        versiones = [v["EngineVersion"]
                     for pagina in self.rds.get_paginator("describe_db_engine_versions").paginate(Engine="postgres")
                     for v in pagina["DBEngineVersions"]]
        if "18.3" in versiones:
            return "18.3"
        for mayor in ("18.", "17.", "16."):
            candidatas = sorted((v for v in versiones if v.startswith(mayor)),
                                key=lambda v: [int(x) for x in v.split(".") if x.isdigit()])
            if candidatas:
                return candidatas[-1]
        sys.exit("No hay una versión de PostgreSQL 16 o superior disponible en RDS.")

    def grupo_subredes(self, subredes: list[dict]) -> str:
        try:
            self.rds.describe_db_subnet_groups(DBSubnetGroupName=N["subredes"])
            return N["subredes"]
        except ClientError as e:
            if e.response["Error"]["Code"] != "DBSubnetGroupNotFoundFault":
                raise
        if self.solo_revisar:
            return N["subredes"]
        try:
            self.rds.create_db_subnet_group(DBSubnetGroupName=N["subredes"],
                                            SubnetIds=[s["SubnetId"] for s in subredes],
                                            DBSubnetGroupDescription="Subredes de la VPC por omision (facturacion)",
                                            Tags=ETIQUETAS)
        except ClientError as e:
            if e.response["Error"]["Code"] not in ("AccessDenied", "AccessDeniedException"):
                raise
            # El laboratorio no deja crear grupos: se usa el que RDS tiene para la VPC por omisión
            vpc = subredes[0]["VpcId"]
            grupos = [g["DBSubnetGroupName"] for g in self.rds.describe_db_subnet_groups()["DBSubnetGroups"]
                      if g["VpcId"] == vpc]
            if not grupos:
                raise
            ok(f"se usa el grupo de subredes existente {grupos[0]}")
            return grupos[0]
        ok(f"grupo de subredes {N['subredes']} creado")
        return N["subredes"]

    def instancia(self, ident: str) -> dict | None:
        try:
            return self.rds.describe_db_instances(DBInstanceIdentifier=ident)["DBInstances"][0]
        except ClientError as e:
            if e.response["Error"]["Code"] == "DBInstanceNotFound":
                return None
            raise

    def crear_rds(self, ident: str, base: str, sg: str, clave: str, grupo: str, version: str, rol: str) -> None:
        actual = self.instancia(ident)
        if actual:
            ok(f"{ident} ya existe ({actual['DBInstanceStatus']})")
            if actual["DBInstanceStatus"] == "stopped" and not self.solo_revisar:
                self.rds.start_db_instance(DBInstanceIdentifier=ident)
                ok(f"{ident} estaba detenida: se está encendiendo")
            return
        if self.solo_revisar:
            print(f"  · falta {ident}")
            return
        self.rds.create_db_instance(
            DBInstanceIdentifier=ident, DBName=base, Engine="postgres", EngineVersion=version,
            DBInstanceClass="db.t3.micro", AllocatedStorage=20, StorageType="gp2",
            MasterUsername="postgres", MasterUserPassword=clave, VpcSecurityGroupIds=[sg],
            DBSubnetGroupName=grupo, PubliclyAccessible=True, MultiAZ=False, BackupRetentionPeriod=1,
            StorageEncrypted=True, DeletionProtection=True, EnablePerformanceInsights=False,
            MonitoringInterval=0, Tags=ETIQUETAS + [{"Key": "Rol", "Value": rol}])
        ok(f"{ident} creándose (PostgreSQL {version}, db.t3.micro, 20 GiB gp2)")

    def esperar_rds(self, ident: str) -> str:
        print(f"  … esperando a {ident} (de 5 a 15 minutos)", flush=True)
        self.rds.get_waiter("db_instance_available").wait(DBInstanceIdentifier=ident,
                                                          WaiterConfig={"Delay": 30, "MaxAttempts": 60})
        host = self.instancia(ident)["Endpoint"]["Address"]
        ok(f"{ident} disponible: {host}")
        return host

    # --- DynamoDB ------------------------------------------------------------------------------
    def dynamodb(self) -> None:
        try:
            self.ddb.describe_table(TableName=N["tabla"])
            ok(f"tabla {N['tabla']} ya existe")
            return
        except ClientError as e:
            if e.response["Error"]["Code"] != "ResourceNotFoundException":
                raise
        if self.solo_revisar:
            print(f"  · falta la tabla {N['tabla']}")
            return
        esquema = json.loads((RAIZ / "database" / "dynamodb" / "eventos_auditoria.json").read_text(encoding="utf-8"))
        self.ddb.create_table(**esquema)
        self.ddb.get_waiter("table_exists").wait(TableName=N["tabla"])
        ok(f"tabla {N['tabla']} creada (On-Demand, GSI por_usuario y por_tipo)")

    # --- Bases de datos ------------------------------------------------------------------------
    def cargar_bases(self, env: dict) -> None:
        import psycopg
        from psycopg import sql
        conf = _cargar_configurar()
        con = psycopg.connect(host=env["PGHOST"], dbname="billing", user="postgres", password=env["PGPASSWORD"],
                              sslmode="verify-full", sslrootcert=str(CERT), autocommit=True, connect_timeout=20)
        with con:
            existe = con.execute("SELECT to_regnamespace('facturacion') IS NOT NULL").fetchone()[0]
            if existe:
                ok("RDS 1 ya tiene el esquema facturacion: se conservan sus datos")
            else:
                for archivo in ("01_esquema.sql", "02_procedimientos.sql", "03_datos.sql",
                                "06_completar_caracteristicas.sql"):
                    conf.ejecutar_archivo(con, RAIZ / "database" / archivo, mostrar=False)
                ok("RDS 1 cargada: esquema, procedimientos, catálogos y 100 servicios × 50 características")
            conf.ejecutar_archivo(con, RAIZ / "database" / "05_usuario_aplicacion.sql", mostrar=False)
            con.execute(sql.SQL("ALTER ROLE app_facturacion PASSWORD {}").format(
                sql.Literal(conf.verificador_scram(env["APP_FACTURACION_PASSWORD"]))))
            ok("usuario app_facturacion con mínimo privilegio (contraseña nueva, no se muestra)")

        print("  … RDS 2 e interconexión con scripts/configurar_analitica.py", flush=True)
        variables = self.dir / "variables_lambda_analitica.txt"
        r = subprocess.run([sys.executable, str(RAIZ / "scripts" / "configurar_analitica.py"), "--rotar-claves"],
                           cwd=RAIZ, capture_output=True, text=True, encoding="utf-8",
                           env={**os.environ, "ARCHIVO_ENV": str(self.env_archivo),
                                "VARIABLES_LAMBDA_ANALITICA": str(variables), "PYTHONIOENCODING": "utf-8"})
        resultado = [l for l in r.stdout.splitlines() if l.startswith(("Resultado", "→ sincronización", "   RDS"))]
        for l in resultado:
            print("   " + l.strip())
        if r.returncode != 0:
            print(r.stdout[-2000:], r.stderr[-2000:])
            sys.exit("Falló la configuración de RDS 2 (arriba está el detalle).")
        for linea in variables.read_text(encoding="utf-8").splitlines():
            if linea.startswith("ANALITICA_PGPASSWORD="):
                env["APP_ANALITICA_PASSWORD"] = linea.split("=", 1)[1]
        ok("RDS 2 cargada, conectada a RDS 1 y probada")

    # --- Lambda --------------------------------------------------------------------------------
    def variables_lambda(self, env: dict) -> dict:
        return {
            "PGHOST": env["PGHOST"], "PGPORT": "5432", "PGDATABASE": "billing", "PGUSER": "app_facturacion",
            "PGPASSWORD": env["APP_FACTURACION_PASSWORD"], "PGSSLMODE": "verify-full",
            "PGSSLROOTCERT": "/var/task/certs/global-bundle.pem", "JWT_SECRETO": env["JWT_SECRETO"],
            "JWT_MINUTOS": "60", "COOKIE_SEGURA": "true", "DDB_TABLA_EVENTOS": N["tabla"],
            "ANALITICA_PGHOST": env["ANALITICA_PGHOST"], "ANALITICA_PGPORT": "5432",
            "ANALITICA_PGDATABASE": "billing_analitica", "ANALITICA_PGUSER": "app_analitica",
            "ANALITICA_PGPASSWORD": env["APP_ANALITICA_PASSWORD"],
        }

    def subredes_lambda(self, subredes: list[dict]) -> list[str]:
        return [s["SubnetId"] for s in subredes if s.get("AvailabilityZoneId") not in ZONAS_SIN_LAMBDA][:3]

    def funcion(self, zip_bytes: bytes, variables: dict, subredes: list[str], sg_lambda: str) -> str:
        config = dict(Runtime="python3.12", Handler="lambda_handler.handler", MemorySize=256, Timeout=30,
                      Environment={"Variables": variables},
                      VpcConfig={"SubnetIds": subredes, "SecurityGroupIds": [sg_lambda]})
        try:
            arn = self.lam.get_function(FunctionName=N["funcion"])["Configuration"]["FunctionArn"]
            self.lam.update_function_code(FunctionName=N["funcion"], ZipFile=zip_bytes)
            self.lam.get_waiter("function_updated_v2").wait(FunctionName=N["funcion"])
            self.lam.update_function_configuration(FunctionName=N["funcion"], **config)
            self.lam.get_waiter("function_updated_v2").wait(FunctionName=N["funcion"])
            ok(f"{N['funcion']} actualizada (código y variables)")
            return arn
        except ClientError as e:
            if e.response["Error"]["Code"] != "ResourceNotFoundException":
                raise
        rol = f"arn:aws:iam::{self.cuenta}:role/LabRole"
        arn = self.lam.create_function(FunctionName=N["funcion"], Role=rol, Code={"ZipFile": zip_bytes},
                                       Architectures=["x86_64"], Tags={"Proyecto": "Facturacion-Equipo3"},
                                       **config)["FunctionArn"]
        print("  … esperando a que la Lambda quede activa en la VPC (1 a 3 minutos)", flush=True)
        self.lam.get_waiter("function_active_v2").wait(FunctionName=N["funcion"])
        ok(f"{N['funcion']} creada con el rol LabRole (256 MB, 30 s)")
        return arn

    # --- API Gateway ---------------------------------------------------------------------------
    def api(self, lambda_arn: str) -> str:
        apis = [a for a in self.apigw.get_apis()["Items"] if a["Name"] == N["api"]]
        if apis:
            api = apis[0]
            ok(f"{N['api']} ya existe ({api['ApiId']})")
        elif self.solo_revisar:
            print(f"  · falta {N['api']}")
            return ""
        else:
            # "Creación rápida": integración con la Lambda, ruta $default y stage $default con auto-deploy
            api = self.apigw.create_api(Name=N["api"], ProtocolType="HTTP", Target=lambda_arn, Tags={"Proyecto": "Facturacion-Equipo3"})
            ok(f"{N['api']} creada ({api['ApiId']})")
        if not self.solo_revisar:
            try:
                self.lam.add_permission(FunctionName=N["funcion"], StatementId="apigateway-facturacion-api",
                                        Action="lambda:InvokeFunction", Principal="apigateway.amazonaws.com",
                                        SourceArn=f"arn:aws:execute-api:{REGION}:{self.cuenta}:{api['ApiId']}/*")
            except ClientError as e:
                if e.response["Error"]["Code"] != "ResourceConflictException":
                    raise
            self.apigw.update_stage(ApiId=api["ApiId"], StageName="$default",
                                    DefaultRouteSettings={"ThrottlingBurstLimit": 100, "ThrottlingRateLimit": 50.0})
            ok("permiso de invocación y límite de 50 peticiones/s")
        return api["ApiEndpoint"]


def mi_ip() -> str:
    with urllib.request.urlopen("https://checkip.amazonaws.com", timeout=10) as r:
        return r.read().decode().strip()


def verificar(url: str) -> bool:
    print("  … esperando a que la API responda", flush=True)
    for _ in range(24):
        try:
            with urllib.request.urlopen(f"{url}/api/salud", timeout=30) as r:
                datos = json.loads(r.read())
            if datos.get("base_de_datos") == "conectada" and datos.get("base_analitica") == "conectada":
                ok(f"{url}/api/salud → {datos}")
                return True
        except Exception:                                                      # noqa: BLE001
            pass
        time.sleep(10)
    return False


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--solo-revisar", action="store_true", help="sólo muestra qué existe y qué falta; no crea nada")
    p.add_argument("--perfil", help="perfil de ~/.aws/credentials (por omisión, default)")
    p.add_argument("--sin-empaquetar", action="store_true", help="usa build/facturacion_lambda.zip tal como está")
    a = p.parse_args()
    sys.stdout.reconfigure(encoding="utf-8")

    try:
        d = Despliegue(boto3.Session(profile_name=a.perfil), a.solo_revisar)
    except (NoCredentialsError, ClientError) as e:
        sys.exit(f"Sin credenciales válidas de AWS ({e}). Copia de nuevo 'AWS CLI: Show' del Learner Lab "
                 "en ~/.aws/credentials (las del lab vencen al terminar la sesión).")
    print(f"Cuenta AWS {d.cuenta} · región {REGION}" + (" · SÓLO REVISAR" if a.solo_revisar else ""))
    if not CERT.exists():
        CERT.parent.mkdir(exist_ok=True)
        urllib.request.urlretrieve("https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem", CERT)

    paso("Red y security groups")
    vpc, subredes, tablas = d.red()
    sg_db1 = d.sg(N["sg_db1"], "RDS transaccional facturacion", vpc)
    sg_db2 = d.sg(N["sg_db2"], "RDS analitica facturacion", vpc)
    sg_lambda = d.sg(N["sg_lambda"], "Lambda facturacion-app hacia RDS", vpc)
    if not a.solo_revisar:
        ip = mi_ip()
        d.regla(sg_db1, "Lambda facturacion-app", origen_sg=sg_lambda)
        d.regla(sg_db1, "RDS analitica (postgres_fdw)", origen_sg=sg_db2)
        d.regla(sg_db1, "IPdelequipo", cidr=f"{ip}/32")
        d.regla(sg_db2, "Lambda facturacion-app", origen_sg=sg_lambda)
        d.regla(sg_db2, "IPdelequipo", cidr=f"{ip}/32")
    d.endpoint_dynamodb(vpc, tablas)

    paso("RDS (las dos instancias se crean en paralelo)")
    env = d.secretos()
    version = d.version_postgres()
    grupo = d.grupo_subredes(subredes)
    d.crear_rds(N["rds1"], "billing", sg_db1, env["PGPASSWORD"], grupo, version, "Transaccional")
    d.crear_rds(N["rds2"], "billing_analitica", sg_db2, env["ANALITICA_PGPASSWORD"], grupo, version, "Analitica")

    paso("DynamoDB")
    d.dynamodb()
    if a.solo_revisar:
        paso("Lambda y API")
        try:
            d.lam.get_function(FunctionName=N["funcion"])
            ok(f"{N['funcion']} existe")
        except ClientError:
            print(f"  · falta {N['funcion']}")
        d.api("")
        return

    env.update(PGHOST=d.esperar_rds(N["rds1"]), ANALITICA_PGHOST=d.esperar_rds(N["rds2"]),
               PGPORT="5432", PGDATABASE="billing", PGUSER="postgres", PGSSLMODE="verify-full",
               PGSSLROOTCERT=str(CERT), ANALITICA_PGPORT="5432", ANALITICA_PGDATABASE="billing_analitica",
               ANALITICA_PGUSER="postgres", JWT_MINUTOS="60", COOKIE_SEGURA="false",
               DDB_TABLA_EVENTOS=N["tabla"], AWS_REGION=REGION)
    d.guardar_env(env)
    ok(f"secretos de esta cuenta en {d.env_archivo.relative_to(RAIZ).as_posix()} (no se suben a git)")

    paso("Bases de datos")
    d.cargar_bases(env)

    paso("Lambda")
    if not a.sin_empaquetar or not ZIP.exists():
        subprocess.run([sys.executable, str(RAIZ / "scripts" / "empaquetar_lambda.py")], cwd=RAIZ, check=True)
    arn = d.funcion(ZIP.read_bytes(), d.variables_lambda(env), d.subredes_lambda(subredes), sg_lambda)

    paso("API Gateway")
    url = d.api(arn)

    paso("Verificación")
    listo = verificar(url)
    resumen = (f"# Despliegue en la cuenta {d.cuenta}\n\nURL de la API: {url}\n\n"
               "vercel.json del repositorio de Vercel:\n\n```json\n" + json.dumps({
                   "$schema": "https://openapi.vercel.sh/vercel.json",
                   "rewrites": [{"source": "/", "destination": f"{url}/"},
                                {"source": "/:ruta*", "destination": f"{url}/:ruta*"}]}, indent=2, ensure_ascii=False)
               + "\n```\n\nPasos que faltan:\n"
               "1. Cambiar la contraseña de las 4 cuentas de demo (en la base nueva es la publicada en el repo):\n"
               f"   ARCHIVO_ENV=build/cuentas/{d.cuenta}/.env python scripts/cambiar_contrasenas_demo.py\n"
               "2. Pegar el vercel.json de arriba en el repo de Vercel y hacer commit.\n"
               "3. Al terminar cada sesión, detener las dos RDS (scripts/aws/rds_sesion.sh detener).\n")
    (d.dir / "RESUMEN.md").write_text(resumen, encoding="utf-8")
    print("\n" + "=" * 70)
    print(resumen)
    if not listo:
        sys.exit("La API no respondió con ambas bases conectadas. Revisa CloudWatch (/aws/lambda/facturacion-app) "
                 "y vuelve a correr este script.")


if __name__ == "__main__":
    main()
