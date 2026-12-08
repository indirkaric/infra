#!/usr/bin/env python3
"""Turn each service's application.yaml into the environment its ECS task gets on AWS.

Every leaf of ../<service>/src/main/resources/application.y(a)ml becomes a Spring relaxed-binding
environment variable (spring-doc.swagger-ui.doc-expansion -> SPRINGDOC_SWAGGERUI_DOCEXPANSION).
Development-only values are rewritten to tokens Terraform fills in:

  *.factory.local service URIs     -> same alias, Cloud Map namespace factory.local
  jwt issuer-uri (Keycloak)        -> {{COGNITO_ISSUER}}
  jdbc:postgresql://...:5432/<db>  -> jdbc:postgresql://database.factory.local:5432/<db> (CNAME to RDS)
  sibling password of a jdbc url   -> secret pg:<db>      (SSM SecureString)
  mongodb://... uri                -> secret mongo:<db>   (SSM SecureString, full uri)
  *.aws.endpoint (LocalStack)      -> ""  (real AWS endpoint, IAM task role)
  *.aws.access-key / secret-key    -> dropped (IAM task role)
  *.aws.region                     -> {{AWS_REGION}}
  storage.bucket / *.bucket        -> {{S3_BUCKET}}  (the service's own bucket)

Output: <out>/<service>.json = {"env", "secrets", "postgres", "mongo", "s3"}.
Usage: gen_env.py <services.json> <projects dir> <out dir> [service]
  (with a service: only that one, other files untouched - CI has a single checkout)
"""
import json
import re
import sys
from pathlib import Path

import yaml

PLACEHOLDER = re.compile(r"\$\{([^}:]+)(?::([^}]*))?\}")
LOCAL_URI = re.compile(r"(https?://)([a-z0-9-]+)\.factory\.local(:\d+)?")
JDBC_PG = re.compile(r"jdbc:postgresql://[^/]+/([A-Za-z0-9_]+)(.*)")
MONGO_DB = re.compile(r"mongodb(?:\+srv)?://[^/]+/([A-Za-z0-9_-]+)")


def env_name(path):
    return "_".join(p.replace("-", "").upper() for p in path)


def resolve(value):
    """${VAR:default} -> default (the env var itself overrides it on AWS)."""
    return PLACEHOLDER.sub(lambda m: m.group(2) or "", value)


def scalar(value):
    if isinstance(value, bool):
        return "true" if value else "false"
    return resolve(str(value))


def process(svc, data):
    out = {"env": {}, "secrets": {}, "postgres": [], "mongo": [], "s3": False}
    warnings = []

    def walk(node, path):
        if isinstance(node, dict):
            # a jdbc url decides what its sibling username/password become
            url = node.get("url")
            pg = JDBC_PG.match(str(url)) if isinstance(url, str) else None
            if pg:
                db = pg.group(1)
                user = str(node.get("username", f"{db}_app"))
                if not any(d["db"] == db for d in out["postgres"]):
                    out["postgres"].append({"db": db, "user": user})
            for key, child in node.items():
                walk(child, path + [str(key)])
            return
        if isinstance(node, list):
            for i, child in enumerate(node):
                walk(child, path + [str(i)])
            return
        if node is None:
            return

        key = ".".join(path).lower()
        name = env_name(path)
        value = scalar(node)
        last = path[-1].lower()

        m = JDBC_PG.match(value)
        if m:
            out["env"][name] = f"jdbc:postgresql://{{{{DB_HOST}}}}:5432/{m.group(1)}{m.group(2)}"
            return
        if value.startswith("mongodb://") or value.startswith("mongodb+srv://"):
            mm = MONGO_DB.match(value)
            db = mm.group(1) if mm else svc
            if db not in out["mongo"]:
                out["mongo"].append(db)
            out["secrets"][name] = f"mongo:{db}"
            return
        if last == "password":
            parent = data
            for p in path[:-1]:
                parent = parent[p] if isinstance(parent, dict) else parent[int(p)]
            pm = JDBC_PG.match(str(parent.get("url", ""))) if isinstance(parent, dict) else None
            if pm:
                out["secrets"][name] = f"pg:{pm.group(1)}"
            else:
                warnings.append(f"{svc}: {key} looks secret and has no AWS mapping; dropped")
            return
        if ".aws." in f".{key}" and last in ("access-key", "secret-key", "accesskey", "secretkey"):
            return  # IAM task role instead of static keys
        if ".aws." in f".{key}" and last == "endpoint":
            out["env"][name] = ""
            return
        if ".aws." in f".{key}" and last == "region":
            out["env"][name] = "{{AWS_REGION}}"
            return
        if last in ("bucket", "bucket-name", "bucketname"):
            out["env"][name] = "{{S3_BUCKET}}"
            out["s3"] = True
            return
        if key.endswith("jwt.issuer-uri") or key.endswith("jwt.issueruri"):
            out["env"][name] = "{{COGNITO_ISSUER}}"
            return
        if "factory.local" in value:
            value = LOCAL_URI.sub(lambda u: f"{u.group(1)}{u.group(2)}.{{{{NAMESPACE}}}}{u.group(3) or ''}", value)
            if "factory.local" in value:
                warnings.append(f"{svc}: {key}={value} still points at the development network")
        if last in ("secret", "client-secret", "api-key", "token"):
            warnings.append(f"{svc}: {key} looks secret; put it in services.json env or SSM by hand")
            return
        out["env"][name] = value

    walk(data, [])
    return out, warnings


def main():
    services_file, projects, out_dir = (Path(a) for a in sys.argv[1:4])
    services = json.loads(services_file.read_text())
    only = sys.argv[4] if len(sys.argv) > 4 else None
    if only and only not in services:
        sys.exit(f"{only}: not in {services_file}")
    out_dir.mkdir(parents=True, exist_ok=True)
    for svc in ([only] if only else services):
        res = projects / svc / "src/main/resources"
        yml = next((p for p in (res / "application.yaml", res / "application.yml") if p.exists()), None)
        if yml is None:
            sys.exit(f"{svc}: no application.yaml in {res}")
        data = yaml.safe_load(yml.read_text()) or {}
        result, warnings = process(svc, data)
        for w in warnings:
            print(f"WARN {w}", file=sys.stderr)
        target = out_dir / f"{svc}.json"
        target.write_text(json.dumps(result, indent=2, sort_keys=True) + "\n")
        print(f"{svc}: {len(result['env'])} env, {len(result['secrets'])} secrets, "
              f"postgres={[d['db'] for d in result['postgres']]} mongo={result['mongo']} s3={result['s3']}")
    if only:
        return
    # drop files of removed services
    for f in out_dir.glob("*.json"):
        if f.stem not in services:
            f.unlink()


if __name__ == "__main__":
    main()
