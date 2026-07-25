# syntax=docker/dockerfile:1.7

ARG NODE_IMAGE=node:16.20.2-bullseye
ARG MAVEN_IMAGE=maven:3.9.11-eclipse-temurin-21
ARG RUNTIME_IMAGE=eclipse-temurin:21-jre-jammy

FROM ${NODE_IMAGE} AS web-builder

ARG OPSCLOUD_WEB_REPOSITORY=https://github.com/ixrjog/opscloud4-web.git
ARG OPSCLOUD_WEB_REF=b1332568cf203578b12468d94e4e0b5b9862f792
ARG WEB_BUILD_MAX_OLD_SPACE_SIZE=2048

RUN apt-get update \
    && apt-get install -y --no-install-recommends git ca-certificates \
    && rm -rf /var/lib/apt/lists/*

RUN git init /src \
    && cd /src \
    && git remote add origin "${OPSCLOUD_WEB_REPOSITORY}" \
    && git fetch --depth 1 origin "${OPSCLOUD_WEB_REF}" \
    && git checkout --detach FETCH_HEAD

WORKDIR /src

COPY docker/web/normalize-package-lock.js /usr/local/bin/normalize-package-lock.js

RUN --mount=type=cache,target=/root/.npm \
    node /usr/local/bin/normalize-package-lock.js package-lock.json \
    && npm ci --registry=https://registry.npmjs.org --no-audit --no-fund

RUN NODE_OPTIONS="--max_old_space_size=${WEB_BUILD_MAX_OLD_SPACE_SIZE}" \
    ./node_modules/.bin/vue-cli-service build --mode prod

FROM ${MAVEN_IMAGE} AS backend-builder

WORKDIR /workspace
COPY . .

RUN rm -rf opscloud-manage/src/main/resources/static \
    && mkdir -p opscloud-manage/src/main/resources/static

COPY --from=web-builder /src/dist/ opscloud-manage/src/main/resources/static/

RUN --mount=type=cache,target=/root/.m2 \
    mvn -Dmaven.test.skip=true \
      -Pprod \
      -pl opscloud-manage \
      -am \
      clean package \
    && test -s opscloud-manage/target/opscloud-manage-prod.jar \
    && jar tf opscloud-manage/target/opscloud-manage-prod.jar \
      | grep -q 'BOOT-INF/classes/static/index.html'

FROM ${RUNTIME_IMAGE} AS runtime

ARG OPSCLOUD_VERSION=4.6.0

LABEL org.opencontainers.image.title="OpsCloud4" \
      org.opencontainers.image.version="${OPSCLOUD_VERSION}" \
      org.opencontainers.image.source="https://github.com/ixrjog/opscloud4"

RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      ca-certificates curl tzdata util-linux \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid 10001 opscloud \
    && useradd --uid 10001 --gid 10001 --home-dir /var/lib/opscloud \
      --create-home --shell /usr/sbin/nologin opscloud \
    && install -d -o opscloud -g opscloud -m 0750 \
      /opt/opscloud /var/lib/opscloud/logs /var/lib/opscloud/opscloud-data

WORKDIR /opt/opscloud

COPY --from=backend-builder \
  /workspace/opscloud-manage/target/opscloud-manage-prod.jar \
  /opt/opscloud/opscloud-manage-prod.jar
COPY docker/app/entrypoint.sh /opt/opscloud/entrypoint.sh

RUN chmod 0755 /opt/opscloud/entrypoint.sh \
    && chown opscloud:opscloud /opt/opscloud/opscloud-manage-prod.jar

ENV HOME=/var/lib/opscloud \
    TZ=Asia/Shanghai \
    JAVA_OPTS="-Xms512m -Xmx1536m"

EXPOSE 8080 2222

VOLUME ["/var/lib/opscloud/logs", "/var/lib/opscloud/opscloud-data"]

STOPSIGNAL SIGTERM

HEALTHCHECK --interval=15s --timeout=3s --start-period=90s --retries=5 \
  CMD ["bash", "-ec", ": >/dev/tcp/127.0.0.1/8080"]

ENTRYPOINT ["/opt/opscloud/entrypoint.sh"]
