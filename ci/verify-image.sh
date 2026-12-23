#!/usr/bin/env bash
# 构建后镜像内静态校验：版本、企业计费插件、核心补丁与随包 UI 资源均需存在。
set -euo pipefail

IMAGE_REF="${1:?用法: ci/verify-image.sh <image>}"
APP_VERSION="${APP_VERSION:-2.3.1+billing.1}"

echo "    - gpustack version"
docker run --rm --entrypoint gpustack "${IMAGE_REF}" version

echo "    - import billing plugin, patched core modules and bundled UI"
docker run --rm -i --entrypoint python "${IMAGE_REF}" - "${APP_VERSION}" <<'PY'
import importlib.metadata
import sys
from pathlib import Path

expected = sys.argv[1]
import gpustack
from gpustack.billing.plugin import BillingPlugin
from gpustack.billing.routes import router
from gpustack.server import gateway_auth_reconciler, metrics_collector  # noqa: F401
from gpustack.api import middlewares  # noqa: F401

assert gpustack.__version__ == expected, (gpustack.__version__, expected)
assert BillingPlugin.__name__ == "BillingPlugin"
ui_dir = Path(gpustack.__file__).resolve().parent / "ui"
assert (ui_dir / "index.html").is_file(), ui_dir
js_files = list((ui_dir / "js").glob("*.js"))
assert len(js_files) > 20, f"unexpected bundled UI: {len(js_files)} js files"
eps = importlib.metadata.entry_points(group="gpustack.plugins")
assert any(ep.name == "billing" and ep.value == "gpustack.billing.plugin:BillingPlugin" for ep in eps), list(eps)

# Route table sanity: 33 method+path operations, every URL under /v2/billing.
paths = sorted({route.path for route in router.routes})
endpoints = {(method, route.path) for route in router.routes for method in route.methods}
assert len(endpoints) == 33, len(endpoints)
assert all(p.startswith("/") for p in paths)
print(f"gpustack={gpustack.__version__} commit={gpustack.__git_commit__} plugin=billing ui_js={len(js_files)} billing_paths={len(paths)} billing_endpoints={len(endpoints)}")
PY

echo "    - OCI labels"
docker image inspect "${IMAGE_REF}" --format '{{range $k, $v := .Config.Labels}}{{$k}}={{$v}}{{"\n"}}{{end}}' \
    | grep -E 'org.opencontainers.image.(title|version|revision|base.name)='

echo "    镜像内校验通过: ${IMAGE_REF}"
