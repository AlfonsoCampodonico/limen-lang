# The operator as an image: one static program and nothing else. Build the
# program first (README.md).
FROM scratch
ARG TARGETARCH
COPY __NAME__-$TARGETARCH /operator
USER 65532:65532
# What it may reach, besides the API server (deploy.yaml): its service
# account, and three variables.
ENTRYPOINT ["/operator", "--grant", "fs=/var/run/secrets/kubernetes.io/serviceaccount:ro", "--grant", "env=KUBERNETES_SERVICE_HOST", "--grant", "env=KUBERNETES_SERVICE_PORT", "--grant", "env=POD_NAME"]
