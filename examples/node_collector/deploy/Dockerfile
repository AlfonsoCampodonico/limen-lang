# The collector as an image for amd64 and arm64: one static program and
# nothing else. Build the programs first (this needs `zig`), from
# examples/node_collector:
#
#   limen build --target linux-amd64 main.lmn -o deploy/collector-amd64
#   limen build --target linux-arm64 main.lmn -o deploy/collector-arm64
#   docker build -t limen-node-collector:dev deploy
FROM scratch
ARG TARGETARCH
COPY collector-$TARGETARCH /collector
ENTRYPOINT ["/collector"]
