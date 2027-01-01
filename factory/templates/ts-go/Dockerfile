# The base images are the factory store's copies, by their linux/amd64
# digests. They are public, so the build needs no login.
ARG UPSTREAM=git.aisoftwarefactory.world/upstream/
# pin docker.io/library/node:24-bookworm-slim
FROM ${UPSTREAM}docker.io/library/node:24-bookworm-slim@sha256:1e2a191da7ef812346099744c3eabe9206ad21fdde53e9c2f5d2eaa76aeb60e0 AS web
WORKDIR /src/web
COPY web/package.json web/package-lock.json ./
RUN npm ci --ignore-scripts
COPY web/ ./
RUN npm run build

# pin docker.io/library/golang:*.*.*
FROM ${UPSTREAM}docker.io/library/golang:1.26.12@sha256:f428f2b6fd3eba673d716c52be465c3881127a51c1b4ebe3d6e21dc19a27530d AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . ./
COPY --from=web /src/web/dist ./web/dist
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/server ./cmd/server

# pin docker.io/library/debian:bookworm-slim
FROM ${UPSTREAM}docker.io/library/debian:bookworm-slim@sha256:89752e4ca018819124905ecbc6990f385c0e2aab3b7cf7ccb104d7ad3fc5ab5b
RUN groupadd --system --gid 65532 app && useradd --system --uid 65532 --gid app app && mkdir -p /data && chown app:app /data
ENV DATA_DIR=/data
COPY --from=build /out/server /usr/local/bin/server
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/server"]
