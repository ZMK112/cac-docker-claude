# Standalone multi-stage Dockerfile for cac-ebpf (isolated benchmarking & opt-in testing).
# Does NOT alter the default net gateway container.
ARG GO_TAG=1.26.0-bookworm@sha256:2a0ba12e116687098780d3ce700f9ce3cb340783779646aafbabed748fa6677c
ARG RUNTIME_TAG=3.12.16-slim-bookworm@sha256:44cf1793efa7c7a476bb0f2cff81443f4a072c90c1cb127e2924933daa3e8c64

FROM golang:${GO_TAG} AS builder

WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .

ARG TARGETARCH
ARG VERSION=dev
RUN CGO_ENABLED=0 GOOS=linux GOARCH=${TARGETARCH:-$(go env GOARCH)} \
    go build -trimpath -ldflags "-s -w -X main.Version=${VERSION}" \
    -o /out/cac-ebpf ./cmd/cac-ebpf

FROM python:${RUNTIME_TAG}

RUN apt-get update && \
    apt-get install -y --no-install-recommends ca-certificates iproute2 nftables && \
    rm -rf /var/lib/apt/lists/*

COPY --from=builder /out/cac-ebpf /usr/local/bin/cac-ebpf
ENTRYPOINT ["/usr/local/bin/cac-ebpf"]
