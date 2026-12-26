# OpenList WoPan 并发上传版：源码内编译（CGO_ENABLED=0 静态）+ 官方 beta 基镜像
FROM golang:1.27-alpine AS builder
WORKDIR /src
RUN apk add --no-cache git curl jq tar
COPY .sdk-wopan/ /src/.sdk-wopan/
COPY go.mod go.sum ./
RUN sed -i 's#=> ./.sdk-wopan#=> /src/.sdk-wopan#' go.mod
RUN go mod download
COPY . .
# public/dist 被 .gitignore 挡了：构建时从官方 Frontend edge release 下载（与 build.sh 同源）
RUN VER=$(curl -fsSL https://api.github.com/repos/OpenListTeam/OpenList-Frontend/releases/tags/edge | grep -oE 'openlist-frontend-dist-v[0-9.]+-[0-9a-f]+\\.tar\\.gz' | head -1) && \
    curl -fsSL "https://github.com/OpenListTeam/OpenList-Frontend/releases/download/edge/$VER" -o /tmp/dist.tar.gz && \
    rm -rf public/dist && mkdir -p public/dist && \
    tar -zxf /tmp/dist.tar.gz -C public/dist
RUN CGO_ENABLED=0 go build -o /out/openlist-static -ldflags="-w -s" -tags=jsoniter . && \
    test -d /src/public/dist && test -f /out/openlist-static

FROM openlistteam/openlist:beta
USER root
COPY --from=builder --chmod=755 /out/openlist-static /opt/openlist/openlist
USER openlist
