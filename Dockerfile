FROM golang:1.25-alpine@sha256:1ae0735f00daffa3aaf1363a5184c0d2dc55c78e3db4ec70241cdac97bf84b59 AS build

WORKDIR /cellar

COPY go.mod go.sum ./

RUN go mod download

COPY . .

ARG APP_VERSION

RUN go build -o /out/cellar -ldflags="-X main.version=${APP_VERSION}" cellar/cmd/cellar

FROM alpine:3@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf

ARG GID=9001
ARG GROUP=cellar
ARG UID=9001
ARG USER=cellar

RUN addgroup -S -g $GID $GROUP && \
    adduser -DS -h /app -u $UID -G $GROUP $USER

USER $USER

WORKDIR /app

COPY --from=build \
     --chown=$USER \
     /out/cellar .

COPY --chown=$USER \
     docker-entrypoint.sh ./docker-entrypoint

RUN chmod +x docker-entrypoint

ENV DISABLE_SWAGGER=true
ENV APP_BIND_ADDRESS=:8080
ENV GIN_MODE=release


EXPOSE 8080

ENTRYPOINT [ "./docker-entrypoint" ]
