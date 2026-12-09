#!/usr/bin/env bash
# Verify configuration on actual Postfix without sending mail outside the fixture.
set -euo pipefail
cd "$(dirname "$0")/.."
docker run --rm -i -v "$PWD:/src:ro" ubuntu:24.04 bash -se <<'CONTAINER'
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y --no-install-recommends postfix bsd-mailx ca-certificates >/dev/null
mkdir -m0700 /root/first /root/again /root/refused
mkdir -p /root/mock
export PATH=/root/mock:$PATH
printf '#!/bin/sh\n[ "$1" != is-active ]\n' > /root/mock/systemctl
printf '#!/bin/sh\necho "usepam yes"\n' > /root/mock/sshd
chmod 0755 /root/mock/*
useradd -m student
uid=$(id -u student)
dest=/etc/systemd/system/user-$uid.slice.d/90-lab.conf
printf 'n\ny\nstudent\ny\nsmtp.example.invalid\n587\nn\nn\ny\n' | /src/scripts/setup-access.sh /root/first
cmp "$dest" /src/systemd/ssh-user-limits.conf
test "$(postconf -h relayhost)" = '[smtp.example.invalid]:587'
test "$(postconf -h smtp_tls_security_level)" = secure
test -s /root/first/access/postfix/main.cf
# A later run which skips mail leaves the site relay configuration untouched.
printf 'n\ny\nstudent\nn\n' | /src/scripts/setup-access.sh /root/again
test ! -e "/root/again/access/user-$uid.conf"
test "$(postconf -h relayhost)" = '[smtp.example.invalid]:587'
if printf 'n\ny\nroot\nn\n' | /src/scripts/setup-access.sh /root/refused; then exit 1; fi
test ! -e /etc/systemd/system/user-0.slice.d/90-lab.conf
CONTAINER
