#!/bin/sh
set -eu

usage() {
  cat <<'HELP'
交互构建: sh build-seatunnel-image.sh
指定文件: sh build-seatunnel-image.sh [--push] <SeaTunnel 二进制发行包.tar.gz>

本地和推送模式都构建 linux/amd64 和 linux/arm64。
默认将双架构镜像加载到本地 Docker（需要 containerd 镜像存储）。加 --push 则推送到阿里云。
标准包名 apache-seatunnel-<版本>-bin.tar.gz 会自动提供镜像标签。
如果包已改名，可通过 SEATUNNEL_VERSION 指定标签。
可通过 SEATUNNEL_IMAGE_REPOSITORY 覆盖镜像仓库。
HELP
}

output=--load
archive=""
for arg in "$@"; do
  case "$arg" in
    --push) output=--push ;;
    -h|--help) usage; exit 0 ;;
    -*) usage >&2; exit 2 ;;
    *)
      if [ -n "$archive" ]; then usage >&2; exit 2; fi
      archive="$arg"
      ;;
  esac
done
interactive=false
if [ -z "$archive" ]; then interactive=true; fi
while :; do
  if [ "$interactive" = true ]; then
    printf '请输入 SeaTunnel 二进制发行包的路径: ' >&2
    IFS= read -r archive || exit 1
    case "$archive" in
      '~/'*) archive="$HOME/${archive#??}" ;;
    esac
  fi
  case "${archive##*/}" in
    apache-seatunnel-edge-agent-*-bin.tar.gz)
      echo "这是 Edge Agent 包，请选择 SeaTunnel 主发行包。" >&2 ;;
    *)
      if [ -f "$archive" ] && [ -r "$archive" ] && [ -s "$archive" ]; then break; fi
      echo "发行包不存在、不可读或为空: $archive" >&2 ;;
  esac
  if [ "$interactive" = false ]; then exit 1; fi
done
case "$archive" in -*) archive="./$archive" ;; esac

filename=${archive##*/}
version=${SEATUNNEL_VERSION:-}
case "$filename" in
  apache-seatunnel-*-bin.tar.gz)
    inferred=${filename#apache-seatunnel-}
    version=${version:-${inferred%-bin.tar.gz}} ;;
esac
while :; do
  case "$version" in
    ''|[.-]*|*[!a-zA-Z0-9_.-]*) ;;
    *) if [ "${#version}" -le 128 ]; then break; fi ;;
  esac
  if [ "$interactive" = false ]; then
    echo "无法确定有效的镜像标签，请设置 SEATUNNEL_VERSION 后重试。" >&2
    exit 1
  fi
  printf '请输入有效的镜像标签（例如 3.1.1-SNAPSHOT）: ' >&2
  IFS= read -r version || exit 1
done

platforms="linux/amd64,linux/arm64"
repository="${SEATUNNEL_IMAGE_REPOSITORY:-crpi-kf13onfj0v8f6jax.cn-shanghai.personal.cr.aliyuncs.com/qiantongkeji/seatunnel}"
image="$repository:$version"

if [ "$interactive" = true ] && [ "$output" = --load ]; then
  printf '目标镜像 %s (%s)\n' "$image" "$platforms"
  while :; do
    printf '推送到镜像仓库吗？[y/N，回车只构建到本地] ' >&2
    IFS= read -r answer || exit 1
    case "$answer" in
      y|Y|[Yy][Ee][Ss]|是) output=--push; break ;;
      ""|n|N|[Nn][Oo]|否) break ;;
      *) echo "请输入 y 或 n。" >&2 ;;
    esac
  done
fi

# 只把指定的包交给 Docker。同一文件系统优先用硬链接，避免复制大文件。
context=$(mktemp -d "${TMPDIR:-/tmp}/seatunnel-build.XXXXXXXX")
trap 'rm -rf -- "$context"' 0
# 官方 Dockerfile 用 VERSION 同时定位压缩包和解压后的顶层目录。
# 取包内版本，以便文件改名或镜像标签自定义后仍能构建。
top_dir=$(tar -tzf "$archive" | awk '{sub(/^\.\//, ""); split($0, path, "/"); if (path[1] != "" && path[1] != ".") {print path[1]; exit}}')
package_version=${top_dir#apache-seatunnel-}
case "$top_dir" in
  apache-seatunnel-?*) ;;
  *) echo "无法识别 SeaTunnel 发行包的顶层目录: $top_dir" >&2; exit 1 ;;
esac
case "$package_version" in
  *[!a-zA-Z0-9_.-]*) echo "无效的发行包版本: $package_version" >&2; exit 1 ;;
esac
mkdir "$context/target"
package="$context/target/apache-seatunnel-$package_version-bin.tar.gz"
ln -L "$archive" "$package" 2>/dev/null || cp "$archive" "$package"

official=$(dirname "$archive")/../src/main/docker/Dockerfile
if [ -f "$official" ]; then
  cp "$official" "$context/Dockerfile"
else
  # 单独分发脚本时使用同一份官方 Dockerfile。
  cat > "$context/Dockerfile" <<'DOCKERFILE'
FROM eclipse-temurin:11-jdk as builder

ARG VERSION

COPY ./target/apache-seatunnel-${VERSION}-bin.tar.gz /opt/
RUN cd /opt && \
    tar -zxvf apache-seatunnel-${VERSION}-bin.tar.gz && \
    mv apache-seatunnel-${VERSION} seatunnel && \
    rm apache-seatunnel-${VERSION}-bin.tar.gz && \
    sed -i 's/#rootLogger.appenderRef.consoleStdout.ref/rootLogger.appenderRef.consoleStdout.ref/' seatunnel/config/log4j2.properties && \
    sed -i 's/#rootLogger.appenderRef.consoleStderr.ref/rootLogger.appenderRef.consoleStderr.ref/' seatunnel/config/log4j2.properties && \
    sed -i 's/rootLogger.appenderRef.file.ref/#rootLogger.appenderRef.file.ref/' seatunnel/config/log4j2.properties && \
    cp seatunnel/config/hazelcast-master.yaml seatunnel/config/hazelcast-worker.yaml

FROM eclipse-temurin:11-jdk
RUN apt-get update \
    && apt-get install -y --no-install-recommends python3 \
    && rm -rf /var/lib/apt/lists/*
COPY --from=builder /opt/seatunnel /opt/seatunnel
WORKDIR /opt/seatunnel
DOCKERFILE
fi

# 解压和配置只处理发行包文件，在 Apple Silicon 上也可原生执行。
# 最终运行阶段仍使用 --platform 指定的架构。
sed 's/^FROM eclipse-temurin:11-jdk [aA][sS] builder$/FROM --platform=$BUILDPLATFORM eclipse-temurin:11-jdk AS builder/' \
  "$context/Dockerfile" > "$context/Dockerfile.native"

echo "使用 $archive 构建 $image ($platforms)"
docker buildx build \
  --platform "$platforms" --provenance=false --tag "$image" \
  --build-arg "VERSION=$package_version" --file "$context/Dockerfile.native" "$output" "$context"
