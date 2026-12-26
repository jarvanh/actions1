# OpenList WoPan 并发上传版：源码内编译（CGO_ENABLED=0 静态）+ 官方 beta 基镜像
FROM golang:1.27-alpine AS builder
WORKDIR /src
RUN apk add --no-cache git
COPY .sdk-wopan/ /src/.sdk-wopan/
COPY go.mod go.sum ./
RUN sed -i 's#=> ./.sdk-wopan#=> /src/.sdk-wopan#' go.mod
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -o /out/openlist-static -ldflags="-w -s" -tags=jsoniter . && \
    test -d /src/public/dist

FROM openlistteam/openlist:beta
USER root
COPY --from=builder --chmod=755 /out/openlist-static /opt/openlist/openlist
USER openlist
