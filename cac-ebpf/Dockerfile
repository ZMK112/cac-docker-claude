# Standalone multi-stage Dockerfile for cac-ebpf (isolated benchmarking & opt-in testing).
# Does NOT alter the default net gateway container.
ARG GO_TAG=1.26.0-bookworm@sha256:2a0ba12e116687098780d3ce700f9ce3cb340783779646aafbabed748fa6677c
ARG DEBIAN_TAG=bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e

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

FROM debian:${DEBIAN_TAG}

RUN apt-get update && \
    apt-get install -y --no-install-recommends ca-certificates iproute2 nftables && \
    rm -rf /var/lib/apt/lists/*

COPY --from=builder /out/cac-ebpf /usr/local/bin/cac-ebpf
ENTRYPOINT ["/usr/local/bin/cac-ebpf"]
