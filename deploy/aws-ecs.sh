#!/usr/bin/env bash
# CS4: deploy the API-based product to AWS ECS (Fargate). Run in AWS CloudShell
# from the repo root:  bash deploy/aws-ecs.sh
# Safe to re-run: every "create" step skips things that already exist.
set -euo pipefail

REGION=${AWS_REGION:-us-east-2}
NAME=vuln-triage
ACCT=$(aws sts get-caller-identity --query Account --output text)
REPO="$ACCT.dkr.ecr.$REGION.amazonaws.com/$NAME"
export AWS_DEFAULT_REGION=$REGION
echo "== account $ACCT, region $REGION"

# 1. HF token -> SSM Parameter Store (SecureString, free). Typed hidden, never echoed.
if ! aws ssm get-parameter --name /$NAME/hf-token >/dev/null 2>&1; then
  read -rsp "HF token: " T; echo
  aws ssm put-parameter --name /$NAME/hf-token --type SecureString --value "$T" >/dev/null
  unset T
fi
PARAM_ARN="arn:aws:ssm:$REGION:$ACCT:parameter/$NAME/hf-token"

# 2. Image: build from Dockerfile.api and push to a private ECR repository.
aws ecr describe-repositories --repository-names $NAME >/dev/null 2>&1 \
  || aws ecr create-repository --repository-name $NAME >/dev/null
aws ecr get-login-password | docker login --username AWS --password-stdin "${REPO%/*}"
docker build --platform linux/amd64 -f Dockerfile.api -t "$REPO:v1" .
docker push "$REPO:v1"

# 3. Task execution role: lets ECS pull the image, write logs, and read the token.
ROLE=${NAME}-exec-role
if ! aws iam get-role --role-name $ROLE >/dev/null 2>&1; then
  aws iam create-role --role-name $ROLE --assume-role-policy-document \
    '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ecs-tasks.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
  aws iam attach-role-policy --role-name $ROLE \
    --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy
  sleep 10  # IAM changes take a few seconds to apply
fi
aws iam put-role-policy --role-name $ROLE --policy-name read-hf-token --policy-document \
  "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":\"ssm:GetParameters\",\"Resource\":\"$PARAM_ARN\"}]}"
ROLE_ARN=$(aws iam get-role --role-name $ROLE --query Role.Arn --output text)

# 4. Logs + task definition (0.5 vCPU, 1 GB, port 8080, HF_TOKEN injected from SSM).
aws logs create-log-group --log-group-name /ecs/$NAME 2>/dev/null || true
aws ecs register-task-definition --family $NAME --requires-compatibilities FARGATE \
  --network-mode awsvpc --cpu 512 --memory 1024 --execution-role-arn "$ROLE_ARN" \
  --container-definitions "[{\"name\":\"api\",\"image\":\"$REPO:v1\",\"essential\":true,
    \"portMappings\":[{\"containerPort\":8080,\"protocol\":\"tcp\"}],
    \"secrets\":[{\"name\":\"HF_TOKEN\",\"valueFrom\":\"$PARAM_ARN\"}],
    \"logConfiguration\":{\"logDriver\":\"awslogs\",\"options\":{\"awslogs-group\":\"/ecs/$NAME\",\"awslogs-region\":\"$REGION\",\"awslogs-stream-prefix\":\"api\"}}}]" >/dev/null

# 5. Network: default VPC + its subnets, and a security group open on port 8080 only.
VPC=$(aws ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId' --output text)
SUBNETS=$(aws ec2 describe-subnets --filters Name=vpc-id,Values=$VPC --query 'Subnets[].SubnetId' --output text | tr '\t' ',')
SG=$(aws ec2 describe-security-groups --filters Name=group-name,Values=$NAME-sg Name=vpc-id,Values=$VPC --query 'SecurityGroups[0].GroupId' --output text)
if [ "$SG" = "None" ]; then
  SG=$(aws ec2 create-security-group --group-name $NAME-sg --description "vuln-triage public 8080" --vpc-id $VPC --query GroupId --output text)
  aws ec2 authorize-security-group-ingress --group-id $SG --protocol tcp --port 8080 --cidr 0.0.0.0/0 >/dev/null
fi

# 6. Cluster + service: one Fargate task with a public IP.
# A brand-new account lacks ECS's service-linked role; create-service fails without it.
aws iam get-role --role-name AWSServiceRoleForECS >/dev/null 2>&1 \
  || { aws iam create-service-linked-role --aws-service-name ecs.amazonaws.com >/dev/null; sleep 15; }
aws ecs create-cluster --cluster-name $NAME >/dev/null
if aws ecs describe-services --cluster $NAME --services $NAME --query 'services[?status==`ACTIVE`].serviceName' --output text | grep -q $NAME; then
  aws ecs update-service --cluster $NAME --service $NAME --task-definition $NAME --force-new-deployment >/dev/null
else
  aws ecs create-service --cluster $NAME --service-name $NAME --task-definition $NAME \
    --desired-count 1 --launch-type FARGATE \
    --network-configuration "awsvpcConfiguration={subnets=[$SUBNETS],securityGroups=[$SG],assignPublicIp=ENABLED}" >/dev/null
fi

# 7. Wait for the task, then print its public URL.
echo "== waiting for the task to start (2-4 min)..."
aws ecs wait services-stable --cluster $NAME --services $NAME
TASK=$(aws ecs list-tasks --cluster $NAME --service-name $NAME --query 'taskArns[0]' --output text)
ENI=$(aws ecs describe-tasks --cluster $NAME --tasks $TASK --query "tasks[0].attachments[0].details[?name=='networkInterfaceId'].value" --output text)
IP=$(aws ec2 describe-network-interfaces --network-interface-ids $ENI --query 'NetworkInterfaces[0].Association.PublicIp' --output text)
echo "== ECS service URL: http://$IP:8080"
