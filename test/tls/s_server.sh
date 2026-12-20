#!/bin/sh
# An openssl s_server that asks for a client certificate signed by the kube
# CA (-Verify 1) and answers with its status page (-www), for the
# Net.presenting and kube client-certificate cases in test/run. It prints
# "ACCEPT 127.0.0.1:PORT" once it listens (test/run.py's "server").
#   sh test/tls/s_server.sh
# It needs OpenSSL 3 or later's openssl: LibreSSL's cannot listen on port
# 0, and 1.1.1's -www closes the connection without a TLS close_notify,
# which an HTTP client rightly takes for a truncated answer. Homebrew's
# openssl@3 is tried after the PATH, since GitHub's macOS runners have
# 1.1.1 first.
kube=$(cd "$(dirname "$0")/kube" && pwd)
IFS=:
for d in $PATH /opt/homebrew/opt/openssl@3/bin /usr/local/opt/openssl@3/bin; do
  [ -n "$d" ] && [ -x "$d/openssl" ] || continue
  case $("$d/openssl" version 2>/dev/null) in
    "OpenSSL "[3-9].*) exec "$d/openssl" s_server -accept 127.0.0.1:0 \
      -cert "$kube/server.pem" -key "$kube/server-key.pem" \
      -CAfile "$kube/ca.pem" -Verify 1 -www 2>&1 ;;
  esac
done
echo "s_server.sh: no OpenSSL 3 or later openssl" >&2
exit 1
