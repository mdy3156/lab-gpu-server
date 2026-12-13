#!/usr/bin/env bash
# Verify configuration on actual Postfix without sending mail outside the fixture.
set -euo pipefail
cd "$(dirname "$0")/.."
docker run --rm -i -v "$PWD:/src:ro" ubuntu:26.04 bash -se <<'CONTAINER'
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y --no-install-recommends postfix bsd-mailx ca-certificates >/dev/null
mkdir -m0700 /root/first /root/again
mkdir -p /root/mock
export PATH=/root/mock:$PATH
printf '#!/bin/sh\n[ "$1" != is-active ]\n' > /root/mock/systemctl
chmod 0755 /root/mock/systemctl
printf 'y\n' | env SMTP_HOST=smtp.example.invalid SMTP_PORT=587 /src/scripts/setup-mail.sh /root/first
test "$(postconf -h relayhost)" = '[smtp.example.invalid]:587'
test "$(postconf -h smtp_tls_security_level)" = secure
test -s /root/first/mail/postfix/main.cf
# A later run which skips mail leaves the site relay configuration untouched.
/src/scripts/setup-mail.sh /root/again
test "$(postconf -h relayhost)" = '[smtp.example.invalid]:587'
CONTAINER
