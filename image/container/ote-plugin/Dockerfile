## Stage 1: Build
FROM registry.access.redhat.com/ubi9/go-toolset:1.22 AS builder

USER root
WORKDIR /build

COPY go.mod go.sum ./
RUN go mod download

COPY . .
RUN CGO_ENABLED=0 GOOS=linux go build -o ote-plugin ./cmd/ote-plugin/

## Stage 2: Runtime
FROM registry.access.redhat.com/ubi9-minimal:latest

COPY --from=builder /build/ote-plugin /usr/bin/ote-plugin

ENTRYPOINT ["/usr/bin/ote-plugin"]
