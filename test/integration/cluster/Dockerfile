# The operator of cluster.sh: one static program and nothing else.
FROM scratch
ARG TARGETARCH
COPY operator-$TARGETARCH /operator
USER 65532:65532
ENTRYPOINT ["/operator", "--grant", "fs=/var/run/secrets/kubernetes.io/serviceaccount:ro", "--grant", "env=KUBERNETES_SERVICE_HOST", "--grant", "env=KUBERNETES_SERVICE_PORT", "--grant", "env=POD_NAME", "--grant", "env=WEBHOOK_PORT", "--grant", "env=CERTIFICATE"]
