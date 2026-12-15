#!/usr/bin/env bash
# Unit tests for the chart's OPA policy (the base magertron.rego and the apps collector,
# magertron-apps.rego), exactly as the chart renders them. Needs helm, python3 + PyYAML,
# and opa - or docker (openpolicyagent/opa).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
chart="${here}/../../helm/orchestrator"
work="$(mktemp -d)"; trap 'rm -rf "${work}"' EXIT
helm template t "${chart}" --set opa.enabled=true --show-only templates/opa.yaml > "${work}/opa.yaml"
python3 - "${work}" <<'PY'
import sys, yaml
w = sys.argv[1]
for d in yaml.safe_load_all(open(f"{w}/opa.yaml")):
    if d and d.get("kind") == "ConfigMap" and "magertron-apps.rego" in (d.get("data") or {}):
        for k in ("magertron.rego", "magertron-apps.rego"):
            open(f"{w}/{k}", "w").write(d["data"][k])
        break
else:
    sys.exit("the chart rendered no magertron-apps.rego")
PY
cp "${here}"/*_test.rego "${work}/"
if command -v opa >/dev/null; then
    opa test "${work}" -v "$@"
else
    docker run --rm --network none -v "${work}:/p:ro" "${OPA_IMAGE:-openpolicyagent/opa:1.8.0}" test /p -v "$@"
fi
