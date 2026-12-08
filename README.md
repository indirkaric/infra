# infra

AWS environments of the platform: Terraform split by environment and project, driven by one script,
`infra.sh`. Region `eu-west-1`, AWS profile `indirkaric`, domain `indirkaric.site`.

The service repositories live next to this folder (`../identity`, `../profile`, ...). `infra.sh`
builds their Docker images from there.

## Prerequisites

- `aws` CLI with the profile `indirkaric` (`aws sts get-caller-identity --profile indirkaric`)
- `terraform`, `docker` (with buildx for `linux/amd64`), `python3` with `PyYAML`

## How it is organised

```
infra/
  infra.sh                         the only entry point (./infra.sh help)
  services.json                    catalog of services: port, public, cpu, memory, spot, env
  account.json                     monthly budget (USD) and alert emails
  envs/<env>/env.json              one environment: vpc_cidr, domain, CORS, RDS size, auto_destroy, ...
  envs/<env>/services/<svc>.json   <svc> runs in <env>: image_tag + overrides (cpu, memory, count, env)
  envs/<env>/infra                 shortcut: cd envs/prod && ./infra deploy  ==  ENV=prod ./infra.sh deploy
  generated/<svc>.json             generated from the service's application.yaml (not committed, never edit)
  terraform/stacks/global          ECR repository per service + budget (one for the whole account)
  terraform/stacks/platform        VPC, ECS cluster, Cognito + pre-token Lambda, HTTP API, RDS, Mongo, dashboard
  terraform/stacks/service         one service in one environment: ECS service, API route, SSM secrets, db, S3 bucket
  terraform/stacks/scheduler       automatic destroy of an environment (schedule and budget overrun)
  lambda/pre-token/                Cognito trigger that puts permissions and user_id into the tokens
```

Key ideas:

- **Environment** = folder in `envs/` (`dev`, `prod`). `ENV=<name>` selects it; the default is `dev`.
- **A service runs in an environment exactly when `envs/<env>/services/<svc>.json` exists.**
- Every stack has its own Terraform state (S3 bucket per environment), so deploying one service
  never touches the others. Apply order: global -> platform -> services (identity first).
- Images are built once into the shared ECR; `promote` runs the same tags in another environment.
- Services find each other with the same `*.factory.local` names as in local development
  (Cloud Map), so no code changes are needed for AWS.
- Public services get the route `ANY /<svc>/{proxy+}` on the API Gateway with a Cognito JWT
  authorizer. Swagger and actuator health are open:
  `<api>/<svc>/swagger-ui/index.html`, `<api>/<svc>/actuator/health`.
- Secrets live only in SSM Parameter Store (`/factory/<env>/...`), never in the JSON files.

| Environment | VPC | API |
|---|---|---|
| dev | 10.30.0.0/16 | https://api-dev.indirkaric.site |
| prod | 10.20.0.0/16 | https://api.indirkaric.site |

## Everyday use

Run everything from `infra/`. Prefix with `ENV=prod` for production.

```bash
./infra.sh envs                     # environments and their services
./infra.sh deploy                   # build + deploy everything in dev
./infra.sh deploy profile           # rebuild and deploy one service
./infra.sh status                   # ECS state of every service
./infra.sh outputs                  # API URL, Cognito ids, buckets
./infra.sh logs profile 15m -f      # follow a service's logs (also: api, pre-token, ops)
./infra.sh dashboard                # CloudWatch dashboard link
./infra.sh plan profile             # terraform plan of one stack (global | platform | <svc>)
./infra.sh apply platform           # terraform only, no image build (config changes)
```

Production:

```bash
ENV=prod ./infra.sh promote dev            # run dev's image tags in prod (no rebuild)
ENV=prod ./infra.sh promote dev profile    # only one service
ENV=prod ./infra.sh deploy profile         # or build and deploy directly
```

Users and tokens:

```bash
./infra.sh create-user ana@example.com Ana Anic ADMIN    # identity user + Cognito user
./infra.sh token ana@example.com '<password>'           # access token for curl tests
```

## Adding a new service

1. Create the service next to this folder, as usual (`/software-factory new <name> java`).
   It needs `../<name>/Dockerfile` and `../<name>/src/main/resources/application.yaml` with
   `server.port`. Calls to other services use the `*.factory.local` base URIs, as in development.
2. If it calls another service with `service-communication-id`, the called service must trust
   that id (`TRUSTED_CLIENTS`) - the same change as in development.
3. Add it to dev and deploy it (5-15 minutes):

   ```bash
   ./infra.sh add-service <name>
   ```

   This adds `<name>` to `services.json` (port read from `application.yaml`), creates
   `envs/dev/services/<name>.json`, builds and pushes the image and applies Terraform.
   Database, SSM passwords and S3 bucket are derived from `application.yaml`.

   Options: `--private` (no API Gateway route, reachable only inside the VPC),
   `--on-demand` (regular Fargate instead of Spot), `--cpu 1024`, `--memory 2048`.
4. When it is ready for production:

   ```bash
   ENV=prod ./infra.sh add-service <name>
   ```

5. Later code changes: `./infra.sh deploy <name>`. Check with `./infra.sh status` and
   `./infra.sh logs <name>`.

Commit the changed `services.json` and `envs/<env>/services/<name>.json`.

## Deploy from GitHub Actions

Every service repo has `.github/workflows/deploy.yml`, which calls this repo's reusable
`.github/workflows/deploy-service.yml`: dev after `ci` passes on `main`, prod by a manual run.
It assumes the IAM role `factory-github-deploy` through GitHub OIDC (no access keys) and runs

```bash
ENV=dev AWS_PROFILE= ./infra.sh ci-deploy <svc> <path to the service checkout>
```

`ci-deploy` builds and pushes `factory/<svc>:<sha7>`, applies only that project's stack + db-init and
waits until ECS is stable. It never applies global, platform or the scheduler, and it ends with
`SKIP` (green) when the environment is destroyed or paused.

The deployed tag lives in SSM `/factory/<env>/image-tag/<svc>`; `apply`, `plan`, `deploy` and
`promote` read it first, so a laptop apply never rolls back a CI deploy (`envs/*/services/*.json`
`image_tag` is only a local copy).

One-time setup:
1. `./infra.sh apply global`, then `./infra.sh outputs global` -> `github_deploy_role_arn`.
2. In each service repo (Settings): variable `AWS_DEPLOY_ROLE_ARN` = that ARN; environments `dev` and
   `prod` (named like `envs/<env>/`), each with deployment branch `main`; `prod` with a required reviewer.
3. A new service is trusted after `add-service` + `./infra.sh apply global` (repo `<owner>/<svc>`,
   or `"repo"` in `services.json`). A new environment: `apply global` again.

## Configuration changes

- New environment variable: put it in the service's `application.yaml`; for AWS only, use `env` in
  `services.json` (every environment) or in `envs/<env>/services/<svc>.json` (one environment).
- More CPU/memory/tasks in one environment: `cpu`, `memory`, `count` in `envs/<env>/services/<svc>.json`,
  then `./infra.sh apply <svc>`.
- Environment settings: `envs/<env>/env.json`, then `./infra.sh apply platform`.
- Budget: `account.json`, then `./infra.sh apply global`.

## Costs, pausing and destroying

- Monthly budget in `account.json` (alert emails at 50/80/100%).
- `envs/<env>/env.json` `auto_destroy` can destroy an environment on a schedule and/or when the
  budget is exceeded. Control it with `./infra.sh scheduler on|off|status`. Never for prod.
- `./infra.sh pause` scales the environment to 0 and stops RDS; `./infra.sh resume` brings it back.
- `./infra.sh remove-service <name>` removes one service from one environment.
- `./infra.sh destroy` deletes a whole environment (asks for its name). ECR images, state, DNS and
  the scheduler stay. Bring it back with `./infra.sh deploy` - with a new Cognito pool and empty
  databases, so run `create-user` again.

## New environment

```bash
ENV=staging ./infra.sh bootstrap    # state bucket (once)
ENV=staging ./infra.sh deploy       # creates envs/staging/ with every service
```

Give `envs/staging/env.json` its own `vpc_cidr` before deploying.
