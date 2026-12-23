# Runtime base is the official GPUStack v2.3.1 all-in-one image (embedded
# PostgreSQL, Higress, Prometheus/Grafana, accelerator tooling). The billing
# fork only replaces the Python package and bundled UI inside that runtime.
ARG NODE_IMAGE=node:22-bookworm-slim
ARG PYTHON_IMAGE=python:3.11-slim-bookworm
ARG BASE_IMAGE=gpustack/gpustack:v2.3.1

ARG APP_VERSION=2.3.1+billing.1
ARG GIT_COMMIT=unknown
ARG BUILD_DATE=unknown

# ---------------------------------------------------------------------------
# Stage 1: build and test the enterprise billing UI
# ---------------------------------------------------------------------------
FROM ${NODE_IMAGE} AS ui-builder
SHELL ["/bin/bash", "-eo", "pipefail", "-c"]

ARG PNPM_VERSION=9.3.0

ENV NODE_OPTIONS=--max-old-space-size=4096

# The upstream Umi Max postinstall/prepare hooks invoke git; slim lacks it.
RUN apt-get update \
    && apt-get install -y --no-install-recommends git ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && npm install -g pnpm@${PNPM_VERSION} --no-audit --no-fund

WORKDIR /workspace/gpustack-ui
COPY gpustack-ui/ ./

RUN pnpm install --frozen-lockfile

# Gate the build on the fork's locale consistency and billing UI tests.
RUN pnpm run check:locales \
    && pnpm test src/pages/billing src/pages/usage/summary-tab/__tests__/plugin-filters.test.mts

RUN pnpm run build \
    && test -f dist/index.html

# ---------------------------------------------------------------------------
# Stage 2: stamp, bundle and build the Python wheel from this repository
# ---------------------------------------------------------------------------
FROM ${PYTHON_IMAGE} AS backend-builder
SHELL ["/bin/bash", "-eo", "pipefail", "-c"]

ARG APP_VERSION
ARG GIT_COMMIT
ARG UV_VERSION=0.13.14

ENV PIP_NO_CACHE_DIR=1 \
    UV_NO_CACHE=1 \
    UV_LINK_MODE=copy

RUN pip install --no-cache-dir uv==${UV_VERSION}

WORKDIR /workspace/gpustack
COPY gpustack/ ./

# Ship the fork's freshly built UI and extra catalog assets inside the wheel,
# mirroring hack/install.sh (download_ui + copy_extra_static).
COPY --from=ui-builder /workspace/gpustack-ui/dist/ ./gpustack/ui/
RUN set -eux; \
    mkdir -p gpustack/ui/static; \
    cp -a static/. gpustack/ui/static/; \
    sed -i "s/^version = .*/version = \"${APP_VERSION}\"/" pyproject.toml; \
    sed -i "s/^__version__ = .*/__version__ = '${APP_VERSION}'/" gpustack/__init__.py; \
    sed -i "s/^__git_commit__ = .*/__git_commit__ = '${GIT_COMMIT}'/" gpustack/__init__.py; \
    uv build --wheel --out-dir /workspace/dist; \
    ls -lh /workspace/dist

# Fail fast if the wheel is missing the plugin or the built billing UI.
RUN python - <<'PY'
import glob
import zipfile

wheel = glob.glob('/workspace/dist/gpustack-*.whl')
assert len(wheel) == 1, wheel
with zipfile.ZipFile(wheel[0]) as zf:
    names = set(zf.namelist())
    required = [
        'gpustack/billing/plugin.py',
        'gpustack/billing/routes.py',
        'gpustack/billing/engine.py',
        'gpustack/ui/index.html',
    ]
    missing = [p for p in required if p not in names]
    assert not missing, f'missing from wheel: {missing}'
    entry_points = zf.read('gpustack-2.3.1+billing.1.dist-info/entry_points.txt').decode() \
        if 'gpustack-2.3.1+billing.1.dist-info/entry_points.txt' in names else \
        next(zf.read(n).decode() for n in names if n.endswith('.dist-info/entry_points.txt'))
    assert 'gpustack.plugins' in entry_points and 'gpustack.billing.plugin:BillingPlugin' in entry_points, entry_points
    print(f'{wheel[0]} OK: {len(names)} entries')
PY

# ---------------------------------------------------------------------------
# Stage 3: bake this repository's wheel into the official GPUStack v2.3.1 image
# ---------------------------------------------------------------------------
FROM ${BASE_IMAGE} AS runtime

ARG APP_VERSION
ARG GIT_COMMIT
ARG BUILD_DATE

LABEL org.opencontainers.image.title="gpustack-billing" \
      org.opencontainers.image.description="GPUStack v2.3.1 with enterprise billing plugin and console (source-built from soul-crystal/gpustack-billing)" \
      org.opencontainers.image.source="https://github.com/soul-crystal/gpustack-billing" \
      org.opencontainers.image.version="${APP_VERSION}" \
      org.opencontainers.image.revision="${GIT_COMMIT}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.base.name="docker.io/gpustack/gpustack:v2.3.1"

ENV GPUSTACK_BILLING_VERSION=${APP_VERSION}

COPY --from=backend-builder /workspace/dist/gpustack-*.whl /tmp/gpustack-billing/

# The fork adds no third-party dependencies; reuse the pinned runtime already
# installed in the official image and replace only the gpustack distribution.
RUN set -eux; \
    uv pip install --system --no-deps --force-reinstall /tmp/gpustack-billing/gpustack-*.whl; \
    rm -rf /tmp/gpustack-billing; \
    python - <<'PY'
import gpustack
from gpustack.billing.plugin import BillingPlugin
from gpustack.server import gateway_auth_reconciler  # noqa: F401  (patched core)
from gpustack import __version__

assert __version__ == '2.3.1+billing.1', __version__
assert BillingPlugin.__name__ == 'BillingPlugin'
print('gpustack', __version__, 'from', gpustack.__file__)
PY

# Keep the official all-in-one entrypoint, labels and runtime behaviour.
