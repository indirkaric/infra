#!/usr/bin/env bash
# AWS environments of the platform: build, deploy, add/remove a project, pause, destroy.
# Run ./infra.sh help. ENV=<name> selects the environment (envs/<name>/, default dev), AWS_PROFILE the account.
#
# Terraform is split into stacks, each with its own state file. Every environment has its own state
# bucket <project>-tfstate-<account>-<env>; account-wide stacks use <project>-tfstate-<account>-global:
#   global                  terraform/stacks/global    [global] <project>/global.tfstate               ECR, budget (all envs)
#   platform  (per env)     terraform/stacks/platform  [env]    <project>/<env>/platform.tfstate       VPC, ECS, Cognito, API, RDS, Mongo
#   <service> (per env)     terraform/stacks/service   [env]    <project>/<env>/services/<svc>.tfstate one project
#   scheduler (per env)     terraform/stacks/scheduler [env]    <project>/<env>/scheduler.tfstate      nightly / over-budget destroy
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECTS="$(cd "$ROOT/.." && pwd)"
STACKS="$ROOT/terraform/stacks"
ENV="${ENV:-dev}"
# Unset: the local profile. Set to "" (CodeBuild): the credentials of the environment (task role).
export AWS_PROFILE="${AWS_PROFILE-indirkaric}"
[[ -n "$AWS_PROFILE" ]] || unset AWS_PROFILE
PROFILE="${AWS_PROFILE:-}"
REGION="${AWS_REGION:-eu-west-1}"
PROJECT="factory"
DOMAIN="indirkaric.site"
ENV_DIR="$ROOT/envs/$ENV"
ENV_FILE="$ENV_DIR/env.json"
export TF_IN_AUTOMATION=1
export TF_PLUGIN_CACHE_DIR="$ROOT/.tfdata/plugin-cache"
mkdir -p "$TF_PLUGIN_CACHE_DIR"

say()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARN\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR\033[0m %s\n' "$*" >&2; exit 1; }

[[ "$ENV" =~ ^[a-z][a-z0-9]{1,9}$ ]] || die "ENV must be lowercase letters/digits (dev, prod, staging)"

ACCOUNT=""
account() { [[ -n "$ACCOUNT" ]] || ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"; echo "$ACCOUNT"; }
global_bucket() { echo "${PROJECT}-tfstate-$(account)-global"; }
env_bucket() { echo "${PROJECT}-tfstate-$(account)-$ENV"; }
bucket_for() { [[ "$1" == global ]] && global_bucket || env_bucket; } # stack -> its state bucket

# ---------------- json helpers ----------------

json_get() { # file key
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); v=d.get(sys.argv[2]); print(json.dumps(v) if isinstance(v,(dict,list,bool)) else ("" if v is None else v))' "$1" "$2"
}
json_set() { # file key json-value
  python3 - "$1" "$2" "$3" <<'EOF'
import json, sys
path, key, value = sys.argv[1], sys.argv[2], json.loads(sys.argv[3])
try:
    d = json.load(open(path))
except FileNotFoundError:
    d = {}
d[key] = value
json.dump(d, open(path, "w"), indent=2, sort_keys=True); open(path, "a").write("\n")
EOF
}

ensure_env() {
  [[ -f "$ENV_FILE" ]] && return 0
  say "new environment '$ENV' (envs/$ENV/), with every project of services.json"
  mkdir -p "$ENV_DIR/services"
  printf '{\n  "enable_custom_domain": false,\n  "running": true\n}\n' > "$ENV_FILE"
  warn "set a vpc_cidr in envs/$ENV/env.json that differs from the other environments (default 10.20.0.0/16)"
  local s; for s in $(catalog); do [[ -f "$ENV_DIR/services/$s.json" ]] || printf '{\n  "image_tag": ""\n}\n' > "$ENV_DIR/services/$s.json"; done
  cp "$ROOT/envs/dev/infra" "$ENV_DIR/infra" 2>/dev/null && chmod +x "$ENV_DIR/infra" || true
}

catalog() { python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1]))))' "$ROOT/services.json"; }
env_services() { # projects of this environment; identity first (the pre-token Lambda calls it)
  local f s out=()
  [[ -f "$ENV_DIR/services/identity.json" ]] && out+=(identity)
  for f in "$ENV_DIR"/services/*.json; do
    [[ -e "$f" ]] || continue
    s="$(basename "$f" .json)"; [[ "$s" == identity ]] || out+=("$s")
  done
  echo "${out[*]}"
}
in_env() { [[ -f "$ENV_DIR/services/$1.json" ]]; }
require_in_env() { in_env "$1" || die "$1 is not in '$ENV' (envs/$ENV/services/$1.json); ./infra.sh add-service $1"; }

gen_env() { # [svc]: only that project (CI has one service checkout; the other files are left as they are)
  # CodeBuild (scheduled destroy) has only infra/: it uses generated/ as uploaded
  if [[ "${INFRA_NO_GEN:-}" == 1 ]]; then return 0; fi
  say "environment from application.yaml${1:+ ($1)}"
  python3 "$ROOT/scripts/gen_env.py" "$ROOT/services.json" "$PROJECTS" "$ROOT/generated" ${1:+"$1"}
}

# ---------------- terraform per stack ----------------
# stack: global | platform | <service>

# global, platform and scheduler are reserved stack names, never project names
stack_dir() { case "$1" in global|platform|scheduler) echo "$STACKS/$1" ;; *) echo "$STACKS/service" ;; esac; }
stack_key() { case "$1" in global) echo "$PROJECT/global.tfstate" ;; platform|scheduler) echo "$PROJECT/$ENV/$1.tfstate" ;; *) echo "$PROJECT/$ENV/services/$1.tfstate" ;; esac; }
stack_data() { case "$1" in global) echo "$ROOT/.tfdata/global" ;; *) echo "$ROOT/.tfdata/$ENV/$1" ;; esac; }

stack_vars() { # stack -> -var arguments
  local a=(-var="region=$REGION" -var="aws_profile=$PROFILE" -var="project=$PROJECT")
  case "$1" in
    global) ;;
    platform) a+=(-var="env=$ENV") ;;
    scheduler) a+=(-var="env=$ENV" -var="state_bucket=$(env_bucket)" -var="global_state_bucket=$(global_bucket)") ;;
    *) a+=(-var="env=$ENV" -var="service=$1" -var="state_bucket=$(env_bucket)") ;;
  esac
  printf '%s\n' "${a[@]}"
}

tf() { # stack terraform-args...
  local stack="$1"; shift
  TF_DATA_DIR="$(stack_data "$stack")" terraform -chdir="$(stack_dir "$stack")" "$@"
}

tf_init() { # stack
  local stack="$1" bucket; bucket="$(bucket_for "$stack")"
  aws s3api head-bucket --bucket "$bucket" >/dev/null 2>&1 \
    || die "no state bucket $bucket; run $([[ $stack == global ]] || echo "ENV=$ENV ")./infra.sh bootstrap first"
  mkdir -p "$(stack_data "$stack")"
  local cfg=(-backend-config="bucket=$bucket" -backend-config="key=$(stack_key "$stack")"
    -backend-config="region=$REGION" -backend-config="use_lockfile=true" -backend-config="encrypt=true")
  [[ -n "$PROFILE" ]] && cfg+=(-backend-config="profile=$PROFILE")
  tf "$stack" init -input=false -reconfigure "${cfg[@]}" >/dev/null
}

tf_run() { # apply|plan|destroy stack [args...]
  local action="$1" stack="$2"; shift 2
  local vars; mapfile -t vars < <(stack_vars "$stack")
  tf_init "$stack"
  tf "$stack" "$action" -input=false "${vars[@]}" "$@"
}

has_state() { # stack -> true when its state file holds at least one resource
  aws s3 cp "s3://$(bucket_for "$1")/$(stack_key "$1")" - 2>/dev/null \
    | python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("resources") else 1)' 2>/dev/null
}

out() { # stack name
  tf "$1" output -raw "$2" 2>/dev/null || true
}
pout() { out platform "$1"; }

# ---------------- commands ----------------

ensure_bucket() { # name
  local b="$1"
  if aws s3api head-bucket --bucket "$b" >/dev/null 2>&1; then say "state bucket $b exists"; return 0; fi
  say "state bucket $b"
  aws s3api create-bucket --bucket "$b" --region "$REGION" --create-bucket-configuration LocationConstraint="$REGION" >/dev/null
  aws s3api put-bucket-versioning --bucket "$b" --versioning-configuration Status=Enabled
  aws s3api put-public-access-block --bucket "$b" --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
  aws s3api put-bucket-encryption --bucket "$b" --server-side-encryption-configuration \
    '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
}

cmd_bootstrap() { # once per account (global bucket, DNS) and once per environment (its state bucket)
  say "account $(account), profile ${PROFILE:-<environment credentials>}, region $REGION, environment $ENV"
  ensure_bucket "$(global_bucket)"
  ensure_bucket "$(env_bucket)"
  # The hosted zone lives outside every environment: destroying one never changes the name servers.
  local zone
  zone="$(aws route53 list-hosted-zones-by-name --dns-name "$DOMAIN" --query "HostedZones[?Name=='$DOMAIN.'].Id | [0]" --output text)"
  if [[ "$zone" == "None" || -z "$zone" ]]; then
    say "Route53 hosted zone $DOMAIN (0.50 USD/month)"
    zone="$(aws route53 create-hosted-zone --name "$DOMAIN" --caller-reference "bootstrap-$(date +%s)" --query HostedZone.Id --output text)"
  fi
  say "set these name servers for $DOMAIN at your registrar, then: ./infra.sh domain on"
  aws route53 get-hosted-zone --id "$zone" --query 'DelegationSet.NameServers' --output text | tr '\t' '\n' | sed 's/^/    /'
  ensure_env
}

ecr_login() {
  local registry; registry="$(account).dkr.ecr.$REGION.amazonaws.com"
  # With "credHelpers": {"<registry>": "ecr-login"} in ~/.docker/config.json docker gets the token
  # itself from AWS_PROFILE: no docker login, nothing stored in the credsStore (pass/GPG).
  if grep -q "\"$registry\": *\"ecr-login\"" "${DOCKER_CONFIG:-$HOME/.docker}/config.json" 2>/dev/null; then
    return 0
  fi
  aws ecr get-login-password --region "$REGION" | docker login --username AWS --password-stdin "$registry" >/dev/null
}

image_tag() { # svc
  local dir="$PROJECTS/$1" sha
  if sha="$(git -C "$dir" rev-parse --short HEAD 2>/dev/null)"; then
    [[ -n "$(git -C "$dir" status --porcelain 2>/dev/null)" ]] && sha="$sha-dirty-$(date +%Y%m%d%H%M%S)"
    echo "$sha"
  else
    date +%Y%m%d%H%M%S
  fi
}

# The deployed tag of a project lives in SSM /<project>/<env>/image-tag/<svc>: a CI deploy cannot commit
# envs/<env>/services/<svc>.json, so the json is only a local copy, refreshed before every apply.
tag_param() { echo "/$PROJECT/${2:-$ENV}/image-tag/$1"; } # svc [env]
get_tag() { # svc [env] -> SSM value, else the env json
  local env="${2:-$ENV}" v
  v="$(aws ssm get-parameter --name "$(tag_param "$1" "$env")" --query Parameter.Value --output text 2>/dev/null || true)"
  [[ -n "$v" && "$v" != None ]] || v="$(json_get "$ROOT/envs/$env/services/$1.json" image_tag 2>/dev/null || true)"
  echo "$v"
}
set_tag() { # svc tag ("" removes it)
  json_set "$ENV_DIR/services/$1.json" image_tag "\"$2\""
  if [[ -n "$2" ]]; then
    aws ssm put-parameter --name "$(tag_param "$1")" --type String --overwrite --value "$2" >/dev/null
  else
    aws ssm delete-parameter --name "$(tag_param "$1")" >/dev/null 2>&1 || true
  fi
}
pull_tags() { # svc... : SSM -> env json, so terraform never applies a stale tag
  local s v
  for s in "$@"; do
    in_env "$s" || continue
    v="$(aws ssm get-parameter --name "$(tag_param "$s")" --query Parameter.Value --output text 2>/dev/null || true)"
    [[ -n "$v" && "$v" != None ]] && json_set "$ENV_DIR/services/$s.json" image_tag "\"$v\""
  done
  return 0
}

build_push() { # svc...  (ECR is shared: the tag is recorded only in this environment)
  ecr_login
  local svc repo tag
  for svc in "$@"; do
    [[ -f "$PROJECTS/$svc/Dockerfile" ]] || die "$svc: no Dockerfile in $PROJECTS/$svc"
    repo="$(account).dkr.ecr.$REGION.amazonaws.com/$PROJECT/$svc"
    tag="$(image_tag "$svc")"
    say "build $svc:$tag"
    docker build --platform linux/amd64 --build-arg GIT_SHA="$tag" -t "$repo:$tag" "$PROJECTS/$svc"
    docker push "$repo:$tag" >/dev/null
    set_tag "$svc" "$tag"
  done
}

run_task() { # family overrides-json log-stream-prefix container -> waits, prints logs, fails on non-zero exit
  local family="$1" overrides="$2" prefix="$3" container="$4" subnets sg arn code cluster
  tf_init platform
  cluster="$(pout cluster)"
  subnets="$(tf platform output -json public_subnets | python3 -c 'import json,sys; print(",".join(json.load(sys.stdin)))')"
  sg="$(pout services_security_group)"
  arn="$(aws ecs run-task --cluster "$cluster" --launch-type FARGATE --task-definition "$family" \
    --network-configuration "awsvpcConfiguration={subnets=[$subnets],securityGroups=[$sg],assignPublicIp=ENABLED}" \
    --overrides "$overrides" --query 'tasks[0].taskArn' --output text)"
  aws ecs wait tasks-stopped --cluster "$cluster" --tasks "$arn"
  aws logs get-log-events --log-group-name "$(pout ops_log_group)" \
    --log-stream-name "$prefix/$container/${arn##*/}" --query 'events[].message' --output text 2>/dev/null | tr '\t' '\n' || true
  code="$(aws ecs describe-tasks --cluster "$cluster" --tasks "$arn" --query 'tasks[0].containers[0].exitCode' --output text)"
  [[ "$code" == "0" ]] || die "task $family exited with $code"
}

run_db_init() { # svc
  local family; family="$(out "$1" db_init_task)"
  [[ -n "$family" ]] || return 0
  say "$1: databases and roles (db-init task)"
  run_task "$family" '{}' "db-init-$1" psql
}

wait_stable() { # svc...
  [[ "$(json_get "$ENV_FILE" running)" != "false" ]] || return 0
  say "waiting for ECS services: $*"
  aws ecs wait services-stable --cluster "$(pout cluster)" --services "$@" \
    || warn "not stable yet; ./infra.sh status / ./infra.sh logs <service>"
}

apply_services() { # svc... (apply + db-init each)
  local svc
  for svc in "$@"; do
    say "terraform apply $ENV/$svc"
    tf_run apply "$svc" -auto-approve
    run_db_init "$svc"
  done
}

cmd_deploy() { # [svc...]  build + push + apply (global, platform, the projects)
  ensure_env
  local targets=("$@") s
  [[ ${#targets[@]} -gt 0 ]] || read -ra targets <<< "$(env_services)"
  [[ ${#targets[@]} -gt 0 ]] || die "'$ENV' has no projects (envs/$ENV/services/); ./infra.sh add-service <name>"
  for s in "${targets[@]}"; do require_in_env "$s"; done
  gen_env
  say "terraform apply global (ECR)"
  tf_run apply global -auto-approve >/dev/null
  build_push "${targets[@]}"
  say "terraform apply $ENV/platform"
  tf_run apply platform -auto-approve
  apply_services "${targets[@]}"
  sync_scheduler
  wait_stable "${targets[@]}"
  cmd_outputs
}

cmd_ci_deploy() { # svc [checkout dir]: one project from CI (GitHub Actions, OIDC role)
  # Builds ../<svc> (or the given checkout, whose folder must be named <svc>), pushes <sha7>, records the
  # tag in SSM and applies only that project's stack + db-init. Never global, platform or the scheduler:
  # those stay laptop-only. An environment that is down (destroyed, paused) is skipped, not an error.
  local svc="${1:-}" dir="${2:-}"
  [[ -n "$svc" ]] || die "usage: ci-deploy <svc> [path to its checkout]"
  [[ -f "$ENV_FILE" ]] || die "no environment '$ENV' (envs/$ENV/env.json)"
  if [[ -n "$dir" ]]; then
    [[ "$(basename "$dir")" == "$svc" ]] || die "the checkout folder must be named $svc ($dir)"
    PROJECTS="$(cd "$(dirname "$dir")" && pwd)"
  fi
  require_in_env "$svc"
  if [[ "$(json_get "$ENV_FILE" running)" == "false" ]] || ! has_state platform; then
    say "SKIP: '$ENV' is down (no platform or paused); nothing deployed"
    return 0
  fi
  gen_env "$svc"
  pull_tags $(env_services)
  build_push "$svc"
  apply_services "$svc"
  say "waiting for ECS service $svc"
  tf_init platform # pout reads the platform outputs; db-init (which also inits it) only runs for Postgres projects
  aws ecs wait services-stable --cluster "$(pout cluster)" --services "$svc" \
    || die "$svc did not become stable; ./infra.sh logs $svc"
  say "$svc $(get_tag "$svc") is running in '$ENV': $(pout api_url)/$svc/actuator/health"
}

cmd_promote() { # from-env [svc...]: run the image tags of another environment here, no rebuild
  local from="${1:-}"; shift || true
  [[ -n "$from" && -d "$ROOT/envs/$from" ]] || die "usage: promote <from-env> [svc...]  (e.g. ENV=prod ./infra.sh promote dev)"
  ensure_env
  local targets=("$@") s tag
  [[ ${#targets[@]} -gt 0 ]] || read -ra targets <<< "$(env_services)"
  for s in "${targets[@]}"; do
    require_in_env "$s"
    tag="$(get_tag "$s" "$from")"
    [[ -n "$tag" ]] || die "$s has no image_tag in $from"
    say "$s: $from -> $ENV ($tag)"
    set_tag "$s" "$tag"
  done
  gen_env
  tf_run apply platform -auto-approve
  apply_services "${targets[@]}"
  sync_scheduler
  wait_stable "${targets[@]}"
}

stacks_for() { # [stack] -> list of stacks (default: global platform + every project)
  if [[ -n "${1:-}" && "$1" != all ]]; then
    case "$1" in global|platform|scheduler) ;; *) require_in_env "$1" ;; esac
    echo "$1"
  else
    echo "global platform $(env_services)"
  fi
}

cmd_apply() { # [global|platform|<svc>|all] [terraform args...]
  local which="${1:-all}"; shift || true
  ensure_env; gen_env
  pull_tags $(env_services)
  local s
  for s in $(stacks_for "$which"); do
    say "terraform apply $([[ $s == global ]] && echo global || echo "$ENV/$s")"
    tf_run apply "$s" "$@"
    case "$s" in global|platform|scheduler) ;; *) run_db_init "$s" ;; esac
  done
  [[ "$which" == all || "$which" == platform ]] && sync_scheduler
  return 0
}

cmd_plan() { # [global|platform|<svc>|all] [terraform args...]
  local which="${1:-all}"; shift || true
  ensure_env; gen_env
  pull_tags $(env_services)
  local s
  for s in $(stacks_for "$which"); do
    say "terraform plan $([[ $s == global ]] && echo global || echo "$ENV/$s")"
    tf_run plan "$s" "$@"
  done
}

cmd_add_service() { # name [--private] [--on-demand] [--cpu N] [--memory N]
  local name="${1:-}"; shift || true
  [[ -n "$name" ]] || die "usage: add-service <name> [--private] [--on-demand] [--cpu 512] [--memory 1024]"
  local yml="$PROJECTS/$name/src/main/resources/application.yaml"
  [[ -f "$yml" ]] || yml="${yml%.yaml}.yml"
  [[ -f "$yml" ]] || die "$name: no application.yaml in $PROJECTS/$name"
  local public=true spot=true cpu=512 memory=1024
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --private) public=false ;;
      --on-demand) spot=false ;;
      --cpu) cpu="$2"; shift ;;
      --memory) memory="$2"; shift ;;
      *) die "unknown option $1" ;;
    esac; shift
  done
  # catalog entry (shared by every environment); kept as is when the project is already there
  python3 - "$ROOT/services.json" "$name" "$yml" "$public" "$spot" "$cpu" "$memory" <<'EOF'
import json, sys, yaml
path, name, yml, public, spot, cpu, memory = sys.argv[1:8]
d = json.load(open(path))
if name in d:
    print(f"services.json: {name} already in the catalog"); sys.exit(0)
port = (yaml.safe_load(open(yml)) or {}).get("server", {}).get("port")
if not port: sys.exit(f"{name}: server.port missing in {yml}")
d[name] = {"port": int(port), "public": public == "true", "cpu": int(cpu), "memory": int(memory),
           "spot": spot == "true", "env": {}}
json.dump(d, open(path, "w"), indent=2); open(path, "a").write("\n")
print(f"services.json: {name} port {port} public={public}")
EOF
  ensure_env
  [[ -f "$ENV_DIR/services/$name.json" ]] || printf '{\n  "image_tag": ""\n}\n' > "$ENV_DIR/services/$name.json"
  say "$name added to '$ENV' (envs/$ENV/services/$name.json)"
  cmd_deploy "$name"
}

cmd_remove_service() { # name: destroys this project's stack in this environment only
  local name="${1:-}"; [[ -n "$name" ]] || die "usage: remove-service <name>"
  require_in_env "$name"
  [[ "$name" != identity ]] || die "identity backs the Cognito token Lambda; destroy the environment instead"
  gen_env
  say "terraform destroy $ENV/$name (ECS service, route, bucket, SSM secrets)"
  tf_run destroy "$name" -auto-approve
  set_tag "$name" ""
  rm -f "$ENV_DIR/services/$name.json"
  say "terraform apply $ENV/platform (dashboard without $name)"
  tf_run apply platform -auto-approve >/dev/null
  sync_scheduler
  say "$name removed from '$ENV' (still in services.json and its ECR repository for other environments)"
  warn "a Postgres database of $name stays in RDS until the environment is destroyed"
}

cmd_destroy() {
  local yes="${1:-}"
  if [[ "$yes" != "-y" ]]; then
    read -r -p "Destroy the whole '$ENV' environment (databases included)? type $ENV: " answer
    [[ "$answer" == "$ENV" ]] || die "aborted"
  fi
  gen_env
  local s
  for s in $(env_services); do
    if has_state "$s"; then
      say "terraform destroy $ENV/$s"
      tf_run destroy "$s" -auto-approve
    else
      say "$ENV/$s: nothing deployed"
    fi
    set_tag "$s" ""
  done
  if has_state platform; then
    say "terraform destroy $ENV/platform"
    tf_run destroy platform -auto-approve
  else
    say "$ENV/platform: nothing deployed"
  fi
  say "'$ENV' destroyed (envs/$ENV/ files, ECR images, state buckets, Route53 zone and the scheduler are kept)"
}

# ---------------- scheduler: nightly destroy + destroy when over budget ----------------
# envs/<env>/env.json "auto_destroy": {"enabled": true, "schedule": "cron(0 19 * * ? *)",
#   "timezone": "Europe/Sarajevo", "on_budget": true}. A CodeBuild project runs
#   ./infra.sh destroy -y from infra/ as uploaded to the env's state bucket (scheduler/infra.zip).

scheduler_wanted() {
  python3 -c 'import json,sys; a=json.load(open(sys.argv[1])).get("auto_destroy") or {}; sys.exit(0 if a.get("enabled") or a.get("on_budget") else 1)' "$ENV_FILE"
}

upload_source() { # infra/ without terraform caches -> s3://<env bucket>/scheduler/infra.zip
  local zip; zip="$(mktemp --suffix=.zip)"
  python3 - "$ROOT" "$zip" <<'PY'
import os, sys, zipfile
root, out = sys.argv[1], sys.argv[2]
skip = {".tfdata", ".terraform", ".build", ".git", ".idea"}
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    for d, dirs, files in os.walk(root):
        dirs[:] = [x for x in dirs if x not in skip]
        for f in files:
            full = os.path.join(d, f)
            info = zipfile.ZipInfo.from_file(full, os.path.relpath(full, root))
            with open(full, "rb") as fh:
                z.writestr(info, fh.read(), zipfile.ZIP_DEFLATED)  # keeps the exec bit of infra.sh
PY
  aws s3 cp "$zip" "s3://$(env_bucket)/scheduler/infra.zip" --only-show-errors
  rm -f "$zip"
}

sync_scheduler() { # create/update or remove the scheduler stack of ENV after a config or deploy change
  [[ "${INFRA_NO_GEN:-}" == 1 ]] && return 0 # inside CodeBuild
  if scheduler_wanted; then
    say "scheduler $ENV (auto destroy): upload infra/, terraform apply $ENV/scheduler"
    upload_source
    tf_run apply scheduler -auto-approve >/dev/null
  elif has_state scheduler; then
    say "terraform destroy $ENV/scheduler (auto_destroy off)"
    tf_run destroy scheduler -auto-approve >/dev/null
  fi
}

cmd_scheduler() { # on|off|run|status
  ensure_env
  local project="$PROJECT-$ENV-destroy"
  case "${1:-status}" in
    on)  json_set "$ENV_FILE" auto_destroy "$(python3 -c 'import json,sys; a=json.load(open(sys.argv[1])).get("auto_destroy") or {}; a["enabled"]=True; print(json.dumps(a))' "$ENV_FILE")"
         sync_scheduler; cmd_scheduler status ;;
    off) json_set "$ENV_FILE" auto_destroy "$(python3 -c 'import json,sys; a=json.load(open(sys.argv[1])).get("auto_destroy") or {}; a["enabled"]=False; print(json.dumps(a))' "$ENV_FILE")"
         sync_scheduler; say "nightly destroy of '$ENV' is off (on_budget unchanged; envs/$ENV/env.json)" ;;
    run) [[ "$ENV" != prod ]] || warn "this destroys PROD"
         say "starting $project now (destroys '$ENV')"
         aws codebuild start-build --project-name "$project" --query 'build.id' --output text ;;
    status)
         say "envs/$ENV/env.json auto_destroy: $(json_get "$ENV_FILE" auto_destroy)"
         aws scheduler get-schedule --name "$project" --group-name default \
           --query '[State,ScheduleExpression,ScheduleExpressionTimezone]' --output text 2>/dev/null \
           || say "no schedule in AWS (./infra.sh scheduler on)"
         local ids; ids="$(aws codebuild list-builds-for-project --project-name "$project" --max-items 5 --query 'ids' --output text 2>/dev/null | grep -v None || true)"
         [[ -z "$ids" ]] || aws codebuild batch-get-builds --ids $ids \
           --query 'builds[].[startTime,buildStatus,initiator]' --output table ;;
    *) die "usage: scheduler on|off|run|status" ;;
  esac
}

cmd_pause() {
  ensure_env; json_set "$ENV_FILE" running false; cmd_apply all -auto-approve
  local db; db="$(pout rds_identifier)"
  [[ -n "$db" ]] && aws rds stop-db-instance --db-instance-identifier "$db" >/dev/null 2>&1 && say "RDS stopping (AWS restarts it after 7 days)"
  say "paused: services at 0 tasks"
}

cmd_resume() {
  ensure_env
  tf_init platform
  local db; db="$(pout rds_identifier)"
  [[ -n "$db" ]] && aws rds start-db-instance --db-instance-identifier "$db" >/dev/null 2>&1 && {
    say "RDS starting"; aws rds wait db-instance-available --db-instance-identifier "$db"; }
  json_set "$ENV_FILE" running true; cmd_apply all -auto-approve
  read -ra all <<< "$(env_services)"; wait_stable "${all[@]}"
}

cmd_status() {
  tf_init platform
  local svcs; svcs="$(env_services)"
  say "environment '$ENV': $svcs"
  aws ecs describe-services --cluster "$(pout cluster)" --services $svcs \
    --query 'services[].[serviceName,status,desiredCount,runningCount,pendingCount,deployments[0].rolloutState]' \
    --output table
  aws ecs describe-services --cluster "$(pout cluster)" --services mongodb \
    --query 'services[].[serviceName,status,desiredCount,runningCount]' --output text 2>/dev/null || true
}

cmd_logs() { # svc [since] [-f]
  local svc="${1:-}"; [[ -n "$svc" ]] || die "usage: logs <service|pre-token|api|ops> [15m] [-f]"
  local follow=(); [[ "${3:-}" == "-f" || "${2:-}" == "-f" ]] && follow=(--follow)
  local since="${2:-15m}"; [[ "$since" == "-f" ]] && since=15m
  local group
  case "$svc" in
    pre-token) group="/aws/lambda/$PROJECT-$ENV-pre-token" ;;
    api) group="/$PROJECT/$ENV/api-gateway" ;;
    ops|mongodb|db-init|sql) group="/$PROJECT/$ENV/ops" ;;
    *) group="/$PROJECT/$ENV/$svc" ;;
  esac
  aws logs tail "$group" --since "$since" --format short "${follow[@]}"
}

cmd_dashboard() {
  tf_init platform
  say "CloudWatch dashboard ($ENV)"; echo "    $(pout dashboard_url)"
  say "Logs Insights (saved queries: $PROJECT-$ENV/...)"; echo "    $(pout logs_insights_url)"
}

cmd_outputs() { # [global|platform|<svc>]
  local s
  if [[ -n "${1:-}" ]]; then tf_init "$1"; tf "$1" output; return; fi
  say "$ENV/platform"; tf_init platform; tf platform output
  for s in $(env_services); do say "$ENV/$s"; tf_init "$s"; tf "$s" output; done
}

cmd_sql() { # db "sql"
  local db="${1:-}" sql="${2:-}"; [[ -n "$db" && -n "$sql" ]] || die "usage: sql <db> \"<sql>\""
  tf_init platform
  local family; family="$(pout sql_task)"; [[ -n "$family" ]] || die "'$ENV' has no Postgres"
  local overrides
  overrides="$(python3 -c '
import json, sys
db, sql = sys.argv[1], sys.argv[2]
cmd = "export PGPASSWORD=\"$PG_MASTER\"; psql -v ON_ERROR_STOP=1 -h \"$PGHOST\" -U postgres -d \"$DB\" -c \"$SQL\""
print(json.dumps({"containerOverrides": [{"name": "psql", "command": ["sh", "-c", cmd],
      "environment": [{"name": "DB", "value": db}, {"name": "SQL", "value": sql}]}]}))' "$db" "$sql")"
  run_task "$family" "$overrides" sql psql
}

cmd_create_user() { # email first last [group]
  local email="${1:-}" first="${2:-}" last="${3:-}" group="${4:-SUPER-ADMINISTRATOR}"
  [[ -n "$email" && -n "$first" && -n "$last" ]] || die "usage: create-user <email> <first> <last> [group]"
  [[ "$email$first$last$group" =~ ^[A-Za-z0-9@._+\ -]+$ ]] || die "only letters, digits, @ . _ + - allowed"
  say "identity user $email in $group ($ENV)"
  cmd_sql identity "INSERT INTO identity.\"user\" (entity_id, first_name, last_name, email, status, created_by, created_utc)
SELECT upper(substr(md5(random()::text), 1, 7)), '$first', '$last', '$email', 1, 'infra', now()
WHERE NOT EXISTS (SELECT 1 FROM identity.\"user\" WHERE lower(email) = lower('$email') AND status <> 2);
INSERT INTO identity.user_group (user_id, group_id, created_by, created_utc)
SELECT u.id, g.id, 'infra', now() FROM identity.\"user\" u, identity.\"group\" g
WHERE lower(u.email) = lower('$email') AND u.status <> 2 AND g.entity_id = '$group' ON CONFLICT DO NOTHING;"
  say "Cognito user (temporary password goes to $email)"
  aws cognito-idp admin-create-user --user-pool-id "$(pout cognito_user_pool_id)" --username "$email" \
    --user-attributes Name=email,Value="$email" Name=email_verified,Value=true Name=given_name,Value="$first" Name=family_name,Value="$last" \
    --desired-delivery-mediums EMAIL --query 'User.UserStatus' --output text
}

cmd_token() { # email password -> prints the access token (USER_PASSWORD_AUTH)
  local email="${1:-}" password="${2:-}"; [[ -n "$email" && -n "$password" ]] || die "usage: token <email> <password>"
  tf_init platform
  aws cognito-idp initiate-auth --client-id "$(pout cognito_client_id)" --auth-flow USER_PASSWORD_AUTH \
    --auth-parameters USERNAME="$email",PASSWORD="$password" --query 'AuthenticationResult.AccessToken' --output text
}

cmd_domain() { # on|off
  ensure_env
  case "${1:-}" in
    on) json_set "$ENV_FILE" enable_custom_domain true ;;
    off) json_set "$ENV_FILE" enable_custom_domain false ;;
    *) die "usage: domain on|off" ;;
  esac
  cmd_apply all -auto-approve # services too: their Swagger server url is the API domain
}

cmd_envs() {
  local d
  for d in "$ROOT"/envs/*/; do
    printf '%-8s %s\n' "$(basename "$d")" "$(ls "$d/services" 2>/dev/null | sed 's/\.json$//' | tr '\n' ' ')"
  done
}

cmd_help() {
  cat <<EOF
Usage: [ENV=dev|prod|...] [AWS_PROFILE=indirkaric] ./infra.sh <command>     (ENV default: dev)
   or: cd envs/<env> && ./infra <command>                                    (folder = ENV)

  envs                          environments and their projects (envs/<env>/services/*.json)
  bootstrap                     state buckets (global + ENV) + Route53 zone for $DOMAIN (once per env)
  deploy [svc...]               build + push images, apply global, platform, projects, db-init
  ci-deploy <svc> [checkout]    GitHub Actions: build + push one project, apply only its stack (SKIP when ENV is down)
  promote <from-env> [svc...]   run <from-env>'s image tags in ENV (no rebuild), e.g. ENV=prod ./infra.sh promote dev
  apply | plan [global|platform|<svc>|all] [tf args]
                                terraform only, one stack or all of ENV (config changes, no build)
  add-service <name> [--private] [--on-demand] [--cpu N] [--memory N]
                                put ../<name> into ENV (and into services.json) and deploy it
  remove-service <name>         destroy that project's stack in ENV only
  pause | resume                scale ENV to 0 and stop RDS / bring it back
  destroy [-y]                  delete ENV: every project stack, then platform (keeps ECR, state, DNS, scheduler)
  scheduler on|off|run|status   nightly destroy of ENV (auto_destroy in env.json; also on budget overrun)
  status | outputs [stack]      ECS state / URLs, Cognito ids, buckets
  logs <svc|pre-token|api|ops> [15m] [-f]   CloudWatch logs in the terminal (-f follows)
  dashboard                     CloudWatch dashboard + Logs Insights links of ENV
  sql <db> "<sql>"              run SQL in ENV's RDS from inside the VPC
  create-user <email> <first> <last> [group]   identity user + Cognito user
  token <email> <password>      access token for curl tests
  domain on|off                 api.$DOMAIN (prod) / api-<env>.$DOMAIN (after the registrar uses Route53)
EOF
}

cmd="${1:-help}"; shift || true
case "$cmd" in
  envs) cmd_envs ;;
  bootstrap) cmd_bootstrap "$@" ;;
  deploy) cmd_deploy "$@" ;;
  ci-deploy) cmd_ci_deploy "$@" ;;
  promote) cmd_promote "$@" ;;
  apply) cmd_apply "$@" ;;
  plan) cmd_plan "$@" ;;
  add-service) cmd_add_service "$@" ;;
  remove-service) cmd_remove_service "$@" ;;
  destroy) cmd_destroy "$@" ;;
  scheduler) cmd_scheduler "$@" ;;
  pause) cmd_pause ;;
  resume) cmd_resume ;;
  status) cmd_status ;;
  logs) cmd_logs "$@" ;;
  outputs) cmd_outputs "$@" ;;
  dashboard) cmd_dashboard ;;
  sql) cmd_sql "$@" ;;
  create-user) cmd_create_user "$@" ;;
  token) cmd_token "$@" ;;
  domain) cmd_domain "$@" ;;
  help|-h|--help) cmd_help ;;
  *) die "unknown command $cmd (./infra.sh help)" ;;
esac
