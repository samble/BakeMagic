#!/usr/bin/env bash
# Deploy BakeMagic to Amazon ECS on Fargate (arm64), reachable on the task's public IP.
#
#   infra/aws.sh setup           Create or update the shared pieces (safe to re-run)
#   infra/aws.sh push TAG        Push the local image bakemagic:TAG to ECR
#   infra/aws.sh deploy TAG      Register a task definition for TAG, migrate, then roll out
#   infra/aws.sh seed            Load the sample data in seed/ (with the running image)
#   infra/aws.sh restart         Restart tasks with the same image
#   infra/aws.sh url             Print the app's current address
#   infra/aws.sh teardown        Delete everything `setup` and `deploy` made (asks first; YES=1 skips)
#
# The app reads its DB credentials from the RDS-managed secret on each new connection
# (DB_SECRET_ARN), so password rotation needs no restart.
#
# No load balancer: the task gets a public IP that changes on every deploy, and the
# app serves plain HTTP on port 8000. The app has no login, so ALLOWED_CIDR defaults
# to this machine's public IP; widen it on purpose, not by accident.
set -euo pipefail

REGION=${AWS_REGION:-us-east-2}
APP=${APP:-bakemagic}
DB_INSTANCE=${DB_INSTANCE:-bakemagic-db}
APP_SG_NAME=${APP_SG_NAME:-bakemagic-app}
PORT=8000
CPU=${CPU:-256}
MEMORY=${MEMORY:-512}
LOG_GROUP=/ecs/$APP
LOG_RETENTION_DAYS=${LOG_RETENTION_DAYS:-14}
EXEC_ROLE=$APP-ecs-execution
TASK_ROLE=$APP-ecs-task

aws() { command aws --region "$REGION" "$@"; }
log() { printf '\033[36m==>\033[0m %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
REGISTRY=$ACCOUNT.dkr.ecr.$REGION.amazonaws.com
REPO_URI=$REGISTRY/$APP

db() { aws rds describe-db-instances --db-instance-identifier "$DB_INSTANCE" --query "DBInstances[0].$1" --output text; }
vpc_id() { db DBSubnetGroup.VpcId; }
app_sg() {
  aws ec2 describe-security-groups \
    --filters "Name=group-name,Values=$APP_SG_NAME" "Name=vpc-id,Values=$(vpc_id)" \
    --query 'SecurityGroups[0].GroupId' --output text
}
subnets() { db 'DBSubnetGroup.Subnets[].SubnetIdentifier' | tr '\t' ','; }

# ---------- setup ----------

setup_repo() {
  if aws ecr describe-repositories --repository-names "$APP" >/dev/null 2>&1; then
    log "ECR repository $APP exists"
  else
    log "Creating ECR repository $APP"
    # Tags are immutable, so a commit tag always means the same image. "-dirty" tags
    # (uncommitted changes) stay overwritable, since one commit can have many of them.
    aws ecr create-repository --repository-name "$APP" \
      --image-tag-mutability IMMUTABLE_WITH_EXCLUSION \
      --image-tag-mutability-exclusion-filters 'filterType=WILDCARD,filter=*-dirty*' \
      --encryption-configuration encryptionType=AES256 >/dev/null
  fi
  # Scan images for known vulnerabilities on push. Basic scanning is free; it's set for the
  # whole registry (a repository's own scanOnPush flag is ignored once that's in use).
  # Add this repository's rule to any existing ones rather than replacing them.
  local rules
  rules=$(aws ecr get-registry-scanning-configuration --query scanningConfiguration.rules --output json \
    | jq -c --arg app "$APP" 'if any(.[].repositoryFilters[]; .filter == $app) then .
      else . + [{scanFrequency: "SCAN_ON_PUSH", repositoryFilters: [{filter: $app, filterType: "WILDCARD"}]}] end')
  aws ecr put-registry-scanning-configuration --scan-type BASIC --rules "$rules" >/dev/null
  # Keep storage (and old, unpatched images) down: drop untagged images after a day,
  # keep the 10 newest tagged ones.
  aws ecr put-lifecycle-policy --repository-name "$APP" --lifecycle-policy-text '{
    "rules": [
      {"rulePriority": 1, "description": "Expire untagged images",
       "selection": {"tagStatus": "untagged", "countType": "sinceImagePushed", "countUnit": "days", "countNumber": 1},
       "action": {"type": "expire"}},
      {"rulePriority": 2, "description": "Keep the 10 newest images",
       "selection": {"tagStatus": "any", "countType": "imageCountMoreThan", "countNumber": 10},
       "action": {"type": "expire"}}
    ]}' >/dev/null
}

setup_logs() {
  if [[ $(aws logs describe-log-groups --log-group-name-prefix "$LOG_GROUP" \
          --query "logGroups[?logGroupName=='$LOG_GROUP'] | length(@)" --output text) == 0 ]]; then
    log "Creating log group $LOG_GROUP"
    aws logs create-log-group --log-group-name "$LOG_GROUP"
  fi
  aws logs put-retention-policy --log-group-name "$LOG_GROUP" --retention-in-days "$LOG_RETENTION_DAYS"
}

setup_roles() {
  # ECS needs its service-linked role once per account; it's normally made on first use.
  if ! command aws iam get-role --role-name AWSServiceRoleForECS >/dev/null 2>&1; then
    log "Creating the ECS service-linked role"
    command aws iam create-service-linked-role --aws-service-name ecs.amazonaws.com >/dev/null
  fi

  # Execution role: used by Fargate itself, to pull the image and write logs.
  ensure_role "$EXEC_ROLE" "Lets ECS pull the $APP image and write its logs"
  command aws iam attach-role-policy --role-name "$EXEC_ROLE" \
    --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy
  # Earlier versions injected the secret at task start, through this role; no longer.
  command aws iam delete-role-policy --role-name "$EXEC_ROLE" --policy-name read-db-secret 2>/dev/null || true

  # Task role: used by the app, to read only this DB's secret on each new connection.
  # The secret uses the default aws/secretsmanager key, so no kms:Decrypt.
  ensure_role "$TASK_ROLE" "Lets the $APP app read its DB secret"
  command aws iam put-role-policy --role-name "$TASK_ROLE" --policy-name read-db-secret \
    --policy-document "$(jq -n --arg arn "$(db MasterUserSecret.SecretArn)" '{
      Version: "2012-10-17",
      Statement: [{Effect: "Allow", Action: "secretsmanager:GetSecretValue", Resource: $arn}]}')"
}

# Create (or refresh the trust policy of) a role that only ECS tasks in this account can assume.
ensure_role() {
  local name=$1 description=$2 trust
  trust=$(jq -n --arg acct "$ACCOUNT" --arg region "$REGION" '{
    Version: "2012-10-17",
    Statement: [{
      Effect: "Allow",
      Principal: {Service: "ecs-tasks.amazonaws.com"},
      Action: "sts:AssumeRole",
      Condition: {
        StringEquals: {"aws:SourceAccount": $acct},
        ArnLike: {"aws:SourceArn": "arn:aws:ecs:\($region):\($acct):*"}
      }
    }]}')
  if command aws iam get-role --role-name "$name" >/dev/null 2>&1; then
    log "IAM role $name exists"
    command aws iam update-assume-role-policy --role-name "$name" --policy-document "$trust"
    command aws iam update-role --role-name "$name" --description "$description"
  else
    log "Creating IAM role $name"
    command aws iam create-role --role-name "$name" --assume-role-policy-document "$trust" \
      --description "$description" >/dev/null
  fi
}

setup_cluster() {
  if [[ $(aws ecs describe-clusters --clusters "$APP" --query "clusters[?status=='ACTIVE'] | length(@)" --output text) == 1 ]]; then
    log "ECS cluster $APP exists"
  else
    log "Creating ECS cluster $APP"
    aws ecs create-cluster --cluster-name "$APP" --capacity-providers FARGATE \
      --default-capacity-provider-strategy capacityProvider=FARGATE,weight=1 >/dev/null
  fi
}

setup_ingress() {
  local sg cidr
  sg=$(app_sg)
  [[ $sg == sg-* ]] || die "security group $APP_SG_NAME not found"
  cidr=${ALLOWED_CIDR:-$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')/32}
  # Replace whatever port-$PORT rules there are with exactly this one.
  local old
  old=$(aws ec2 describe-security-group-rules --filters "Name=group-id,Values=$sg" \
    --query "SecurityGroupRules[?!IsEgress && FromPort==\`$PORT\`].SecurityGroupRuleId" --output text)
  for rule in $old; do
    [[ $(aws ec2 describe-security-group-rules --security-group-rule-ids "$rule" \
         --query 'SecurityGroupRules[0].CidrIpv4' --output text) == "$cidr" ]] && { log "Port $PORT open to $cidr"; return; }
    aws ec2 revoke-security-group-ingress --group-id "$sg" --security-group-rule-ids "$rule" >/dev/null
  done
  log "Opening port $PORT to $cidr"
  aws ec2 authorize-security-group-ingress --group-id "$sg" \
    --ip-permissions "IpProtocol=tcp,FromPort=$PORT,ToPort=$PORT,IpRanges=[{CidrIp=$cidr,Description=BakeMagic app}]" >/dev/null
}

cmd_setup() {
  setup_repo
  setup_logs
  setup_roles
  setup_cluster
  setup_ingress
  log "Setup done"
}

# ---------- push ----------

cmd_push() {
  local tag=${1:?usage: aws.sh push TAG}
  log "Logging Docker in to $REGISTRY"
  aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null
  docker tag "$APP:$tag" "$REPO_URI:$tag"
  log "Pushing $REPO_URI:$tag"
  docker push "$REPO_URI:$tag"
}

# ---------- deploy ----------

register_task_def() {
  local tag=$1 secret
  secret=$(db MasterUserSecret.SecretArn)
  jq -n \
    --arg family "$APP" --arg image "$REPO_URI:$tag" --arg cpu "$CPU" --arg memory "$MEMORY" \
    --arg exec "arn:aws:iam::$ACCOUNT:role/$EXEC_ROLE" --arg task "arn:aws:iam::$ACCOUNT:role/$TASK_ROLE" \
    --arg secret "$secret" \
    --arg host "$(db Endpoint.Address)" --arg dbname "$(db DBName)" \
    --arg logs "$LOG_GROUP" --arg region "$REGION" --argjson port "$PORT" '{
    family: $family,
    networkMode: "awsvpc",
    requiresCompatibilities: ["FARGATE"],
    runtimePlatform: {cpuArchitecture: "ARM64", operatingSystemFamily: "LINUX"},
    cpu: $cpu, memory: $memory,
    executionRoleArn: $exec,
    taskRoleArn: $task,
    containerDefinitions: [{
      name: "app",
      image: $image,
      essential: true,
      portMappings: [{containerPort: $port, protocol: "tcp"}],
      environment: [
        {name: "DB_HOST", value: $host},
        {name: "DB_NAME", value: $dbname},
        # The app reads username/password from here on each new connection (task role),
        # so a rotated password is picked up without restarting the task.
        {name: "DB_SECRET_ARN", value: $secret},
        # No load balancer in front, so do not trust X-Forwarded-* from clients
        # (the image trusts any address, which is only right behind a load balancer).
        {name: "FORWARDED_ALLOW_IPS", value: "127.0.0.1"}
      ],
      # The slim image has no curl; Python is there. /health/live skips the database,
      # so a DB outage does not get the task killed and replaced.
      healthCheck: {
        command: ["CMD", "python", "-c",
          "import urllib.request; urllib.request.urlopen(\"http://127.0.0.1:\($port)/api/health/live\", timeout=3)"],
        interval: 30, timeout: 5, retries: 3, startPeriod: 20
      },
      stopTimeout: 30,
      logConfiguration: {
        logDriver: "awslogs",
        options: {"awslogs-group": $logs, "awslogs-region": $region, "awslogs-stream-prefix": "app"}
      }
    }]}' > "$TMP/task-def.json"
  aws ecs register-task-definition --cli-input-json "file://$TMP/task-def.json" \
    --query taskDefinition.taskDefinitionArn --output text
}

network_config() {
  echo "awsvpcConfiguration={subnets=[$(subnets)],securityGroups=[$(app_sg)],assignPublicIp=ENABLED}"
}

# Run a command in a one-off task of the given task definition, wait, and fail if it fails.
run_oneoff() {
  local task_def=$1 task exit_code; shift
  log "Running '$*' as a one-off task"
  task=$(aws ecs run-task --cluster "$APP" --task-definition "$task_def" --launch-type FARGATE \
    --network-configuration "$(network_config)" \
    --overrides "$(printf '%s\n' "$@" | jq -Rnc '{containerOverrides: [{name: "app", command: [inputs]}]}')" \
    --query 'tasks[0].taskArn' --output text)
  aws ecs wait tasks-stopped --cluster "$APP" --tasks "$task"
  exit_code=$(aws ecs describe-tasks --cluster "$APP" --tasks "$task" \
    --query 'tasks[0].containers[0].exitCode' --output text)
  if [[ $exit_code != 0 ]]; then
    aws ecs describe-tasks --cluster "$APP" --tasks "$task" \
      --query 'tasks[0].{stopped:stoppedReason,container:containers[0].reason}' --output json >&2
    die "'$*' exited with '$exit_code'; logs: aws logs tail $LOG_GROUP --since 15m --region $REGION"
  fi
}

migrate() {
  run_oneoff "$1" alembic upgrade head
  log "Migrations applied"
}

# The task definition the service runs now (so seeding uses the deployed code).
service_task_def() {
  local td
  td=$(aws ecs describe-services --cluster "$APP" --services "$APP" \
    --query "services[?status=='ACTIVE'].taskDefinition | [0]" --output text 2>/dev/null) || true
  [[ $td == arn:* ]] || die "service $APP isn't deployed; run deploy first"
  echo "$td"
}

cmd_seed() {
  # The seed revisions expect a migrated schema and their ids to be free (an empty DB).
  run_oneoff "$(service_task_def)" alembic -n seed upgrade head
  log "Seed data loaded"
}

cmd_deploy() {
  local tag=${1:?usage: aws.sh deploy TAG} task_def
  aws ecr describe-images --repository-name "$APP" --image-ids imageTag="$tag" >/dev/null 2>&1 \
    || die "$REPO_URI:$tag isn't in ECR; push it first"
  task_def=$(register_task_def "$tag")
  log "Registered $task_def"
  migrate "$task_def"

  if [[ $(aws ecs describe-services --cluster "$APP" --services "$APP" \
          --query "services[?status=='ACTIVE'] | length(@)" --output text) == 1 ]]; then
    log "Updating service $APP"
    aws ecs update-service --cluster "$APP" --service "$APP" --task-definition "$task_def" >/dev/null
  else
    log "Creating service $APP"
    # Circuit breaker: if new tasks keep failing, roll back to the last working revision.
    aws ecs create-service --cluster "$APP" --service-name "$APP" --task-definition "$task_def" \
      --desired-count 1 --launch-type FARGATE --network-configuration "$(network_config)" \
      --deployment-configuration 'deploymentCircuitBreaker={enable=true,rollback=true},minimumHealthyPercent=100,maximumPercent=200' \
      --propagate-tags SERVICE >/dev/null
  fi
  wait_stable
}

cmd_restart() {
  log "Restarting $APP tasks (same image, fresh secrets)"
  aws ecs update-service --cluster "$APP" --service "$APP" --force-new-deployment >/dev/null
  wait_stable
}

wait_stable() {
  log "Waiting for the service to settle (a few minutes)"
  aws ecs wait services-stable --cluster "$APP" --services "$APP" \
    || die "service did not settle; see: aws ecs describe-services --cluster $APP --services $APP --region $REGION"
  cmd_url
}

cmd_url() {
  local task eni ip
  task=$(aws ecs list-tasks --cluster "$APP" --service-name "$APP" --desired-status RUNNING \
    --query 'taskArns[0]' --output text)
  [[ $task == arn:* ]] || die "no running task"
  eni=$(aws ecs describe-tasks --cluster "$APP" --tasks "$task" \
    --query "tasks[0].attachments[0].details[?name=='networkInterfaceId'].value" --output text)
  ip=$(aws ec2 describe-network-interfaces --network-interface-ids "$eni" \
    --query 'NetworkInterfaces[0].Association.PublicIp' --output text)
  echo "BakeMagic: http://$ip:$PORT  (API docs: http://$ip:$PORT/api/docs)"
}

# ---------- teardown ----------

# Deletes what setup/deploy created. Leaves the RDS database (and its data), the
# security groups and the account-wide ECS service-linked role. Safe to re-run.
cmd_teardown() {
  if [[ ${YES:-} != 1 ]]; then
    echo "This deletes, in $REGION: ECS service and cluster '$APP', all '$APP' task definitions,"
    echo "ECR repository '$APP' with every image, log group $LOG_GROUP, IAM roles $EXEC_ROLE"
    echo "and $TASK_ROLE, and the port $PORT rule on $APP_SG_NAME. The database is kept."
    read -r -p "Type 'yes' to continue: " answer
    [[ ${answer,,} == yes ]] || { echo "Aborted; nothing was deleted."; exit 1; }
  fi

  if [[ $(aws ecs describe-services --cluster "$APP" --services "$APP" \
          --query "services[?status=='ACTIVE'] | length(@)" --output text 2>/dev/null) == 1 ]]; then
    log "Deleting service $APP"
    aws ecs delete-service --cluster "$APP" --service "$APP" --force >/dev/null
    aws ecs wait services-inactive --cluster "$APP" --services "$APP"
  fi
  if [[ $(aws ecs describe-clusters --clusters "$APP" --query "clusters[?status=='ACTIVE'] | length(@)" --output text) == 1 ]]; then
    for task in $(aws ecs list-tasks --cluster "$APP" --query taskArns --output text); do
      log "Stopping task $task"
      aws ecs stop-task --cluster "$APP" --task "$task" --reason teardown >/dev/null
    done
    log "Deleting cluster $APP"
    aws ecs delete-cluster --cluster "$APP" >/dev/null
  fi

  local defs
  defs=$(aws ecs list-task-definitions --family-prefix "$APP" --status ACTIVE --query taskDefinitionArns --output text)
  for td in $defs; do aws ecs deregister-task-definition --task-definition "$td" >/dev/null; done
  defs=$(aws ecs list-task-definitions --family-prefix "$APP" --status INACTIVE --query taskDefinitionArns --output text)
  if [[ -n $defs ]]; then
    log "Deleting task definitions"
    # shellcheck disable=SC2086  # word-split into one argument per ARN (at most 10 per call)
    printf '%s\n' $defs | xargs -n 10 aws --region "$REGION" ecs delete-task-definitions --task-definitions >/dev/null
  fi

  if aws ecr describe-repositories --repository-names "$APP" >/dev/null 2>&1; then
    log "Deleting ECR repository $APP and its images"
    aws ecr delete-repository --repository-name "$APP" --force >/dev/null
  fi
  # Drop this repository's scan-on-push rule; keep any others.
  local rules
  rules=$(aws ecr get-registry-scanning-configuration --query scanningConfiguration.rules --output json \
    | jq -c --arg app "$APP" 'map(.repositoryFilters |= map(select(.filter != $app))) | map(select(.repositoryFilters | length > 0))')
  aws ecr put-registry-scanning-configuration --scan-type BASIC --rules "$rules" >/dev/null

  if [[ $(aws logs describe-log-groups --log-group-name-prefix "$LOG_GROUP" \
          --query "logGroups[?logGroupName=='$LOG_GROUP'] | length(@)" --output text) == 1 ]]; then
    log "Deleting log group $LOG_GROUP"
    aws logs delete-log-group --log-group-name "$LOG_GROUP"
  fi

  for role in "$EXEC_ROLE" "$TASK_ROLE"; do
    command aws iam get-role --role-name "$role" >/dev/null 2>&1 || continue
    log "Deleting IAM role $role"
    for arn in $(command aws iam list-attached-role-policies --role-name "$role" --query 'AttachedPolicies[].PolicyArn' --output text); do
      command aws iam detach-role-policy --role-name "$role" --policy-arn "$arn"
    done
    for name in $(command aws iam list-role-policies --role-name "$role" --query PolicyNames --output text); do
      command aws iam delete-role-policy --role-name "$role" --policy-name "$name"
    done
    command aws iam delete-role --role-name "$role"
  done

  local sg rule
  sg=$(app_sg)
  if [[ $sg == sg-* ]]; then
    for rule in $(aws ec2 describe-security-group-rules --filters "Name=group-id,Values=$sg" \
        --query "SecurityGroupRules[?!IsEgress && FromPort==\`$PORT\`].SecurityGroupRuleId" --output text); do
      log "Closing port $PORT on $APP_SG_NAME"
      aws ec2 revoke-security-group-ingress --group-id "$sg" --security-group-rule-ids "$rule" >/dev/null
    done
  fi
  log "Teardown done (kept: RDS $DB_INSTANCE, security groups, ECS service-linked role)"
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

case ${1:-} in
  setup)    cmd_setup ;;
  push)     cmd_push "${2:-}" ;;
  deploy)   cmd_deploy "${2:-}" ;;
  seed)     cmd_seed ;;
  restart)  cmd_restart ;;
  url)      cmd_url ;;
  teardown) cmd_teardown ;;
  *) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
