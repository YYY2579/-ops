# OpsCloud4 部署与架构指南

本文面向第一次接手 OpsCloud4 的运维工程师、Java 开发人员和平台维护人员。它同时解决两个问题：

1. 如何从空环境构建、部署、验证和维护 OpsCloud4 4.6.0。
2. 部署过程中每个组件为什么存在，出现问题时应该从哪里排查。

最后核对日期：2026-07-25。对应官方 `master` 提交：`c9290d5f515bb5a703fdc33a39131460583f3c96`。

按目标阅读：

- 想快速判断环境是否合适：先读第 1、3、4 节。
- 想从零完成部署：依次执行第 5 至 13 节，再使用第 19 节检查清单。
- 想理解代码和运行机制：重点读第 2、8、14、18 节。
- 已经在维护生产环境：重点读第 15 至 17、20 节。

本文以当前仓库代码为准，而不是照搬历史看云文档。当前代码基线为：

| 项目 | 当前值 | 权威来源 |
| --- | --- | --- |
| OpsCloud | 4.6.0 | `opscloud-manage/src/main/resources/application.yml` |
| Java | 21 | 根 `pom.xml` |
| Spring Boot | 3.2.5 | 根 `pom.xml` |
| MySQL | 8.x | README 与 MySQL Connector/J 8.2.0 |
| Maven | 3.x，建议 3.9.x | Maven 构建结构 |
| 后端产物 | `opscloud-manage-prod.jar` | `opscloud-manage/pom.xml` |

> 重要：README 的 Spring Boot 徽章和看云文档中的 JDK 17、Spring Boot 3.0、4.2/4.4 启动参数已经落后。部署 4.6.0 时应以本仓库 POM 和配置文件为准。

Compose 会为 MySQL 设置 `explicit_defaults_for_timestamp=OFF`。这是 OpsCloud 4 旧版全字段 Mapper 与 MySQL 8 的必要兼容项：Mapper 会显式传入空时间戳，而业务表依赖 MySQL 将其转换为当前时间。删除该参数会使登录后的 `audit_api` 写入失败。

## 1. 先看结论

### 1.1 当前有没有 Docker Compose 一键启动

有。当前仓库已经新增：

- `Dockerfile`
- `compose.yaml`
- `.env.example`
- `docker/app/entrypoint.sh`
- `docker/db-init/Dockerfile`
- `docker/db-init/init-db.sh`
- `docker/db-init/opscloud-4.6.0-compat.sql`
- `docker/db-init/quartz-tables.sql`

填写 `.env` 后，可以执行：

```bash
docker compose up -d --build
```

Compose 会构建前端与 Java 21 后端，启动 MySQL、Redis，校验并导入 4.6.0 SQL，补充 Quartz 表，最后启动应用。详细步骤、变量和故障处理见 `docker/README.md`。

这里的“一键”指配置 Secret 后的一条启动命令，不代表零配置或自动满足生产安全要求。Jasypt key 必须匹配初始化 SQL 和已有密文，生产仍需 TLS、备份、监控、密钥系统和容量验证。

### 1.2 4GB 内存服务器能不能运行

结论分场景：

| 场景 | 建议规格 | 结论 |
| --- | --- | --- |
| 开发、演示、低并发验证 | 2 核 4GB | 可尝试 Compose 紧凑参数；MySQL、Redis 外置会更稳妥 |
| 小规模生产 | 4 核 8GB | 当前最稳妥的起步规格，也是项目历史官方建议 |
| 大量 WebSocket、SSH、批量任务、持续交付 | 8 核 16GB 或更高 | 根据并发连接、任务量和外部 SDK 使用情况压测决定 |

4GB 模式建议：

```text
-Xms512m -Xmx1536m
```

Compose 默认使用 `-Xmx1536m`、384MB MySQL Buffer Pool 和 256MB Redis 上限，可在 4GB 主机低负载试跑。Java 堆之外仍要为 Metaspace、线程栈、直接内存、SSH/WebSocket、文件缓存、MySQL 和操作系统保留空间。4GB 不是经过本项目压测得出的生产容量承诺，生产起步仍建议 8GB。

项目的很多功能确实依赖外部系统，但这只减少了本地要运维的服务数量，并不会从 JAR 中移除相应模块和 SDK。所有数据源模块仍然通过 `opscloud-manage` 的依赖打进同一个 Spring Boot 应用。

### 1.3 哪些外部依赖是强制的

| 依赖 | 启动是否必需 | 用途 |
| --- | --- | --- |
| MySQL 8 | 是 | 业务数据、MyBatis、Quartz 集群状态、ShedLock |
| Redis | 是 | 缓存、并发锁和部分运行状态 |
| 前端静态文件 | Web UI 必需 | 编译后打进后端 JAR，由 Spring Boot 提供 |
| Jenkins | 否 | Leo 镜像构建 |
| Kubernetes/EKS | 否 | 容器资产、终端和持续交付 |
| GitLab | 否 | 代码、用户、公钥和项目集成 |
| 云厂商 API | 否 | 阿里云、AWS、华为云、Google Cloud 资产接入 |
| LDAP、Zabbix、Nacos、Apollo 等 | 否 | 启用相应数据源时使用 |
| Guacamole/guacd | 否 | 使用 RDP/VNC 远程桌面时使用 |

应用启动时会主动测试 MySQL 和 Redis；任意一个连接失败，Spring 上下文会被关闭。其他系统通常只在创建并启用相应数据源实例后才需要连通。

## 2. 系统架构

### 2.1 运行形态

虽然源码有 62 个 Maven 模块，运行时仍然是一个 Spring Boot 进程：

```mermaid
flowchart LR
    U[Browser / API Client] --> N[Nginx or Load Balancer]
    S[SSH Client] --> L4[TCP Load Balancer]
    N --> A[opscloud-manage-prod.jar :8080]
    L4 --> A2[Embedded SSH Server :2222]
    A --> DB[(MySQL 8)]
    A --> R[(Redis)]
    A --> EXT[Optional external systems]
    EXT --> K8S[Kubernetes / EKS]
    EXT --> J[Jenkins / GitLab]
    EXT --> C[Cloud APIs]
    EXT --> O[LDAP / Zabbix / Nacos / Others]
```

`opscloud-manage` 是唯一启动模块，入口类是 `com.baiyi.opscloud.ManageApplication`。它依赖业务、数据源、终端、工单、事件和持续交付模块，Spring Boot Maven 插件最终把这些模块重新打包成一个可执行 JAR。

### 2.2 模块分层

| 模块组 | 作用 | 部署时的意义 |
| --- | --- | --- |
| `opscloud-manage` | 启动入口、HTTP/WebSocket Controller、Facade、定时任务 | 唯一需要启动的进程 |
| `opscloud-domain` | DO、VO、参数、常量和领域对象 | 不独立运行 |
| `opscloud-service` | MyBatis Mapper、Service、Quartz 服务 | 依赖 MySQL |
| `opscloud-common` | 公共工具、缓存、锁、通用配置 | Redis 和 ShedLock 能力位于此层 |
| `opscloud-datasource-core` | 数据源抽象、驱动和配置框架 | 外部平台统一接入基础 |
| `opscloud-datasource-*` | 云厂商及第三方平台适配器 | 按功能配置，不独立部署 |
| `opscloud-leo` | Jenkins 构建、镜像、Kubernetes 发布策略 | 使用持续交付时需要外部系统 |
| `opscloud-ssh-core/server` | SSH 会话、命令和内置 SSH Server | 监听 2222 |
| `opscloud-terminal*` | Web 终端、Kubernetes 终端和审计 | 依赖 WebSocket 和本地审计目录 |
| `opscloud-guacamole` | RDP/VNC 协议接入 | 使用时需要 Guacamole 环境 |
| `opscloud-workorder` | 工单查询、审批和处理器 | 与数据源和权限联动 |
| `opscloud-event` | 内部事件发布与消费 | 单进程内使用 |
| `opscloud-otp` | MFA/OTP | 认证能力的一部分 |

### 2.3 集群机制

生产 profile 中包含以下集群能力：

- Quartz 使用 MySQL `LocalDataSourceJobStore`，表前缀为 `qrtz_`，配置为集群模式。
- ShedLock 使用同一个 MySQL DataSource 和数据库时间，避免多实例重复执行定时任务。
- Redis 用于缓存和业务并发锁。
- `/api/instance/health/lb-check` 用于负载均衡健康检查。

Quartz 配置只在 active profile 为 `prod` 时启用。错误地使用默认 `dev` profile 构建或运行，会导致生产调度和实例注册行为与预期不同。

WebSocket 和 SSH 会话仍包含节点本地状态。多实例部署时建议对长连接使用会话保持，或确保客户端重连逻辑能够切换节点。

## 3. 部署方式选择

### 3.1 推荐方案

生产手工部署主线采用：

```text
Nginx/LB + systemd + Java 21 JAR + 外部 MySQL 8 + 外部 Redis
```

原因：

- 与当前仓库实际产物一致。
- 不依赖本地 Compose 数据卷，适合接入托管 MySQL、Redis 和现有负载均衡。
- MySQL 和 Redis 外置后，主要业务状态集中管理，应用节点更容易扩缩容。
- systemd 能处理自动启动、失败重启和优雅停止。

### 3.2 最小验证环境

最小环境可以只有一台应用服务器，但 MySQL、Redis建议使用外部托管实例：

```text
1 x OpsCloud application node
1 x external MySQL 8
1 x external Redis
```

只有在需要对应功能时，再接入 Jenkins、Kubernetes、GitLab 和云账号。

### 3.3 生产集群

生产建议至少两个应用节点：

```text
Load Balancer
  |- OpsCloud node A :8080 / :2222
  `- OpsCloud node B :8080 / :2222

Shared MySQL 8
Shared Redis
Centralized logs and monitoring
```

两个节点必须使用相同的：

- 应用版本和生产配置。
- Jasypt 主密钥。
- MySQL 数据库。
- Redis 实例或逻辑集群。
- 时区和系统时间同步策略。

### 3.4 Docker Compose 完整栈

Compose 适合最快部署、演示和小规模自托管。最短流程：

```bash
cp .env.example .env
# 编辑 .env，填写 MySQL、Redis 和 Jasypt Secret
docker compose up -d --build
docker compose ps
docker compose logs -f app
```

服务关系：

| 服务 | 作用 | 启动条件 |
| --- | --- | --- |
| `mysql` | MySQL 8 业务库 | 自身健康检查 |
| `redis` | 缓存和锁 | 自身健康检查 |
| `db-init` | 业务 SQL、Quartz schema 和初始化标记 | MySQL 健康后一次性执行 |
| `app` | 前后端一体的 OpsCloud 应用 | MySQL/Redis 健康且 db-init 成功 |

MySQL、Redis 不映射宿主机端口；应用映射 8080 和 2222。数据库、Redis、日志和 `opscloud-data` 使用命名卷持久化。完整说明见 `docker/README.md`。

## 4. 部署前规划

### 4.1 软件要求

应用构建机：

- Git
- OpenJDK 21
- Maven 3.9.x
- Node.js 兼容版本和 npm，用于单独构建前端

应用运行机：

- 64 位 Linux
- OpenJDK 21 JRE/JDK
- systemd
- Nginx 或已有负载均衡器
- `curl`、`ss`、`journalctl` 等诊断工具

README 记录的前端开发环境是 Node.js 16.13.0，但该版本已经老旧。前端依赖版本不在本仓库中，构建时应优先遵循 `opscloud4-web` 仓库中的 lock 文件、`engines` 或 `.nvmrc`，不要直接对旧项目做无验证的 Node 大版本升级。

### 4.2 网络和端口

| 方向 | 端口 | 用途 | 建议 |
| --- | --- | --- | --- |
| 用户到 Nginx/LB | 80/443 | Web、API、WebSocket | 生产只开放 443 |
| Nginx/LB 到应用 | 8080/TCP | Spring Boot HTTP | 只允许内网访问 |
| SSH 用户到应用/LB | 2222/TCP | 内置 SSH Server | 限制来源网段 |
| 应用到 MySQL | 3306/TCP | 业务库、Quartz、ShedLock | 只允许应用网段 |
| 应用到 Redis | 6379/TCP 或托管端口 | 缓存和锁 | 只允许应用网段 |
| 应用到外部平台 | HTTPS/平台端口 | 数据源接入 | 按已启用数据源放行 |

WebSocket 与普通 HTTP 使用同一个 8080 端口。2222 是独立 SSH 协议，不能通过普通 Nginx HTTP `location` 代理；它需要防火墙直通、四层负载均衡或 Nginx stream 模块。

### 4.3 系统目录

建议使用以下布局：

```text
/opt/opscloud/releases/          # 版本化 JAR
/opt/opscloud/current/           # 指向当前版本的软链接
/etc/opscloud/                   # 环境变量或外部配置
/var/lib/opscloud/               # opscloud 用户 HOME
/var/lib/opscloud/logs/          # 应用日志根目录
/var/lib/opscloud/opscloud-data/ # 数据、审计、SSH Host Key
```

生产配置默认基于 `${HOME}` 生成目录：

```text
${HOME}/logs/opscloud/info.log
${HOME}/logs/opscloud/error.log
${HOME}/opscloud-data/
${HOME}/opscloud-data/ssh/audit/
${HOME}/opscloud-data/ssh-server/hostKey.ser
```

因此 systemd 中应明确设置 `HOME=/var/lib/opscloud`，并保证运行用户可写。

## 5. 准备 MySQL

### 5.1 创建库和用户

当前所有 profile 中的默认数据库名是 `opscloud4-prod`。如果使用其他名称，必须同步修改 JDBC URL。

使用管理员账号连接 MySQL 后执行：

```sql
CREATE DATABASE `opscloud4-prod`
  CHARACTER SET utf8mb4
  COLLATE utf8mb4_unicode_ci;

CREATE USER 'opscloud4'@'10.%' IDENTIFIED BY 'REPLACE_WITH_STRONG_PASSWORD';
GRANT ALL PRIVILEGES ON `opscloud4-prod`.* TO 'opscloud4'@'10.%';
FLUSH PRIVILEGES;
```

把 `'10.%'` 替换为实际应用网段。不要在公网数据库上直接授权 `'%'`，除非还有严格的安全组、TLS 和账号控制。

### 5.2 获取并导入 SQL

仓库本身没有 Flyway/Liquibase 迁移。README 提供了 4.6.0 SQL：

```text
https://opscloud4-web.oss-eu-west-1.aliyuncs.com/package/4.6.0/opscloud4-github.sql
```

下载后先记录校验值，再导入：

```bash
sha256sum opscloud4-github.sql
mysql -h db.example.internal -u opscloud4 -p opscloud4-prod < opscloud4-github.sql
```

不要把密码直接写在命令行 `-pPASSWORD` 中，避免出现在 shell history 和进程列表。

Compose 的 `db-init` 镜像会在构建阶段通过下面的 SHA-256 固化同一 SQL，内容不匹配时构建失败：

```text
679f3617a81f485c3e18587b96dc57aad88bbf0bdb125f6419f331522e477ed2
```

### 5.3 检查关键表

```sql
USE `opscloud4-prod`;
SHOW TABLES;
SHOW TABLES LIKE 'qrtz\_%';
SHOW TABLES LIKE 'shedlock';
```

已核对的官方 4.6.0 SQL 包含 `shedlock`，但不包含任何 `qrtz_` 表。Compose 会额外安装与 Spring Boot 3.2.5 管理版本一致的 Quartz 2.3.2 MySQL schema；表名使用 `quartz.properties` 配置的小写前缀和 Quartz 固定大写名称，例如 `qrtz_TRIGGERS` 与 `qrtz_LOCKS`。手工部署必须执行同等补表操作，不能只导入官方业务 SQL 后直接启动生产调度。

### 5.4 数据库连接模板

```text
jdbc:mysql://db.example.internal:3306/opscloud4-prod?useUnicode=true&characterEncoding=utf8&autoReconnect=true&failOverReadOnly=false&useInformationSchema=true&tinyInt1isBit=true&nullCatalogMeansCurrent=true&serverTimezone=Asia/Shanghai&allowMultiQueries=true
```

生产数据库启用 TLS 时，应按数据库服务商要求补充 SSL 参数和证书，不要盲目复制关闭 TLS 的旧配置。

## 6. 准备 Redis

为 OpsCloud 创建独立实例或至少独立访问账号。不要与不受信任的业务共享无认证 Redis。

基础检查：

```bash
redis-cli -h redis.example.internal -p 6379 --askpass PING
```

预期输出：

```text
PONG
```

当前生产配置使用的属性前缀是：

```yaml
spring:
  data:
    redis:
```

历史文档中的 `spring.redis.*` 是旧写法。仓库内 `application-pre.yml` 仍然使用旧前缀，预发布环境上线前必须修正并验证，不能直接假定它与 Spring Boot 3.2.5 的生产配置等价。

## 7. 构建前端

前端是独立仓库：

```text
https://github.com/ixrjog/opscloud4-web
```

构建示例：

```bash
git clone https://github.com/ixrjog/opscloud4-web.git
cd opscloud4-web
npm ci
npm run build:prod
```

如果仓库没有可用 lock 文件，才改用 `npm install`。构建结果通常位于 `dist/`。

把前端文件复制到后端资源目录：

```bash
cd /path/to/opscloud4
mkdir -p opscloud-manage/src/main/resources/static
cp -a /path/to/opscloud4-web/dist/. \
  opscloud-manage/src/main/resources/static/
```

`static/` 被 `.gitignore` 忽略，当前后端仓库也没有这个目录。因此每次在干净构建机上发布，都必须显式执行前端构建和复制步骤，否则 JAR 可能只有 API，没有可用 Web UI。

复制后至少检查：

```bash
test -f opscloud-manage/src/main/resources/static/index.html
```

## 8. 理解 profile 和配置

### 8.1 Maven profile

`opscloud-manage/pom.xml` 定义了：

| Maven profile | 打包文件 | 用途 |
| --- | --- | --- |
| `local` | `application-local.yml` | 本地开发 |
| `dev` | `application-dev.yml` | 开发，且是 Maven 默认 profile |
| `github` | `application-github.yml` | 公共示例/历史发布 |
| `pre` | `application-pre.yml` | 预发布，但配置结构需要修正 |
| `prod` | `application-prod.yml` | 生产 |

构建时，Maven 会把 `application.yml` 中的 `spring.profiles.active: '@env@'` 替换为选定环境，并只包含对应的 `application-${env}.yml`。

因此生产构建必须显式使用 `-Pprod`。漏掉该参数会使用默认 `dev` profile。

### 8.2 必要配置

生产至少需要以下配置：

```yaml
spring:
  data:
    redis:
      host: redis.example.internal
      port: 6379
      password: REPLACE_ME
  datasource:
    url: jdbc:mysql://db.example.internal:3306/opscloud4-prod?...省略参数...
    username: opscloud4
    password: REPLACE_ME
    driver-class-name: com.mysql.cj.jdbc.Driver
```

推荐通过受控环境变量覆盖连接信息，而不是把生产明文提交到 Git：

```text
SPRING_PROFILES_ACTIVE=prod
SPRING_DATA_REDIS_HOST=redis.example.internal
SPRING_DATA_REDIS_PORT=6379
SPRING_DATA_REDIS_PASSWORD=REPLACE_ME
SPRING_DATASOURCE_URL=jdbc:mysql://db.example.internal:3306/opscloud4-prod?...
SPRING_DATASOURCE_USERNAME=opscloud4
SPRING_DATASOURCE_PASSWORD=REPLACE_ME
JASYPT_ENCRYPTOR_PASSWORD=REPLACE_WITH_MASTER_SECRET
```

### 8.3 Jasypt 主密钥

Jasypt 不只是用于配置文件。代码还使用同一个 `StringEncryptor` 加解密数据库中的凭据、用户密码、Kubernetes kubeconfig 和数据源 Secret。

必须遵守以下规则：

1. 同一环境的所有应用节点使用相同主密钥。
2. 导入的 SQL、配置文件中的 `ENC(...)` 和主密钥必须匹配。
3. 任意更换主密钥前，先制定全部密文的解密、重新加密和回滚方案。
4. 主密钥不进入 Git、JAR、普通日志和部署文档。
5. 备份数据库时，同时在独立密钥系统中备份主密钥；只保留数据库而丢失密钥，密文无法恢复。

不能对已有 4.6.0 SQL 随意生成一个新密钥并期待原密文自动可用。若拿不到与交付 SQL 匹配的密钥，应先清理或重新加密初始化数据，而不是反复尝试未知密钥。

## 9. 构建后端

### 9.1 检查工具链

```bash
java -version
mvn -version
```

两条命令都应显示 Java 21。

### 9.2 构建生产 JAR

在仓库根目录执行：

```bash
mvn -Dmaven.test.skip=true \
  -Pprod \
  -pl opscloud-manage \
  -am \
  clean package
```

产物：

```text
opscloud-manage/target/opscloud-manage-prod.jar
```

当前 `opscloud-manage/pom.xml` 中 Surefire 配置为 `<skip>true</skip>`，所以现有发布构建不会执行测试。构建成功只能证明编译和打包成功，不能替代集成验证。

### 9.3 校验产物

```bash
test -s opscloud-manage/target/opscloud-manage-prod.jar
jar tf opscloud-manage/target/opscloud-manage-prod.jar \
  | grep 'BOOT-INF/classes/application-prod.yml'
jar tf opscloud-manage/target/opscloud-manage-prod.jar \
  | grep 'BOOT-INF/classes/static/index.html'
sha256sum opscloud-manage/target/opscloud-manage-prod.jar
```

第二个 `grep` 失败表示前端没有进入 JAR，应回到前端复制步骤。

## 10. 首次前台启动

在接入 systemd 之前，先以前台方式验证一次。不要一开始就在负载均衡后面排查所有组件。

```bash
export HOME=/var/lib/opscloud
export SPRING_PROFILES_ACTIVE=prod
export SPRING_DATA_REDIS_HOST=redis.example.internal
export SPRING_DATA_REDIS_PORT=6379
export SPRING_DATA_REDIS_PASSWORD='REPLACE_ME'
export SPRING_DATASOURCE_URL='jdbc:mysql://db.example.internal:3306/opscloud4-prod?useUnicode=true&characterEncoding=utf8&serverTimezone=Asia/Shanghai&allowMultiQueries=true'
export SPRING_DATASOURCE_USERNAME=opscloud4
export SPRING_DATASOURCE_PASSWORD='REPLACE_ME'
export JASYPT_ENCRYPTOR_PASSWORD='REPLACE_WITH_MASTER_SECRET'

java \
  -Xms512m \
  -Xmx2g \
  -Dfile.encoding=UTF-8 \
  --add-opens=java.base/java.lang=ALL-UNNAMED \
  --add-opens=java.base/sun.net.util=ALL-UNNAMED \
  -jar opscloud-manage-prod.jar
```

4GB 验证机把 `-Xmx2g` 调整为 `-Xmx1536m`。不要使用旧文档中的 `-XX:+UseConcMarkSweepGC`，CMS 已不适用于 Java 21。

启动时重点观察：

```text
Start verification MySQL connection succeeded
Start verification Redis connection succeeded
Opscloud 4 <Spring Boot 3.2.5>
```

项目文件日志默认位于：

```text
/var/lib/opscloud/logs/opscloud/info.log
/var/lib/opscloud/logs/opscloud/error.log
```

Logback 虽然定义了控制台 appender，但生产 root logger 没有引用它。排查时不能只看 `journalctl`，还要直接查看上述文件。

## 11. 安装 systemd 服务

### 11.1 创建用户和目录

```bash
sudo useradd --system \
  --create-home \
  --home-dir /var/lib/opscloud \
  --shell /usr/sbin/nologin \
  opscloud

sudo install -d -o opscloud -g opscloud -m 0750 \
  /opt/opscloud/releases/4.6.0 \
  /etc/opscloud \
  /var/lib/opscloud/logs \
  /var/lib/opscloud/opscloud-data

sudo install -o opscloud -g opscloud -m 0640 \
  opscloud-manage/target/opscloud-manage-prod.jar \
  /opt/opscloud/releases/4.6.0/opscloud-manage-prod.jar

sudo ln -sfn /opt/opscloud/releases/4.6.0 /opt/opscloud/current
```

### 11.2 创建环境文件

创建 `/etc/opscloud/opscloud.env`：

```text
SPRING_PROFILES_ACTIVE=prod
SPRING_DATA_REDIS_HOST=redis.example.internal
SPRING_DATA_REDIS_PORT=6379
SPRING_DATA_REDIS_PASSWORD=REPLACE_ME
SPRING_DATASOURCE_URL=jdbc:mysql://db.example.internal:3306/opscloud4-prod?useUnicode=true&characterEncoding=utf8&serverTimezone=Asia/Shanghai&allowMultiQueries=true
SPRING_DATASOURCE_USERNAME=opscloud4
SPRING_DATASOURCE_PASSWORD=REPLACE_ME
JASYPT_ENCRYPTOR_PASSWORD=REPLACE_WITH_MASTER_SECRET
SERVER_PORT=8080
SSH_SHELL_PORT=2222
```

包含空格或特殊字符的值应按 systemd EnvironmentFile 语法正确引用。设置权限：

```bash
sudo chown root:opscloud /etc/opscloud/opscloud.env
sudo chmod 0640 /etc/opscloud/opscloud.env
```

### 11.3 创建 unit

创建 `/etc/systemd/system/opscloud.service`：

```ini
[Unit]
Description=OpsCloud4
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=opscloud
Group=opscloud
WorkingDirectory=/opt/opscloud/current
Environment=HOME=/var/lib/opscloud
EnvironmentFile=/etc/opscloud/opscloud.env
ExecStart=/usr/bin/java \
  -Xms1g \
  -Xmx4g \
  -Dfile.encoding=UTF-8 \
  --add-opens=java.base/java.lang=ALL-UNNAMED \
  --add-opens=java.base/sun.net.util=ALL-UNNAMED \
  -jar /opt/opscloud/current/opscloud-manage-prod.jar
SuccessExitStatus=143
Restart=on-failure
RestartSec=5
TimeoutStopSec=75
LimitNOFILE=65535
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
```

说明：

- `TimeoutStopSec=75` 大于应用配置的 60 秒优雅关闭窗口。
- 8GB 服务器可以从 `-Xmx4g` 起步；4GB 验证机改为 `-Xms512m -Xmx1536m`。
- `/usr/bin/java` 必须实际指向 Java 21，可用 `readlink -f /usr/bin/java` 验证。
- 不要把数据库密码或 Jasypt 密钥直接写进 unit 文件。

启动服务：

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now opscloud
sudo systemctl status opscloud --no-pager
```

查看日志：

```bash
sudo journalctl -u opscloud -n 100 --no-pager
sudo tail -F /var/lib/opscloud/logs/opscloud/info.log
sudo tail -F /var/lib/opscloud/logs/opscloud/error.log
```

## 12. 配置 Nginx

下面配置同时代理普通 HTTP 和 WebSocket：

```nginx
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}

upstream opscloud_backend {
    server 127.0.0.1:8080;
    keepalive 32;
}

server {
    listen 80;
    server_name opscloud.example.com;

    client_max_body_size 200m;

    location / {
        proxy_pass http://opscloud_backend;
        proxy_http_version 1.1;

        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;

        proxy_connect_timeout 10s;
        proxy_send_timeout 3600s;
        proxy_read_timeout 3600s;
    }
}
```

生产应增加 TLS 并把 HTTP 重定向到 HTTPS。`proxy_read_timeout` 较长是为了 Web 终端、构建日志和持续交付长连接。

检查并重载：

```bash
sudo nginx -t
sudo systemctl reload nginx
```

SSH 2222 可以直接暴露，也可以使用四层负载均衡。集群节点如果使用不同 SSH Host Key，客户端在节点切换时会出现主机指纹变化。应选择以下方案之一：

- 安全分发同一个 Host Key 到所有 SSH 服务节点。
- 使用四层会话保持，让同一客户端固定访问同一节点。
- 使用不同主机名明确区分各节点。

## 13. 上线验证

### 13.1 监听端口

```bash
sudo ss -lntp | grep -E ':8080|:2222'
```

### 13.2 HTTP 和健康检查

```bash
curl -fsS http://127.0.0.1:8080/api/instance/version
curl -fsS http://127.0.0.1:8080/api/instance/health/lb-check
curl -I http://127.0.0.1:8080/swagger-ui.html
```

健康检查不是单纯的“Java 进程存活”。代码会按本机 IP 查找实例记录，并要求实例处于 active 状态；未注册、IP 识别错误或实例被停用时返回 HTTP 503。负载均衡上线前要确认返回内容中的健康状态为正常。

### 13.3 Web UI

检查：

- 首页静态资源没有 404。
- 浏览器控制台没有 WebSocket 连接错误。
- API 请求指向当前域名，而不是前端构建时写死的旧域名。
- 登录后立即修改或禁用 README 中记录的默认空密码账号。

### 13.4 数据库与 Redis

```bash
mysql -h db.example.internal -u opscloud4 -p \
  -e 'SELECT 1' opscloud4-prod
redis-cli -h redis.example.internal -p 6379 --askpass PING
```

### 13.5 外部数据源

不要在首次上线时一次配置所有数据源。建议按以下顺序逐个接入：

1. GitLab/Jenkins 等研发基础设施。
2. Kubernetes 或云账号。
3. Zabbix、Nacos、Apollo、LDAP 等外围系统。
4. 每新增一个实例，先执行连接测试，再启用资产拉取或定时任务。

## 14. 集群部署注意事项

### 14.1 应用节点

每个节点应：

- 使用相同 JAR 校验值。
- 使用相同 `prod` profile 和 Jasypt 主密钥。
- 使用共享 MySQL 和 Redis。
- 设置唯一、稳定、能够被应用识别的主机 IP。
- 在实例管理中保持 active。

### 14.2 Quartz 和 ShedLock

导入 SQL 后确认 Quartz 和 ShedLock 表存在。所有节点必须时间同步：

```bash
timedatectl status
```

Quartz 已配置 `instanceId=AUTO` 和 `isClustered=true`。ShedLock 使用数据库时间，因此数据库时间和时区同样需要监控。

### 14.3 负载均衡

- HTTP 健康检查：`GET /api/instance/health/lb-check`。
- 健康响应加入流量，不健康或 503 时摘除。
- WebSocket 建议会话保持。
- SSH 2222 使用 TCP 健康检查和四层转发。
- 应用的 8080、2222 不应直接暴露给不受信任公网。

### 14.4 本地状态

以下内容默认位于节点本地：

- 日志。
- SSH 审计文件。
- SSH Server Host Key。
- 部分终端会话状态。

应使用日志采集系统汇聚日志，并单独规划审计文件和 Host Key 的备份、共享或归档策略。

## 15. 监控、备份和巡检

### 15.1 建议监控项

应用节点：

- `/api/instance/health/lb-check` 状态和耗时。
- JVM heap、Metaspace、直接内存、GC 暂停。
- 进程 RSS 和系统可用内存。
- 8080/2222 连接数。
- WebSocket、SSH 会话数。
- 文件描述符使用率。
- `error.log` 增长速度。

MySQL：

- 连接数、慢查询、锁等待和磁盘空间。
- Quartz 表的锁与触发器积压。
- ShedLock 记录是否长期不释放。

Redis：

- 连接数、内存、延迟、拒绝连接和淘汰数。

### 15.2 备份范围

至少备份：

1. MySQL 全库及恢复校验记录。
2. `/var/lib/opscloud/opscloud-data/`。
3. Jasypt 主密钥，保存到独立密钥系统。
4. 每个发布 JAR 的 SHA-256、Git commit 和构建日志。
5. Nginx、systemd 和环境配置的受控副本。

示例：

```bash
mysqldump \
  -h db.example.internal \
  -u backup_user \
  -p \
  --single-transaction \
  --routines \
  --triggers \
  opscloud4-prod \
  | gzip > opscloud4-prod-$(date +%F-%H%M%S).sql.gz
```

备份成功不等于可恢复。需要定期在隔离环境执行恢复演练。

## 16. 升级和回滚

### 16.1 升级前

1. 阅读目标版本变更并确认 Java、数据库和前端要求。
2. 备份 MySQL、数据目录、当前 JAR 和配置。
3. 记录当前 JAR SHA-256 和 Git commit。
4. 在预发布环境验证 SQL、登录、终端、数据源和持续交付。
5. 确认新版本 SQL 是否可向后兼容。

项目没有自动数据库迁移框架，不能假定“替换 JAR”会自动升级表结构。

### 16.2 滚动升级

集群建议逐台执行：

1. 从负载均衡摘除节点。
2. 等待 HTTP/WebSocket/SSH 会话结束或通知用户断开。
3. 安装新 JAR 到新的 release 目录。
4. 更新 `/opt/opscloud/current` 软链接。
5. 重启并验证健康检查。
6. 恢复流量，再处理下一节点。

### 16.3 应用回滚

```bash
sudo systemctl stop opscloud
sudo ln -sfn /opt/opscloud/releases/PREVIOUS_VERSION /opt/opscloud/current
sudo systemctl start opscloud
curl -fsS http://127.0.0.1:8080/api/instance/health/lb-check
```

如果升级包含不兼容数据库变更，只回滚 JAR 可能无法恢复服务。数据库回滚必须基于已验证的备份和变更脚本单独决策。

## 17. 常见故障

### 17.1 应用启动后立即退出

优先检查：

```bash
tail -n 200 /var/lib/opscloud/logs/opscloud/error.log
journalctl -u opscloud -n 200 --no-pager
```

最常见原因：

- MySQL 地址、账号、密码或库名错误。
- Redis 地址、密码或网络策略错误。
- Jasypt 密钥与 `ENC(...)` 或数据库密文不匹配。
- 运行用户不能写日志或 `opscloud-data`。
- 实际 Java 版本不是 21。

### 17.2 MySQL 验证失败

```bash
mysql -h db.example.internal -u opscloud4 -p \
  -e 'SELECT NOW(), @@version, DATABASE()' opscloud4-prod
```

检查 DNS、安全组、授权来源、TLS、时区和 JDBC URL。

### 17.3 Redis 验证失败

```bash
redis-cli -h redis.example.internal -p 6379 --askpass PING
```

检查 ACL、密码、TLS 端口和 `spring.data.redis.*` 属性。预发布 profile 尤其要检查是否仍在使用旧 `spring.redis.*`。

### 17.4 后端正常但页面空白或 404

```bash
jar tf /opt/opscloud/current/opscloud-manage-prod.jar \
  | grep 'BOOT-INF/classes/static/index.html'
```

没有输出说明构建时未复制前端 `dist/`。

### 17.5 WebSocket 频繁断开

检查：

- Nginx 是否传递 `Upgrade` 和 `Connection`。
- `proxy_read_timeout` 是否足够。
- 负载均衡是否支持 WebSocket 和会话保持。
- 多节点间是否发生无状态重连。
- 防火墙、空闲连接超时和客户端网络。

### 17.6 健康检查返回 503

健康检查依赖实例表，不只依赖端口：

- 检查应用识别到的本机 IP。
- 检查该 IP 是否已注册到实例表。
- 检查实例是否 active。
- 检查是否使用 `prod` profile；实例自动注册仅在 prod 执行。

### 17.7 SSH 2222 无法连接

```bash
ss -lntp | grep ':2222'
```

检查 `SSH_SHELL_PORT`、防火墙、四层负载均衡、账号权限和 Host Key 文件权限。不要把 2222 配置到普通 HTTP 反向代理中。

### 17.8 4GB 服务器 OOM

```bash
systemctl show opscloud -p MainPID
ps -o pid,rss,vsz,cmd -p MAIN_PID
free -h
jcmd MAIN_PID GC.heap_info
```

处理顺序：

1. 将 `-Xmx` 控制在 1536MB 左右。
2. 确保 MySQL、Redis 不在本机。
3. 降低并发任务和终端会话数量。
4. 检查日志、文件缓存和直接内存。
5. 仍频繁接近上限时升级到 8GB，不要依赖 swap 掩盖长期内存不足。

## 18. 与旧部署文档的差异

| 旧资料 | 当前代码事实 | 处理方式 |
| --- | --- | --- |
| JDK 17 | Java 21 | 使用 Java 21 构建和运行 |
| Spring Boot 3.0/3.2.1 | 根 POM 为 3.2.5 | 以 POM 为准 |
| `spring.redis.*` | prod/dev 使用 `spring.data.redis.*` | 使用新前缀 |
| `spring.datasource.druid.opscloud.*` | prod 使用 `spring.datasource.*` | 使用当前配置结构 |
| `UseConcMarkSweepGC` | Java 21 不再适用 | 删除旧 GC 参数 |
| 数据库名 `opscloud4` | 当前 profile URL 使用 `opscloud4-prod` | 保持 JDBC URL 与实际库一致 |
| JAR 可能名为 `github` | prod 构建输出 `opscloud-manage-prod.jar` | 使用 `-Pprod` |
| 直接运行 `build.sh` | 脚本写死本机 Maven 路径和 OSS | 使用本文 Maven 命令 |
| 文档暗示前端已包含 | 当前 `static/` 不存在且被忽略 | 发布流水线显式构建和复制 |
| 项目没有一键容器部署 | 已新增多阶段 Dockerfile、Compose 和 db-init | 按 `docker/README.md` 配置 Secret 后启动 |

## 19. 上线检查清单

### 构建

- [ ] Git commit、Tag 和构建时间已记录。
- [ ] Java 21 和 Maven 版本已确认。
- [ ] 前端 `dist/` 已复制到后端 `static/`。
- [ ] 使用 `-Pprod` 构建。
- [ ] JAR 中包含 `application-prod.yml` 和 `static/index.html`。
- [ ] JAR SHA-256 已记录。
- [ ] 已知晓当前构建默认跳过测试。

### 基础设施

- [ ] MySQL 8 可连通，4.6.0 SQL 已导入。
- [ ] Quartz 与 ShedLock 表已确认。
- [ ] Redis 可认证并返回 `PONG`。
- [ ] 应用节点时间同步正常。
- [ ] 8080、2222、3306、6379 的网络策略符合最小权限。

### 安全

- [ ] Jasypt 主密钥来自受控密钥系统。
- [ ] 主密钥与已有密文匹配。
- [ ] 配置文件和环境文件权限正确。
- [ ] 默认空密码账号已修改或禁用。
- [ ] Swagger/API 文档未直接暴露给不受信任公网。
- [ ] 生产入口已启用 HTTPS。

### 运行

- [ ] systemd 服务已启用并可重启恢复。
- [ ] HTTP 8080 和 SSH 2222 正常监听。
- [ ] 健康检查返回健康状态。
- [ ] Web UI、API 和 WebSocket 已验证。
- [ ] 日志、审计、监控和告警已接入。
- [ ] 备份和回滚流程已演练。

## 20. 常用命令速查

```bash
# 构建
mvn -Dmaven.test.skip=true -Pprod -pl opscloud-manage -am clean package

# 检查产物
sha256sum opscloud-manage/target/opscloud-manage-prod.jar
jar tf opscloud-manage/target/opscloud-manage-prod.jar | grep application-prod.yml
jar tf opscloud-manage/target/opscloud-manage-prod.jar | grep static/index.html

# 服务
systemctl status opscloud --no-pager
systemctl restart opscloud
journalctl -u opscloud -n 100 --no-pager

# 文件日志
tail -F /var/lib/opscloud/logs/opscloud/info.log
tail -F /var/lib/opscloud/logs/opscloud/error.log

# 端口
ss -lntp | grep -E ':8080|:2222'

# 健康检查
curl -fsS http://127.0.0.1:8080/api/instance/health/lb-check

# MySQL / Redis
mysql -h db.example.internal -u opscloud4 -p opscloud4-prod
redis-cli -h redis.example.internal -p 6379 --askpass PING
```

## 21. 参考入口

- 当前仓库 README：`README.md`
- 根 Maven 模块和版本：`pom.xml`
- 启动模块：`opscloud-manage/pom.xml`
- 通用配置：`opscloud-manage/src/main/resources/application.yml`
- 生产配置：`opscloud-manage/src/main/resources/application-prod.yml`
- Quartz 配置：`opscloud-manage/src/main/resources/quartz.properties`
- Logback 配置：`opscloud-manage/src/main/resources/logback-spring.xml`
- Compose 拓扑：`compose.yaml`
- Compose 快速部署：`docker/README.md`
- 历史看云文档：<https://www.kancloud.cn/ixrjog/opscloud4/2361886>

Compose 部署资产已经进入仓库，但项目仍没有通用数据库迁移框架。升级部署自动化时，应同步更新本文、README、SQL 校验值和可执行资产，并在隔离目标环境完成从零部署、升级、备份和回滚验证。
