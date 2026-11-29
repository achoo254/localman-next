#!/bin/bash
# Creates the restricted `localman-deploy` user that GitHub Actions deploys with
# (run as root on the server; the public key comes on stdin):
#   bash infra/localman/setup-deploy-user.sh < localman-deploy.pub   (from a copy of infra/ on the server)
# With empty stdin (`< /dev/null`) it keeps the installed key and only
# reinstalls the sudo command. The user can only write /opt/localman/ci-incoming
# and run one root-owned command through sudo:
# /usr/local/sbin/localman-activate-incoming <release-id>.
# Admin setup: run it from a copy of infra/ taken from a checkout (an admin login), never from a
# release upload; it installs the activation command from that copy.
set -euo pipefail
USER_NAME=localman-deploy
ROOT=/opt/localman
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }

pub="$(cat)"
id "$USER_NAME" >/dev/null 2>&1 || useradd --create-home --shell /bin/bash "$USER_NAME"
home="$(getent passwd "$USER_NAME" | cut -d: -f6)"
if [ -n "$pub" ]; then
	[[ "$pub" =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+(\ .*)?$ ]] || { echo "expected one ssh-ed25519 public key on stdin" >&2; exit 2; }
	install -d -m 700 -o "$USER_NAME" -g "$USER_NAME" "$home/.ssh"
	# `restrict`: no port/agent/X11 forwarding and no pty.
	printf 'restrict %s\n' "$pub" >"$home/.ssh/authorized_keys"
	chown "$USER_NAME:$USER_NAME" "$home/.ssh/authorized_keys"
	chmod 600 "$home/.ssh/authorized_keys"
elif [ ! -s "$home/.ssh/authorized_keys" ]; then
	echo "no key installed yet; pass the public key on stdin" >&2
	exit 2
fi

install -d -m 750 -o "$USER_NAME" -g "$USER_NAME" "$ROOT/ci-incoming"
install -m 755 -o root -g root "$(dirname "$0")/activate-incoming.sh" /usr/local/sbin/localman-activate-incoming
# Checked with visudo before it goes in: a broken file in sudoers.d breaks sudo for everyone.
rules="$(mktemp)"
trap 'rm -f "$rules"' EXIT
printf '%s ALL=(root) NOPASSWD: /usr/local/sbin/localman-activate-incoming\n' "$USER_NAME" >"$rules"
visudo -cf "$rules" >/dev/null
install -m 440 -o root -g root "$rules" /etc/sudoers.d/localman-deploy
echo "setup-deploy-user: done"
