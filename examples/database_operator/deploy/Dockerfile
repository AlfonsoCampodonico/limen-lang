# The operator as an image for amd64 and arm64: one static program and
# nothing else. Build the programs first (this needs `zig`), from
# examples/database_operator:
#
#   limen build --target linux-amd64 main.lmn -o deploy/operator-amd64
#   limen build --target linux-arm64 main.lmn -o deploy/operator-arm64
#   docker build -t limen-database-operator:dev deploy
FROM scratch
ARG TARGETARCH
COPY operator-$TARGETARCH /operator
USER 65532:65532
ENTRYPOINT ["/operator"]
