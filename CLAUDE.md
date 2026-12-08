# infra

AWS environment of the platform (Terraform + `infra.sh`). Not a service. Talk to the user in
Bosnian; files in English. AWS profile `indirkaric` (account 961078368972), region `eu-west-1`,
domain `indirkaric.site` (registrar Namecheap, DNS in Route53).

## Architecture (cheapest that still fits the platform)

| Dev (docker compose) | AWS |
|---|---|
| Keycloak | Cognito user pool (Essentials) + pre-token Lambda V2 |
| Postgres container | RDS Postgres 16 `db.t4g.micro`, one db + role per service (db-init task) |
| MongoDB container | `mongo:8.0` on Fargate + EFS (DocumentDB is ~60 USD/month) |
| LocalStack S3 | one private S3 bucket per service with `storage.bucket`, IAM task role |
| `*.factory.local` aliases | the same aliases: Cloud Map private DNS `factory.local` (`identity.factory.local`, `mongodb.factory.local`, `database.factory.local` = CNAME to RDS) |
| host ports | HTTP API Gateway + VPC link -> Cloud Map (no ALB), Cognito JWT authorizer |

- No NAT gateway: tasks run in public subnets with a public IP for image pulls; the services SG
  accepts only the VPC CIDR. RDS, EFS, Lambda: isolated subnets.
- API Gateway removes `service-communication-id` and `user-id`; those headers only exist inside
  the VPC. Routes: `ANY /<service>/{proxy+}` for services with `"public": true`.
- Pre-token Lambda: `GET identity /identity/v1/users?email=&expand=groups&status=1` with
  `service-communication-id` = `identity_caller_id` (default `Profile.Identity`, READ-USER), then
  sets `scope` (permissions), `permission_groups`, `user_id` in ID token and access token.
- Java apps: Fargate Spot 0.5 vCPU / 1 GB; Mongo on regular Fargate.
- Swagger + actuator without a token (`public_docs`, default true in every env):
  `<api>/<svc>/swagger-ui/index.html`, `<api>/<svc>/v3/api-docs`, `<api>/<svc>/actuator/health`.
  The gateway strips `/<svc>` and sends `X-Forwarded-Prefix`; services run with
  `SERVER_FORWARDHEADERSSTRATEGY=framework` and `OPENAPI_SERVERURL=<api url>`, which fills
  `@Server(url = "${openapi.server-url:/}")` (locally it stays `/`). Turning the domain on re-applies services.

## Layout: environments x projects

```
infra/
  services.json                    catalog of projects (port, public, default cpu/memory/spot, env)
  account.json                     account-wide: monthly budget (USD) and alert emails
  envs/<env>/infra                 ./infra <command> = infra.sh in this env (cd envs/prod && ./infra deploy)
  envs/<env>/env.json              environment settings (vpc_cidr, running, domain, CORS, RDS size, ...)
  envs/<env>/services/<svc>.json   project <svc> runs in <env>: image_tag + overrides (cpu, memory, count, env)
  generated/<svc>.json             scripts/gen_env.py: application.yaml -> env + SSM secrets + dbs/buckets
  terraform/modules/config         reads the files above (defaults for env.json live here)
  terraform/modules/service        one ECS service + Cloud Map + task role + logs
  terraform/stacks/global          ECR repo per project + monthly budget, shared by all envs
                                                                              -> [global] factory/global.tfstate
  terraform/stacks/platform        VPC, ECS cluster, Cognito + Lambda, API, RDS, Mongo, psql task
                                                                              -> [env] factory/<env>/platform.tfstate
  terraform/stacks/service         one project in one env: ECS service, API route, SSM passwords,
                                   db-init task, S3 bucket; reads platform remote state
                                                                              -> [env] factory/<env>/services/<svc>.tfstate
  terraform/stacks/scheduler       auto destroy of one env (CodeBuild + schedule + budget Lambda)
                                                                              -> [env] factory/<env>/scheduler.tfstate
  lambda/pre-token/index.mjs       Cognito trigger
```

- Environments: `dev` (10.30.0.0/16, api-dev.indirkaric.site) and `prod` (10.20.0.0/16, api.indirkaric.site).
  New env: `ENV=staging ./infra.sh deploy` creates `envs/staging/` with every project; give it its own `vpc_cidr`.
- A project is in an env exactly when `envs/<env>/services/<svc>.json` exists.
- Images are built once into the shared ECR; `ENV=prod ./infra.sh promote dev` runs dev's tags in prod.
- State buckets, one per environment: `[env]` = `factory-tfstate-<account>-<env>`, `[global]` =
  `factory-tfstate-<account>-global` (ECR, budget). `ENV=<env> ./infra.sh bootstrap` creates both.
  S3 lockfile; local terraform dirs in `.tfdata/<env>/<stack>`.
- Apply order: global -> platform -> projects (identity first). Destroy: projects -> platform.

## CI deploy (GitHub Actions)

- Service repos call `.github/workflows/deploy-service.yml` (reusable, this repo is public: no secrets
  here). OIDC role `factory-github-deploy` (`stacks/global/github.tf`) trusts
  `repo:<owner>/<svc>:environment:<env>` for every project x `envs/<env>/`.
- `./infra.sh ci-deploy <svc> [checkout]`: build + push, SSM tag, apply that project + db-init, wait
  stable. No global/platform/scheduler apply. Env down -> `SKIP`, exit 0.
- Image tag source of truth: SSM `/factory/<env>/image-tag/<svc>` (`set_tag`/`pull_tags`); the json
  `image_tag` is a local copy. `gen_env.py ... <svc>` generates one project only (CI); the config
  module gives `null` for a missing `generated/<svc>.json` and the platform stack fails on it.

## Cost guard: budget + auto destroy

- `account.json`: monthly budget (default 20 USD, usage before Free plan credits). Emails at 50/80/100%
  and at 100% forecast; at 100% actual it publishes to SNS `factory-budget-exceeded`.
- `envs/<env>/env.json` `"auto_destroy": {"enabled", "schedule", "timezone", "on_budget"}`; dev:
  every day `cron(0 19 * * ? *)` Europe/Sarajevo, and on budget overrun. Prod has none.
- The scheduler stack (outside platform, so it survives) runs CodeBuild `factory-<env>-destroy`:
  `./infra.sh destroy -y` on infra/ uploaded to `s3://<env bucket>/scheduler/infra.zip` by every
  deploy/apply (generated/ as uploaded, `INFRA_NO_GEN=1`). Destroy skips stacks with empty state.
- `./infra.sh scheduler on|off|run|status`; logs `/factory/<env>/scheduler`. Back up: `./infra.sh deploy`
  (new Cognito pool and empty databases: `create-user` again).

## Monitoring (CloudWatch, per environment)

- Dashboard `factory-<env>` (platform stack, `monitoring.tf`): errors/warnings of all projects,
  API Gateway count/4xx/5xx/latency + failing requests, pre-token Lambda, ECS CPU/memory per project,
  RDS, and the latest log lines of each project. `./infra dashboard` prints the link.
- Saved Logs Insights queries `factory-<env>/...`: errors, one request by correlation-id, api 4xx-5xx,
  api latency by path, one per project.
- Terminal: `./infra logs <svc|api|ops|pre-token> [15m] [-f]`.
- Retention: `log_retention_days` in env.json (dev 7, prod 14). 3 dashboards per account are free.

## Commands (`./infra.sh help`)

`bootstrap` (once per env) -> `deploy` -> `create-user <email> <first> <last> [group]`. `ENV` defaults to `dev`.
`deploy <svc>` rebuilds one project; `ci-deploy <svc>` is the GitHub Actions variant; `add-service <name>` registers `../<name>` and puts it in ENV;
`remove-service <name>` destroys its stack in ENV only; `plan|apply [global|platform|<svc>]`;
`pause`/`resume` (0 tasks, RDS stopped); `destroy` (asks for the env name; `-y` skips: only with
the user's explicit yes); `envs` lists environments and their projects.

## New service on AWS

1. Create it as usual (`software-factory new <name> java`, `development/scripts/add-service.sh`):
   `../<name>` with `Dockerfile` and `application.yaml` (`server.port`, `client.*.base-uri` aliases).
2. If it calls another service with `service-communication-id`, the callee must trust that id
   (its `TRUSTED_CLIENTS`) - same code change as in development.
3. `./infra.sh add-service <name>` (`--private` = no API Gateway route), per env: `ENV=prod ./infra.sh add-service <name>`.
   Later changes: `./infra.sh deploy <name>`.

## Rules

- Never `destroy`, `remove-service`, `pause` or `scheduler run` without the user's yes in chat.
  Never turn on `auto_destroy` for prod.
- Secrets only in SSM (`/factory/<env>/...`), never in services.json or envs/*.json.
- A Postgres database belongs to one project (its SSM password lives in that project's stack).
- A new env var: change the service's application.yaml (or `env` in services.json for every AWS env,
  `env` in envs/<env>/services/<svc>.json for one env).
- Liquibase seeds are context `dev`; `SPRING_LIQUIBASE_CONTEXTS` stays `dev,test` until identity
  seeds for `pro` exist.
