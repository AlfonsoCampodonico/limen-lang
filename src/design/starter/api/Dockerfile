# The API as an image: one static program and nothing else. Build the program
# first (README.md).
FROM scratch
ARG TARGETARCH
COPY __NAME__-$TARGETARCH /api
USER 65532:65532
# What it may do, besides reach the database, which k8s.yaml names.
ENTRYPOINT ["/api", "--grant", "listen=0.0.0.0:8080", "--grant", "env=DATABASE_URL", "--grant", "env=LOG_LEVEL"]
