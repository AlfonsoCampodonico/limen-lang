# A Linux box for building and testing Limen: limen from the C seed, and
# the tests CI runs. Works for linux/arm64 and linux/amd64.
#   dev/linux/run.sh            # native architecture
#   dev/linux/run.sh amd64      # x86-64 (emulated on an arm64 Mac)
FROM debian:trixie
RUN apt-get update && apt-get install -y --no-install-recommends \
      gcc clang libc6-dev make libssl-dev libsqlite3-dev pkg-config openssl ca-certificates \
      python3 git curl procps tzdata \
    && rm -rf /var/lib/apt/lists/*
RUN useradd -m limen
USER limen
WORKDIR /home/limen/src
COPY --chown=limen:limen . .
RUN sh bootstrap/build.sh
CMD ["sh", "-c", "python3 test/run.py --limen _build/limen --asan --tsan && sh grammar/check-suite.sh"]
