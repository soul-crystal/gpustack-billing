#!/usr/bin/env bash
# 一键流水线：后端测试 -> 镜像内前端测试/构建 + 后端 wheel 打包 -> 镜像构建 -> 镜像内校验。
# 所有行为均由环境变量控制，便于在 CI 与本地复用。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "${ROOT_DIR}"

IMAGE_REPO="${IMAGE_REPO:-gpustack-billing}"
IMAGE_TAG="${IMAGE_TAG:-2.3.1-billing}"
PLATFORM="${PLATFORM:-linux/amd64}"
APP_VERSION="${APP_VERSION:-2.3.1+billing.1}"
IMAGE_REF="${IMAGE_REPO}:${IMAGE_TAG}"
RUN_TESTS="${RUN_TESTS:-1}"
RUN_VERIFY="${RUN_VERIFY:-1}"
EXPORT_IMAGE="${EXPORT_IMAGE:-0}"
PUSH="${PUSH:-0}"
OUTPUT_DIR="${OUTPUT_DIR:-${ROOT_DIR}/dist-image}"
GIT_COMMIT="${GIT_COMMIT:-$(git rev-parse --short=12 HEAD 2>/dev/null || echo unknown)}"
BUILD_DATE="${BUILD_DATE:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"

usage() {
    cat <<'EOF'
用法: ci/build-image.sh [选项]

选项:
  --tag <tag>        镜像标签（默认 2.3.1-billing；也可用 IMAGE_TAG 覆盖）
  --repo <repo>      镜像仓库名（默认 gpustack-billing；也可用 IMAGE_REPO 覆盖）
  --no-tests         跳过宿主机上的后端 pytest（Docker 构建内仍会执行前端测试）
  --no-verify        跳过构建后的镜像内校验
  --export           额外导出 gzip 压缩的 docker save 镜像包并生成 sha256
  --push             构建完成后 docker push 到 IMAGE_REPO
  -h, --help         显示本帮助

可选环境变量:
  NODE_IMAGE / PYTHON_IMAGE / BASE_IMAGE  覆盖 Dockerfile 的基础镜像（例如内网镜像加速地址）
  PNPM_VERSION / UV_VERSION               覆盖前端/后端构建工具版本
  APP_VERSION                             wheel 与镜像内报告的版本号
  GIT_COMMIT / BUILD_DATE                 注入 __git_commit__ 与 OCI labels
  UV_PROJECT_ENVIRONMENT                  指定后端测试用虚拟环境目录
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --tag) IMAGE_TAG="$2"; shift 2 ;;
        --repo) IMAGE_REPO="$2"; shift 2 ;;
        --no-tests) RUN_TESTS=0; shift ;;
        --no-verify) RUN_VERIFY=0; shift ;;
        --export) EXPORT_IMAGE=1; shift ;;
        --push) PUSH=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
    esac
done

IMAGE_REF="${IMAGE_REPO}:${IMAGE_TAG}"

command -v docker >/dev/null 2>&1 || { echo "错误: 未找到 docker" >&2; exit 1; }
docker info >/dev/null 2>&1 || { echo "错误: Docker daemon 不可用" >&2; exit 1; }

echo "==> 流水线开始"
echo "    仓库: ${IMAGE_REF}"
echo "    平台: ${PLATFORM}"
echo "    版本: ${APP_VERSION} (commit ${GIT_COMMIT}, built ${BUILD_DATE})"

if [[ "${RUN_TESTS}" == "1" ]]; then
    echo "==> [1/4] 后端回归测试（billing + 被修改的核心模块测试）"
    if ! command -v uv >/dev/null 2>&1; then
        echo "错误: 需要 uv 来运行后端测试；可安装 uv 或加 --no-tests" >&2
        exit 1
    fi
    (
        cd gpustack
        uv run --frozen --no-default-groups \
            --with 'pytest>=8.2.0' \
            --with 'pytest-asyncio>=0.23.7' \
            --with 'httpx-aiohttp' \
            pytest -q \
            tests/billing/test_billing.py \
            tests/api/test_resource_scoping.py \
            tests/gateway/test_ext_auth.py \
            tests/routes/test_gpu_instances.py \
            tests/routes/test_token_auth.py \
            tests/server/test_metrics_collector.py
    )
else
    echo "==> [1/4] 已跳过宿主机后端测试 (RUN_TESTS=0)"
fi

echo "==> [2/4] 构建镜像（前端测试/构建、后端 wheel 均在 Docker 多阶段内完成）"
BUILD_ARGS=(
    --progress=plain
    --platform "${PLATFORM}"
    --file Dockerfile
    --tag "${IMAGE_REF}"
    --build-arg "APP_VERSION=${APP_VERSION}"
    --build-arg "GIT_COMMIT=${GIT_COMMIT}"
    --build-arg "BUILD_DATE=${BUILD_DATE}"
)
for name in NODE_IMAGE PYTHON_IMAGE BASE_IMAGE PNPM_VERSION UV_VERSION; do
    value="${!name:-}"
    [[ -n "${value}" ]] && BUILD_ARGS+=(--build-arg "${name}=${value}")
done
docker build "${BUILD_ARGS[@]}" "${ROOT_DIR}"

echo "==> [3/4] 镜像信息"
IMAGE_ID="$(docker image inspect "${IMAGE_REF}" --format '{{.Id}}')"
IMAGE_SIZE="$(docker image inspect "${IMAGE_REF}" --format '{{.Size}}')"
echo "    ID:   ${IMAGE_ID}"
echo "    大小: ${IMAGE_SIZE} bytes"

if [[ "${RUN_VERIFY}" == "1" ]]; then
    echo "==> [4/4] 镜像内校验"
    bash "${ROOT_DIR}/ci/verify-image.sh" "${IMAGE_REF}"
else
    echo "==> [4/4] 已跳过镜像内校验 (RUN_VERIFY=0)"
fi

if [[ "${EXPORT_IMAGE}" == "1" ]]; then
    mkdir -p "${OUTPUT_DIR}"
    safe_tag="$(printf '%s' "${IMAGE_TAG}" | tr '/:+' '___')"
    archive="${OUTPUT_DIR}/gpustack-billing-${safe_tag}-${PLATFORM#linux/}.tar.gz"
    echo "==> 导出镜像归档: ${archive}"
    docker save "${IMAGE_REF}" | gzip -1 > "${archive}"
    (cd "${OUTPUT_DIR}" && sha256sum "$(basename "${archive}")" > "$(basename "${archive}").sha256")
fi

if [[ "${PUSH}" == "1" ]]; then
    echo "==> 推送镜像: ${IMAGE_REF}"
    docker push "${IMAGE_REF}"
fi

echo "==> 流水线完成: ${IMAGE_REF} (${IMAGE_ID})"
