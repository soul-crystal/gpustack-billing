# gpustack-billing 镜像构建手册

本仓库是 **GPUStack v2.3.1 后端 + 前端 + 企业计费** 的 monorepo，上游自带的 `gpustack/pack/Dockerfile` 面向官方发布流水线（需要 `gpustack-operator`、四份 Higress 镜像、ROCm 镜像以及 Docs 等其他阶段），不能直接消费本仓库的 `gpustack-ui/` 源码。根目录的 `Dockerfile` 与 `ci/` 脚本提供了面向本仓库的完整流水线。

## 构建产物

| 项目 | 值 |
| :--- | :--- |
| 本地镜像名 | `gpustack-billing:2.3.1-billing` |
| 镜像内版本 | `2.3.1+billing.1` |
| 目标平台 | `linux/amd64` |
| 运行时底座 | 官方 `gpustack/gpustack:v2.3.1`（all-in-one：内嵌 PostgreSQL、Higress、Prometheus/Grafana、GPU 运行时工具） |
| 覆盖内容 | 从本仓库源码重新打包的 `gpustack` wheel（含企业计费插件、对核心的补丁、最新构建的前端 `gpustack/ui`） |

> 计费分支只在官方 v2.3.1 的依赖集合上增加了入口点，没有增加任何第三方依赖，因此可以安全复用官方 v2.3.1 运行时，只替换 Python 分发包与前端静态资源。

## Dockerfile 多阶段流水线

1. **`ui-builder`（node:22-bookworm-slim + pnpm 9.3.0）**
   - `pnpm install --frozen-lockfile`
   - `pnpm run check:locales`（五语词典一致性）
   - `pnpm test src/pages/billing .../plugin-filters.test.mts`（计费前端单测）
   - `pnpm run build`（Umi Max/Webpack 生产构建，产出 `dist/`）
2. **`backend-builder`（python:3.11-slim-bookworm + uv 0.13.14）**
   - 将上一步的 `dist/` 放入 `gpustack/gpustack/ui/`，并合并 `static/` 资产（与官方 `hack/install.sh` 的 `download_ui + copy_extra_static` 等价）
   - 注入版本号、git commit
   - `uv build --wheel` 生成唯一 wheel
   - 检查 wheel 内存在 `gpustack/billing/*`、`gpustack/ui/index.html` 以及 `gpustack.plugins` 入口点
3. **`runtime`（`gpustack/gpustack:v2.3.1`）**
   - `uv pip install --system --no-deps --force-reinstall` 替换 `gpustack` 分发包
   - 导入 `BillingPlugin` 与被补丁的核心模块做冒烟校验
   - 保留官方入口 `/usr/bin/entrypoint.sh`（S6 + 默认 `gpustack start`）

## 本地一键构建

```bash
# 前置：Docker（BuildKit）、uv（仅后端测试需要）、至少约 10 GB 磁盘
RUN_TESTS=0 bash ci/build-image.sh
```

国内网络下 Docker Hub 直连不可用时，可覆盖基础镜像地址（仍是从源码构建，只是换镜像源）：

```bash
NODE_IMAGE=dockerproxy.net/library/node:22-bookworm-slim \
PYTHON_IMAGE=dockerproxy.net/library/python:3.11-slim-bookworm \
BASE_IMAGE=docker.1panel.live/gpustack/gpustack:v2.3.1 \
UV_PROJECT_ENVIRONMENT=/path/to/venv \
bash ci/build-image.sh --tag 2.3.1-billing
```

常用参数：

```bash
bash ci/build-image.sh --no-tests                 # 跳过宿主机后端 pytest（镜像内仍跑前端测试）
bash ci/build-image.sh --no-verify                # 跳过镜像构建后的导入/版本校验
bash ci/build-image.sh --export                   # 额外生成 dist-image/*.tar.gz 与 sha256
IMAGE_REPO=registry.example.com/team/gpustack-billing bash ci/build-image.sh --push
```

流水线阶段依次为：后端 pytest（billing + 被修改的核心模块，共 331 条）→ Docker 构建（前端测试与生产构建、后端 wheel、最终镜像）→ 镜像内校验。

## 运行镜像

官方底座自带内嵌 PostgreSQL 与网关，默认用法与官方一致：

```bash
docker run -d --name gpustack-billing --restart unless-stopped \
  -p 80:80 -p 443:443 \
  -v gpustack-billing-data:/var/lib/gpustack \
  gpustack-billing:2.3.1-billing
```

- 首次启动使用官方默认行为（bootstrap admin 用户名 `admin`，密码请在启动参数中通过 `--bootstrap-password` 指定，或按官方文档初始化）。
- 在纯 CPU/无 GPU 的服务器上验证计费控制台，可追加 `--disable-worker --gateway-mode disabled`；此时官方入口只监听 API 端口 `30080`（以及代理/指标端口），需要把宿主机端口映射到 `30080`，例如：

  ```bash
  docker run --rm -p 18080:30080 \
    gpustack-billing:2.3.1-billing \
    --disable-worker --gateway-mode disabled --bootstrap-password 'ChangeMe!'
  # 打开 http://<host>:18080/ ，默认管理员 admin
  ```
- 计费模块在启动时通过 `BillingPlugin.migrate()` 自动创建/升级独立的 `billing_*` 表（PostgreSQL / MySQL / SQLite 测试环境）；不会写入核心 `alembic_version`，也不会改核心 `SQLModel.metadata`。
- 本机镜像基于官方 v2.3.1 全量底座（约 7.88 GB），保留内嵌 PostgreSQL、Higress、Prometheus/Grafana 与 GPU 运行时工具。

## GitHub Actions

`.github/workflows/build-image.yml` 定义同等流水线：

- `test-backend`：uv + pytest（billing 与被修改的核心模块测试）
- `test-ui`：Node 22 + pnpm 9.3.0，词典检查、计费前端测试、生产构建
- `build-image`：Docker Buildx 多阶段构建；PR 只构建验证，`main` 分支与 tag 推送时推送到 `ghcr.io/<owner>/gpustack-billing`

> 当前托管环境的 GitHub PAT 无法管理仓库的 Actions 权限；workflow 文件已随仓库交付，需在具备 Actions 权限的环境启用后运行。本地 `ci/build-image.sh` 与 CI 使用完全相同的 Dockerfile。
