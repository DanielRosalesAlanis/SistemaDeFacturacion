#!/usr/bin/env bash
# =====================================================================
#  Enciende o apaga las DOS instancias RDS del proyecto para no agotar el
#  crédito del Learner Lab (la rúbrica pide apagarlas fuera de horario).
#  Correr en AWS CloudShell:
#
#    bash scripts/aws/rds_sesion.sh iniciar     # al empezar a trabajar o antes de la demo
#    bash scripts/aws/rds_sesion.sh detener     # al terminar
#    bash scripts/aws/rds_sesion.sh estado
#
#  AWS vuelve a encender una instancia detenida a los 7 días; si eso pasa,
#  basta con volver a detenerla. Lambda, API Gateway y DynamoDB On-Demand
#  no cobran sin tráfico, así que no hace falta apagarlos.
# =====================================================================
set -euo pipefail
REGION=us-east-1
INSTANCIAS=(db-billing-postgres db-billing-analitica)

case "${1:-estado}" in
  iniciar)
    for i in "${INSTANCIAS[@]}"; do aws rds start-db-instance --region $REGION --db-instance-identifier "$i" \
      --query 'DBInstance.DBInstanceStatus' --output text 2>&1 | sed "s/^/$i: /"; done
    for i in "${INSTANCIAS[@]}"; do aws rds wait db-instance-available --region $REGION --db-instance-identifier "$i"; done
    echo "Ambas disponibles. Si la IP privada de RDS 1 cambió, corre: python scripts/configurar_analitica.py";;
  detener)
    for i in "${INSTANCIAS[@]}"; do aws rds stop-db-instance --region $REGION --db-instance-identifier "$i" \
      --query 'DBInstance.DBInstanceStatus' --output text 2>&1 | sed "s/^/$i: /"; done;;
  estado) ;;
  *) echo "Uso: $0 iniciar|detener|estado" >&2; exit 1;;
esac
aws rds describe-db-instances --region $REGION \
  --query "DBInstances[?contains('${INSTANCIAS[*]}', DBInstanceIdentifier)].[DBInstanceIdentifier,DBInstanceStatus,DBInstanceClass,AllocatedStorage]" \
  --output table
