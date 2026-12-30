# The gateway as an image for amd64 and arm64: one static program, and the
# certificates that sign-in trusts an issuer's keys by. Build the programs
# first (this needs `zig`), from examples/gateway:
#
#   limen build --target linux-amd64 main.lmn -o deploy/gateway-amd64
#   limen build --target linux-arm64 main.lmn -o deploy/gateway-arm64
#   docker build -t limen-gateway deploy
FROM alpine AS certificates
RUN apk add --no-cache ca-certificates
FROM scratch
ARG TARGETARCH
COPY --from=certificates /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/
COPY gateway-$TARGETARCH /gateway
USER 65532:65532
ENTRYPOINT ["/gateway"]
