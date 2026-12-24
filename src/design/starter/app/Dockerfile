# The app as an image: one static program, with its page and SQLite in it, and
# nothing else. Build the page and the program first (README.md).
FROM scratch
ARG TARGETARCH
COPY __NAME__-$TARGETARCH /app
# The database's directory. Mount a volume on it, or it goes with the container.
COPY --chown=65532:65532 data /data
USER 65532:65532
ENV ADDRESS=0.0.0.0:8080
# What it may do: serve, read that variable, and use that directory.
ENTRYPOINT ["/app", "--grant", "listen=0.0.0.0:8080", "--grant", "env=ADDRESS", "--grant", "fs=/data"]
