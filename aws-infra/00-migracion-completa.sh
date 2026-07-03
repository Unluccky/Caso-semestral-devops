#!/bin/bash
# ============================================================
# MIGRACION COMPLETA: Docker Compose -> AWS ECS Fargate
# Innovatech Chile - front_despacho / back-Ventas / back-Despachos
# ============================================================
# Ejecutar por FASES (copiar/pegar bloque a bloque), no todo de un tiron,
# para poder revisar cada resultado antes de seguir.
#
# Requisitos previos:
#   - AWS CLI instalado y configurado (aws configure)
#   - Docker instalado y corriendo
#   - Estar parado en la carpeta Proyecto-Semestral/
# ============================================================

set -e

AWS_REGION="us-east-1"
AWS_ACCOUNT_ID="815427406831"
ECR_REGISTRY="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
CLUSTER_NAME="innovatech-cluster"

# ============================================================
# FASE 0 — Variables que TIENES que completar antes de seguir
# ============================================================
# Si ya tienes VPC/RDS de EP2, usa esos IDs. Si no, la Fase 1 te ayuda a crear una VPC nueva simple.
VPC_ID=""                 # ej: vpc-0abc123...
SUBNET_PUBLICA_1=""       # ej: subnet-0abc111... (AZ us-east-1a)
SUBNET_PUBLICA_2=""       # ej: subnet-0abc222... (AZ us-east-1b)
DB_ENDPOINT=""            # endpoint de tu RDS MySQL existente
DB_USERNAME=""
DB_PASSWORD=""

# ============================================================
# FASE 1 — Repositorios ECR (si no existen todavia)
# ============================================================
aws ecr create-repository --repository-name innovatech-frontend --region $AWS_REGION || true
aws ecr create-repository --repository-name innovatech-back-despachos --region $AWS_REGION || true
aws ecr create-repository --repository-name innovatech-back-ventas --region $AWS_REGION || true

aws ecr get-login-password --region $AWS_REGION | docker login --username AWS --password-stdin $ECR_REGISTRY

# ============================================================
# FASE 2 — Build y push de las 3 imagenes (build inicial manual;
# despues de esto, el pipeline de GitHub Actions se encarga)
# ============================================================
docker build -t $ECR_REGISTRY/innovatech-frontend:latest ./front_despacho
docker push $ECR_REGISTRY/innovatech-frontend:latest

docker build -t $ECR_REGISTRY/innovatech-back-despachos:latest ./back-Despachos_SpringBoot/Springboot-API-REST-DESPACHO
docker push $ECR_REGISTRY/innovatech-back-despachos:latest

docker build -t $ECR_REGISTRY/innovatech-back-ventas:latest ./back-Ventas_SpringBoot/Springboot-API-REST
docker push $ECR_REGISTRY/innovatech-back-ventas:latest

# ============================================================
# FASE 3 — Security Groups
# ============================================================
SG_ALB=$(aws ec2 create-security-group \
  --group-name innovatech-alb-sg \
  --description "SG para el ALB - trafico publico HTTP" \
  --vpc-id $VPC_ID --region $AWS_REGION --query 'GroupId' --output text)

aws ec2 authorize-security-group-ingress --group-id $SG_ALB \
  --protocol tcp --port 80 --cidr 0.0.0.0/0 --region $AWS_REGION

SG_FRONTEND=$(aws ec2 create-security-group \
  --group-name innovatech-frontend-sg \
  --description "SG frontend - solo recibe trafico del ALB" \
  --vpc-id $VPC_ID --region $AWS_REGION --query 'GroupId' --output text)

aws ec2 authorize-security-group-ingress --group-id $SG_FRONTEND \
  --protocol tcp --port 8080 --source-group $SG_ALB --region $AWS_REGION

SG_DESPACHOS=$(aws ec2 create-security-group \
  --group-name innovatech-back-despachos-sg \
  --description "SG backend despachos - solo recibe trafico del ALB" \
  --vpc-id $VPC_ID --region $AWS_REGION --query 'GroupId' --output text)

aws ec2 authorize-security-group-ingress --group-id $SG_DESPACHOS \
  --protocol tcp --port 8081 --source-group $SG_ALB --region $AWS_REGION

SG_VENTAS=$(aws ec2 create-security-group \
  --group-name innovatech-back-ventas-sg \
  --description "SG backend ventas - solo recibe trafico del ALB" \
  --vpc-id $VPC_ID --region $AWS_REGION --query 'GroupId' --output text)

aws ec2 authorize-security-group-ingress --group-id $SG_VENTAS \
  --protocol tcp --port 8080 --source-group $SG_ALB --region $AWS_REGION

echo "Guarda estos IDs, los necesitas mas abajo:"
echo "SG_ALB=$SG_ALB  SG_FRONTEND=$SG_FRONTEND  SG_DESPACHOS=$SG_DESPACHOS  SG_VENTAS=$SG_VENTAS"

# IMPORTANTE: agrega ingress 3306 en el SG de tu RDS permitiendo $SG_DESPACHOS y $SG_VENTAS:
# aws ec2 authorize-security-group-ingress --group-id <SG_DE_TU_RDS> \
#   --protocol tcp --port 3306 --source-group $SG_DESPACHOS --region $AWS_REGION
# aws ec2 authorize-security-group-ingress --group-id <SG_DE_TU_RDS> \
#   --protocol tcp --port 3306 --source-group $SG_VENTAS --region $AWS_REGION

# ============================================================
# FASE 4 — IAM Role de ejecucion para las tareas ECS
# ============================================================
cat > trust-policy.json << 'JSON'
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Service": "ecs-tasks.amazonaws.com" },
    "Action": "sts:AssumeRole"
  }]
}
JSON

aws iam create-role \
  --role-name ecsTaskExecutionRole \
  --assume-role-policy-document file://trust-policy.json || true

aws iam attach-role-policy \
  --role-name ecsTaskExecutionRole \
  --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy

# ============================================================
# FASE 5 — Cluster ECS (Fargate)
# ============================================================
aws ecs create-cluster --cluster-name $CLUSTER_NAME --region $AWS_REGION

# ============================================================
# FASE 6 — Application Load Balancer + Target Groups
# ============================================================
ALB_ARN=$(aws elbv2 create-load-balancer \
  --name innovatech-alb \
  --subnets $SUBNET_PUBLICA_1 $SUBNET_PUBLICA_2 \
  --security-groups $SG_ALB \
  --scheme internet-facing --type application \
  --region $AWS_REGION --query 'LoadBalancers[0].LoadBalancerArn' --output text)

TG_FRONTEND=$(aws elbv2 create-target-group \
  --name innovatech-tg-frontend --protocol HTTP --port 8080 \
  --vpc-id $VPC_ID --target-type ip \
  --health-check-path "/" \
  --region $AWS_REGION --query 'TargetGroups[0].TargetGroupArn' --output text)

TG_DESPACHOS=$(aws elbv2 create-target-group \
  --name innovatech-tg-despachos --protocol HTTP --port 8081 \
  --vpc-id $VPC_ID --target-type ip \
  --health-check-path "/v3/api-docs" \
  --region $AWS_REGION --query 'TargetGroups[0].TargetGroupArn' --output text)

TG_VENTAS=$(aws elbv2 create-target-group \
  --name innovatech-tg-ventas --protocol HTTP --port 8080 \
  --vpc-id $VPC_ID --target-type ip \
  --health-check-path "/v3/api-docs" \
  --region $AWS_REGION --query 'TargetGroups[0].TargetGroupArn' --output text)

LISTENER_ARN=$(aws elbv2 create-listener \
  --load-balancer-arn $ALB_ARN --protocol HTTP --port 80 \
  --default-actions Type=forward,TargetGroupArn=$TG_FRONTEND \
  --region $AWS_REGION --query 'Listeners[0].ListenerArn' --output text)

aws elbv2 create-rule --listener-arn $LISTENER_ARN --priority 10 \
  --conditions Field=path-pattern,Values='/api/v1/despachos*' \
  --actions Type=forward,TargetGroupArn=$TG_DESPACHOS --region $AWS_REGION

aws elbv2 create-rule --listener-arn $LISTENER_ARN --priority 20 \
  --conditions Field=path-pattern,Values='/api/v1/ventas*' \
  --actions Type=forward,TargetGroupArn=$TG_VENTAS --region $AWS_REGION

echo "ALB DNS (esta sera la URL publica del sistema):"
aws elbv2 describe-load-balancers --load-balancer-arns $ALB_ARN \
  --region $AWS_REGION --query 'LoadBalancers[0].DNSName' --output text

# ============================================================
# FASE 7 — Registrar Task Definitions
# (antes de esto, edita task-def-back-*.json con tu DB_ENDPOINT/usuario/password reales)
# ============================================================
aws ecs register-task-definition --cli-input-json file://task-def-frontend.json --region $AWS_REGION
aws ecs register-task-definition --cli-input-json file://task-def-back-despachos.json --region $AWS_REGION
aws ecs register-task-definition --cli-input-json file://task-def-back-ventas.json --region $AWS_REGION

# ============================================================
# FASE 8 — Crear los 3 servicios ECS (Fargate)
# ============================================================
aws ecs create-service \
  --cluster $CLUSTER_NAME --service-name innovatech-frontend-service \
  --task-definition innovatech-frontend-task --desired-count 1 \
  --launch-type FARGATE \
  --network-configuration "awsvpcConfiguration={subnets=[$SUBNET_PUBLICA_1,$SUBNET_PUBLICA_2],securityGroups=[$SG_FRONTEND],assignPublicIp=ENABLED}" \
  --load-balancers "targetGroupArn=$TG_FRONTEND,containerName=innovatech-frontend,containerPort=8080" \
  --region $AWS_REGION

aws ecs create-service \
  --cluster $CLUSTER_NAME --service-name innovatech-back-despachos-service \
  --task-definition innovatech-back-despachos-task --desired-count 1 \
  --launch-type FARGATE \
  --network-configuration "awsvpcConfiguration={subnets=[$SUBNET_PUBLICA_1,$SUBNET_PUBLICA_2],securityGroups=[$SG_DESPACHOS],assignPublicIp=ENABLED}" \
  --load-balancers "targetGroupArn=$TG_DESPACHOS,containerName=innovatech-back-despachos,containerPort=8081" \
  --region $AWS_REGION

aws ecs create-service \
  --cluster $CLUSTER_NAME --service-name innovatech-back-ventas-service \
  --task-definition innovatech-back-ventas-task --desired-count 1 \
  --launch-type FARGATE \
  --network-configuration "awsvpcConfiguration={subnets=[$SUBNET_PUBLICA_1,$SUBNET_PUBLICA_2],securityGroups=[$SG_VENTAS],assignPublicIp=ENABLED}" \
  --load-balancers "targetGroupArn=$TG_VENTAS,containerName=innovatech-back-ventas,containerPort=8080" \
  --region $AWS_REGION

# ============================================================
# FASE 9 — Autoscaling (Target Tracking por CPU) para los 3 servicios
# ============================================================
for SERVICE in innovatech-frontend-service innovatech-back-despachos-service innovatech-back-ventas-service; do

  aws application-autoscaling register-scalable-target \
    --service-namespace ecs \
    --resource-id service/$CLUSTER_NAME/$SERVICE \
    --scalable-dimension ecs:service:DesiredCount \
    --min-capacity 1 --max-capacity 3 --region $AWS_REGION

  aws application-autoscaling put-scaling-policy \
    --service-namespace ecs \
    --resource-id service/$CLUSTER_NAME/$SERVICE \
    --scalable-dimension ecs:service:DesiredCount \
    --policy-name "${SERVICE}-cpu-scaling" \
    --policy-type TargetTrackingScaling \
    --target-tracking-scaling-policy-configuration '{
      "TargetValue": 60.0,
      "PredefinedMetricSpecification": { "PredefinedMetricType": "ECSServiceAverageCPUUtilization" },
      "ScaleInCooldown": 60,
      "ScaleOutCooldown": 60
    }' --region $AWS_REGION

done

echo "============================================================"
echo "Migracion de infraestructura completada."
echo "Anota el DNS del ALB de la Fase 6: esa es tu URL publica."
echo "============================================================"
