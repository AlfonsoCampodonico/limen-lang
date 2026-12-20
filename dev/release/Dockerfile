# Builds the Linux release: the limen binary and its .deb, on the oldest
# Ubuntu LTS we support, so the result runs on Ubuntu 22.04+ and Debian 12+.
# limen is built from the release's C (limen-VERSION.c.gz) with only cc.
#   dev/release/linux.sh 0.2.0     # both architectures, into dist-release/
FROM ubuntu:22.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
      gcc libc6-dev dpkg-dev binutils \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY . .
COPY dev/release/deb.sh /deb.sh
CMD ["sh", "/deb.sh"]
