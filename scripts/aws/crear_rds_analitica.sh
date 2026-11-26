#!/usr/bin/env bash
# =====================================================================
#  Crea la infraestructura de RDS 2 (base analítica) en el Learner Lab.
#  Correr en AWS CloudShell (us-east-1); usa las credenciales temporales de
#  la sesión del laboratorio, así que no hay llaves en el repositorio.
#
#    bash scripts/aws/crear_rds_analitica.sh <IP-del-equipo>/32
#
#  Qué crea (idempotente: si ya existe, lo reutiliza):
#    · secg-db-analitica: 5432 sólo desde secg-lambda-facturacion y la IP dada
#    · regla en secg-db-facturacion (RDS 1): 5432 desde secg-db-analitica (postgres_fdw)
#    · db-billing-analitica: PostgreSQL 18.3, db.t3.micro, 20 GiB gp2, sin Multi-AZ,
#      sin Performance Insights ni monitoreo extendido, cifrada, con protección contra borrado
#  La contraseña maestra se pide en pantalla (no se guarda en ningún archivo).
#  Después, en tu computadora:  python scripts/configurar_analitica.py
# =====================================================================
set -euo pipefail
IP_EQUIPO="${1:?Uso: $0 <IP-del-equipo>/32   (consulta tu IP: curl https://checkip.amazonaws.com)}"
REGION=us-east-1
VPC=vpc-08c8747b2dfc49016
SUBNETS=default-vpc-08c8747b2dfc49016
INSTANCIA=db-billing-analitica

sg_id() { aws ec2 describe-security-groups --region $REGION --filters "Name=group-name,Values=$1" "Name=vpc-id,Values=$VPC" \
            --query 'SecurityGroups[0].GroupId' --output text; }
regla() { aws ec2 authorize-security-group-ingress --region $REGION --group-id "$1" --ip-permissions "$2" >/dev/null 2>&1 \
            && echo "  regla agregada" || echo "  la regla ya existía"; }

SG_DB1=$(sg_id secg-db-facturacion)
SG_LAMBDA=$(sg_id secg-lambda-facturacion)
SG_DB2=$(sg_id secg-db-analitica)
if [[ "$SG_DB2" == "None" ]]; then
  SG_DB2=$(aws ec2 create-security-group --region $REGION --vpc-id $VPC --group-name secg-db-analitica \
           --description 'RDS analitica facturacion (Lambda, RDS transaccional y equipo)' --query GroupId --output text)
fi
echo "secg-db-analitica = $SG_DB2"
regla "$SG_DB2" "IpProtocol=tcp,FromPort=5432,ToPort=5432,UserIdGroupPairs=[{GroupId=$SG_LAMBDA,Description='Lambda facturacion-app'}]"
regla "$SG_DB2" "IpProtocol=tcp,FromPort=5432,ToPort=5432,IpRanges=[{CidrIp=$IP_EQUIPO,Description=IPdelequipo}]"
regla "$SG_DB1" "IpProtocol=tcp,FromPort=5432,ToPort=5432,UserIdGroupPairs=[{GroupId=$SG_DB2,Description='RDS analitica (postgres_fdw)'}]"

if aws rds describe-db-instances --region $REGION --db-instance-identifier $INSTANCIA >/dev/null 2>&1; then
  echo "$INSTANCIA ya existe"
else
  read -rs -p "Contraseña maestra para $INSTANCIA (8+ caracteres, sin / @ \" ni espacios): " CLAVE; echo
  aws rds create-db-instance --region $REGION --db-instance-identifier $INSTANCIA --db-name billing_analitica \
    --engine postgres --engine-version 18.3 --db-instance-class db.t3.micro \
    --allocated-storage 20 --storage-type gp2 --master-username postgres --master-user-password "$CLAVE" \
    --vpc-security-group-ids "$SG_DB2" --db-subnet-group-name $SUBNETS --publicly-accessible --no-multi-az \
    --availability-zone us-east-1a --backup-retention-period 1 --storage-encrypted --deletion-protection \
    --no-enable-performance-insights --monitoring-interval 0 \
    --tags Key=Proyecto,Value=Facturacion-Equipo3 Key=Rol,Value=Analitica \
    --query 'DBInstance.[DBInstanceIdentifier,DBInstanceStatus]' --output text
  unset CLAVE
  echo "Esperando a que quede disponible (5 a 10 minutos)..."
  aws rds wait db-instance-available --region $REGION --db-instance-identifier $INSTANCIA
fi
aws rds describe-db-instances --region $REGION --db-instance-identifier $INSTANCIA \
  --query 'DBInstances[0].[DBInstanceStatus,Endpoint.Address]' --output text
echo "Siguiente paso: pon el endpoint en ANALITICA_PGHOST de .env y corre python scripts/configurar_analitica.py"
