# OpsCloud4 Docker Compose 部署

本目录提供 OpsCloud4 4.6.0 的完整 Compose 部署方案。它会构建前端和后端镜像，并启动以下服务：

```text
app -> mysql
app -> redis
app waits for db-init
db-init -> imports OpsCloud SQL and Quartz schema into mysql
```

## 适用范围

适合：

- 开发、演示和功能验证。
- 单机、小规模自托管环境。
- 需要快速理解完整依赖关系的维护人员。

生产环境使用前仍需完成：

- Jasypt 主密钥管理和轮换方案。
- TLS、反向代理和访问控制。
- 数据库备份、恢复演练和监控。
- 实际业务并发下的容量测试。
- 在目标 Linux 主机上的镜像构建和完整启动验证。

当前改造只完成了代码静态审阅和公共镜像标签可用性检查，没有在本地主机 pull、构建或启动容器。

## 文件说明

| 文件 | 作用 |
| --- | --- |
| `compose.yaml` | 完整服务拓扑、依赖、健康检查、端口和数据卷 |
| `Dockerfile` | 前端、Maven、Java 21 JRE 多阶段应用镜像 |
| `.env.example` | 非敏感环境变量模板 |
| `.dockerignore` | 缩小构建上下文并阻止 `.env` 进入镜像 |
| `docker/app/entrypoint.sh` | 初始化目录权限并降权启动 Java |
| `docker/db-init/Dockerfile` | MySQL 客户端和经过校验的 4.6.0 SQL |
| `docker/db-init/init-db.sh` | 空库保护、业务 SQL、Quartz 和完成标记 |
| `docker/db-init/sanitize-sql-dump.sh` | 删除单机初始化不需要的 binlog/GTID 复制元数据 |
| `docker/db-init/opscloud-4.6.0-compat.sql` | 补齐 4.6.0 代码需要但官方 SQL 缺少的字段 |
| `docker/db-init/quartz-tables.sql` | 与 `qrtz_` 配置匹配的 Quartz 2.3.2 表 |

## 资源要求

| 环境 | 建议资源 | 默认 JVM |
| --- | --- | --- |
| 低负载验证 | 2 核 4GB | `-Xms512m -Xmx1536m` |
| 小规模生产起步 | 4 核 8GB | 建议改为 `-Xms1g -Xmx4g` |
| 高并发终端/持续交付 | 8 核 16GB 或更高 | 压测后设置 |

4GB 可以尝试完整 Compose，但 MySQL、Redis、Java 和 Docker 都在同一主机，余量很小。遇到 OOM、频繁 GC 或系统换页时，应优先升级到 8GB，或把 MySQL/Redis 外置。

## 前置条件

- 64 位 Linux 或可运行 Linux 容器的 Docker Desktop。
- Docker Engine。
- Docker Compose v2，命令形式为 `docker compose`。
- 构建阶段能访问 Docker Hub、GitHub、Maven/npm 仓库和 4.6.0 SQL 地址。
- 已取得与初始化 SQL 和配置密文匹配的 Jasypt 主密钥。

## 一键启动

### 1. 创建环境文件

Linux/macOS：

```bash
cp .env.example .env
chmod 600 .env
```

PowerShell：

```powershell
Copy-Item .env.example .env
```

编辑 `.env`，至少设置：

```text
MYSQL_PASSWORD=
MYSQL_ROOT_PASSWORD=
REDIS_PASSWORD=
JASYPT_ENCRYPTOR_PASSWORD=
```

可以用下面命令分别生成 MySQL 和 Redis 密码：

```bash
openssl rand -hex 24
```

不要用随机值直接替换已有环境的 `JASYPT_ENCRYPTOR_PASSWORD`。Jasypt key 必须能够解密初始化 SQL 和 `application-prod.yml` 对应的密文；更换 key 需要先重新加密数据库和配置中的全部 Secret。

### 2. 启动完整栈

```bash
docker compose up -d --build
```

首次执行顺序：

1. 构建并启动 MySQL、Redis。
2. 等待二者健康检查通过。
3. `db-init` 检查数据库必须为空。
4. 导入 OpsCloud 4.6.0 业务 SQL。
5. 应用 4.6.0 schema 兼容 DDL。
6. 创建缺失的 Quartz 2.3.2 `qrtz_` 表。
7. 写入 `_opscloud_compose_init` 完成标记。
8. `db-init` 成功退出后启动应用。

### 3. 查看状态

```bash
docker compose ps
docker compose logs --no-log-prefix db-init
docker compose logs -f app
```

访问：

```text
Web: http://SERVER_IP:8080
SSH: SERVER_IP:2222
```

默认登录信息仍以项目 README 和初始化 SQL 为准。第一次登录后必须立即修改或禁用默认空密码账号。

## 服务说明

| 服务 | 镜像 | 宿主机端口 | 持久化 |
| --- | --- | --- | --- |
| `app` | 本地多阶段构建 | 8080、2222 | `app_logs`、`app_data` |
| `mysql` | `mysql:8.0` | 不映射 | `mysql_data` |
| `redis` | `redis:7.4-alpine` | 不映射 | `redis_data` |
| `db-init` | 基于 `mysql:8.0` 构建 | 无 | 一次性执行 |

MySQL 和 Redis 只在 `opscloud` bridge 网络内可达，减少数据库和缓存被误暴露的风险。应用仍可通过默认 bridge 网络访问外部 Jenkins、Kubernetes、GitLab 和云 API。

MySQL 使用 `explicit_defaults_for_timestamp=OFF` 兼容 OpsCloud 4 的旧 Mapper 行为。部分 Mapper 会显式向带 `DEFAULT CURRENT_TIMESTAMP` 的非空时间戳列写入 `NULL`；MySQL 8 默认模式会拒绝该写入，并导致登录后的审计请求失败。

## 数据库初始化保护

初始化流程具备以下保护：

- 4.6.0 SQL 在构建 `db-init` 镜像时通过 SHA-256 校验。
- 数据库不为空且没有 Compose 完成标记时，初始化会失败并拒绝覆盖。
- 只有业务 SQL、Quartz schema 全部成功后才创建完成标记。
- 后续 `docker compose up` 发现完成标记后直接退出，不重复导入。

当前 SQL 固定值：

```text
SHA-256: 679f3617a81f485c3e18587b96dc57aad88bbf0bdb125f6419f331522e477ed2
```

官方 4.6.0 SQL 没有 `qrtz_` 表，并且导出后代码又增加了 `instance.version`。Compose 会清除 dump 中仅用于复制恢复的高权限元数据、补齐兼容字段，再安装与 Spring Boot 3.2.5 管理版本一致的 Quartz 2.3.2 schema。

如果首次导入中途失败，数据库可能已有部分表但没有完成标记。修复网络或 SQL 问题后，不要强行跳过保护：

- 全新测试环境可以删除数据卷后重建。
- 有重要数据的环境必须先检查和备份，禁止直接删除卷。

## 常用操作

启动或重建：

```bash
docker compose up -d --build
```

只重建应用镜像：

```bash
docker compose build app
docker compose up -d app
```

查看日志：

```bash
docker compose logs -f app
docker compose logs mysql redis
```

停止但保留数据：

```bash
docker compose down
```

查看数据卷：

```bash
docker volume ls --filter name=opscloud4
```

危险操作，删除全部 Compose 数据：

```bash
docker compose down -v
```

`down -v` 会删除 MySQL、Redis、应用数据、SSH Host Key 和文件日志，只能用于确认不需要数据的全新测试环境。

## 配置和 Secret

`.env` 已被 `.gitignore` 和 `.dockerignore` 排除。仍需注意：Compose 环境变量可以被有 Docker 管理权限的用户通过容器元数据查看，因此生产环境建议迁移到宿主机 Secret 文件、Swarm/Kubernetes Secret 或云密钥系统。

重要变量：

| 变量 | 说明 |
| --- | --- |
| `MYSQL_DATABASE` | 默认 `opscloud4-prod` |
| `MYSQL_USER` | 应用数据库用户 |
| `MYSQL_PASSWORD` | 应用数据库密码 |
| `MYSQL_ROOT_PASSWORD` | 容器内 MySQL root 密码 |
| `REDIS_PASSWORD` | Redis 认证密码 |
| `JASYPT_ENCRYPTOR_PASSWORD` | 应用主密钥，必须匹配已有密文 |
| `JAVA_OPTS` | JVM 内存和其他参数 |
| `OPSCLOUD_HTTP_PORT` | 映射到应用 8080 |
| `OPSCLOUD_SSH_PORT` | 映射到应用 2222 |
| `OPSCLOUD_WEB_REF` | 固定前端 Git commit/tag/branch |

## 镜像与构建输入

应用镜像包含三个构建阶段：

1. `node:16.20.2-bullseye` 构建固定提交的 `opscloud4-web`。
2. `maven:3.9.11-eclipse-temurin-21` 构建生产 JAR。
3. `eclipse-temurin:21-jre-jammy` 只保留 Java 21 JRE、JAR 和启动脚本。

运行依赖：

- `mysql:8.0`
- `redis:7.4-alpine`

这些 Docker Hub 标签已通过公开标签 API 确认存在，但尚未在本地主机 pull 或构建。生产发布应进一步记录镜像 digest；仅固定 tag 不能防止上游 tag 内容变化。

## 健康检查和启动顺序

- MySQL 使用 `mysqladmin ping`。
- Redis 使用带密码的 `redis-cli ping`。
- 应用镜像检查容器内 8080 TCP 端口。
- `app` 等待 MySQL、Redis 健康，并等待 `db-init` 成功退出。

TCP 健康只说明 HTTP 端口已监听。负载均衡仍应使用项目业务健康接口：

```text
GET /api/instance/health/lb-check
```

该接口要求当前实例已注册且 active，可能在 Java 端口刚监听时暂时返回 503。

## 4GB 主机调整

默认 `.env.example` 已使用紧凑参数：

```text
JAVA_OPTS=-Xms512m -Xmx1536m
MYSQL_INNODB_BUFFER_POOL_SIZE=384M
MYSQL_MAX_CONNECTIONS=100
REDIS_MAXMEMORY=256mb
WEB_BUILD_MAX_OLD_SPACE_SIZE=2048
```

注意前端和 Maven 构建发生在服务启动之前，但仍可能在 4GB 主机上造成内存压力。更稳妥的做法是在构建机生成镜像，再把镜像部署到 4GB 运行机。

## 故障排查

### Compose 在解析阶段提示变量未设置

`.env` 中以下变量仍为空：

```text
MYSQL_PASSWORD
MYSQL_ROOT_PASSWORD
REDIS_PASSWORD
JASYPT_ENCRYPTOR_PASSWORD
```

### `db-init` 退出码非 0

```bash
docker compose logs db-init
```

常见原因：

- 数据库非空但没有 `_opscloud_compose_init`。
- SQL 下载源在镜像构建阶段不可达。
- SQL 内容与固定 SHA-256 不匹配。
- MySQL 账号或数据库名错误。
- 业务 SQL 或 Quartz schema 导入失败。

### `app` 一直没有启动

```bash
docker compose ps -a
docker compose logs mysql redis db-init
```

`app` 会等待所有前置条件，不应通过删除 `depends_on` 绕过初始化失败。

### 应用启动后退出

```bash
docker compose logs app
docker compose exec app sh -c 'tail -n 200 /var/lib/opscloud/logs/opscloud/error.log'
```

优先检查 Jasypt key、MySQL/Redis Secret 和数据卷权限。

## 这类项目的容器化改造思路

面对大型单体 Maven 项目，不应从写 `compose.yaml` 开始，而应按依赖链逐层收敛：

1. **找唯一运行入口**：62 个模块最终只有 `opscloud-manage` 一个进程，避免误拆成 62 个容器。
2. **区分强依赖和功能接入**：MySQL/Redis 启动必需；Jenkins、Kubernetes、云 API 是运行后按功能配置。
3. **让构建输入可复现**：固定前端 commit、Java/Maven/Node 镜像和 SQL SHA-256。
4. **把构建与运行分开**：Node、Maven 只留在 builder，最终镜像只带 JRE 和 JAR。
5. **把数据库初始化当成独立阶段**：健康检查不等于 schema 已就绪；用一次性 init 服务和成功退出条件。
6. **先保护数据再追求幂等**：非空库没有标记时拒绝覆盖，避免“一键”变成“一键清库”。
7. **显式处理项目缺口**：官方 SQL 缺 Quartz 表，就按实际依赖版本补齐并匹配表名前缀。
8. **Secret 不写默认值**：示例文件留空并让 Compose 在解析阶段失败，防止弱密码直接上线。
9. **持久化本地状态**：数据库、Redis、日志、审计和 SSH Host Key 都必须进入命名卷。
10. **健康检查分层**：容器用端口/进程健康，负载均衡用业务健康接口。
11. **按资源边界给默认值**：4GB 只给紧凑试跑参数，生产容量必须压测。
12. **验证也分层**：先做格式与静态审阅，再验证镜像源，最后在隔离目标机真实构建、启动、登录和回滚。

这种顺序的核心是：先让依赖和状态边界正确，再追求命令数量少。真正的一键部署不是把错误隐藏在脚本里，而是让失败发生在明确、可诊断、不会破坏数据的位置。
