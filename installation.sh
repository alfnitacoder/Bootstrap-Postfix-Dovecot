#!/usr/bin/env bash
#
# Bootstrap Postfix + Dovecot for virtual Maildir mailboxes on Debian/Ubuntu,
# matching the layout expected by add-mail-user.sh (same paths and UID 5000).
#
# Usage:
#   sudo ./installation.sh --domain example.com [--hostname mail.example.com]
#
# Beforehand:
#   - Point MX for the domain at this server's public IP.
#   - After install, obtain TLS certs (e.g. certbot) for MAIL_HOSTNAME and
#     re-run the SSL snippet this script prints, or edit Postfix/Dovecot ssl_*.
#
# Does NOT install: Roundcube, OpenDKIM/Rspamd milters, spam filters — add those separately.
#

set -euo pipefail

MAIL_DOMAIN=""
MAIL_HOSTNAME=""
INSTALL_HELPER="auto"

die() { echo "Error: $*" >&2; exit 1; }

usage() {
  cat <<EOF
Usage: $0 --domain <mail-domain> [--hostname <smtp-fqdn>] [--no-install-helper]

  --domain       Email domain for virtual_mailbox_domains (e.g. example.com).
  --hostname     SMTP/IMAP TLS name & Postfix myhostname (default: mail.<domain>).
  --no-install-helper   Do not copy add-mail-user.sh from this directory to /usr/local/sbin.

Writes /etc/mail/virtual-domain so add-mail-user.sh picks up the domain automatically.

Example:
  sudo $0 --domain example.com --hostname mail.example.com
EOF
  exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --domain)
      MAIL_DOMAIN="${2:-}"; shift 2 ;;
    --hostname)
      MAIL_HOSTNAME="${2:-}"; shift 2 ;;
    --no-install-helper)
      INSTALL_HELPER="no"; shift ;;
    -h|--help)
      usage 0 ;;
    *)
      die "unknown option: $1 (use --help)" ;;
  esac
done

[[ -n "$MAIL_DOMAIN" ]] || die "--domain is required"

MAIL_HOSTNAME="${MAIL_HOSTNAME:-mail.${MAIL_DOMAIN}}"

if [[ $(id -u) -ne 0 ]]; then
  die "run as root (sudo $0 ...)"
fi

export DEBIAN_FRONTEND=noninteractive

echo "==> Installing packages..."
apt-get update -qq
apt-get install -y -qq \
  postfix \
  dovecot-core \
  dovecot-imapd \
  dovecot-lmtpd \
  openssl \
  ssl-cert \
  python3 \
  >/dev/null

echo "==> Mail user/group vmail (UID/GID 5000)..."
if getent passwd 5000 >/dev/null; then
  _u="$(getent passwd 5000 | cut -d: -f1)"
  [[ "$_u" == "vmail" ]] || die "UID 5000 is already used by user '$_u' (expected vmail)"
else
  groupadd -g 5000 vmail 2>/dev/null || groupadd --force -g 5000 vmail
  useradd --no-create-home -g vmail -u 5000 -d /var/vmail -s /usr/sbin/nologin vmail
fi

install -d -o vmail -g vmail -m 0755 /var/vmail

echo "==> Site domain file for add-mail-user.sh..."
install -d -m 0755 /etc/mail
echo "$MAIL_DOMAIN" >/etc/mail/virtual-domain
chmod 0644 /etc/mail/virtual-domain

echo "==> /etc/mailname..."
echo "$MAIL_DOMAIN" >/etc/mailname

echo "==> Empty Postfix virtual maps..."
touch /etc/postfix/virtual_mailbox /etc/postfix/virtual_alias
postmap /etc/postfix/virtual_mailbox
postmap /etc/postfix/virtual_alias

echo "==> Dovecot vmail passwd file..."
touch /etc/dovecot/vmail-users
chown root:dovecot /etc/dovecot/vmail-users
chmod 0640 /etc/dovecot/vmail-users

echo "==> Dovecot auth-vmail..."
cat >/etc/dovecot/conf.d/auth-vmail.conf.ext <<'AUTH'
passdb {
  driver = passwd-file
  args = /etc/dovecot/vmail-users
}

userdb {
  driver = passwd-file
  args = /etc/dovecot/vmail-users
}
AUTH

if ! grep -q 'auth-vmail.conf.ext' /etc/dovecot/conf.d/10-auth.conf 2>/dev/null; then
  echo "!include auth-vmail.conf.ext" >>/etc/dovecot/conf.d/10-auth.conf
fi

echo "==> Postfix master.cf: submission (587) and submissions (465)..."
if ! grep -q '^submission inet' /etc/postfix/master.cf 2>/dev/null; then
  python3 <<'PY'
from pathlib import Path
p = Path("/etc/postfix/master.cf")
lines = p.read_text().splitlines(True)
out = []
i = 0
markers = ("#submission inet n", "#submissions     inet")

def uncomment_submission(start_idx):
    j = start_idx
    block = []
    while j < len(lines):
        line = lines[j]
        if line.startswith("#"):
            block.append(line[1:])
        else:
            block.append(line)
        j += 1
        if "milter_macro_daemon_name=ORIGINATING" in line:
            break
    return block, j

while i < len(lines):
    line = lines[i]
    if any(line.startswith(m) for m in markers):
        blk, i = uncomment_submission(i)
        out.extend(blk)
        continue
    out.append(line)
    i += 1
p.write_text("".join(out))
PY
fi

echo "==> TLS material for Postfix & Dovecot..."
if [[ -r "/etc/letsencrypt/live/${MAIL_HOSTNAME}/fullchain.pem" ]] && [[ -r "/etc/letsencrypt/live/${MAIL_HOSTNAME}/privkey.pem" ]]; then
  CERT_CHAIN="/etc/letsencrypt/live/${MAIL_HOSTNAME}/fullchain.pem"
  CERT_KEY="/etc/letsencrypt/live/${MAIL_HOSTNAME}/privkey.pem"
  echo "Using existing Let's Encrypt cert for ${MAIL_HOSTNAME}"
elif [[ -r /etc/ssl/certs/ssl-cert-snakeoil.pem ]] && [[ -r /etc/ssl/private/ssl-cert-snakeoil.key ]]; then
  CERT_CHAIN="/etc/ssl/certs/ssl-cert-snakeoil.pem"
  CERT_KEY="/etc/ssl/private/ssl-cert-snakeoil.key"
  echo "Using snakeoil certificate (replace with Let's Encrypt for production)."
else
  die "No TLS cert found (expected Let's Encrypt under /etc/letsencrypt/live/${MAIL_HOSTNAME}/ or ssl-cert snakeoil)."
fi

cat >/etc/dovecot/conf.d/99-mail-site-tls.conf <<EOF
# Written by installation.sh — TLS for IMAPS (override 10-ssl.conf)
ssl_cert = <${CERT_CHAIN}
ssl_key = <${CERT_KEY}
EOF
chmod 0644 /etc/dovecot/conf.d/99-mail-site-tls.conf

echo "==> Postfix configuration..."
postconf -e \
  "myhostname = ${MAIL_HOSTNAME}" \
  "mydomain = ${MAIL_DOMAIN}" \
  "append_dot_mydomain = no" \
  "biff = no" \
  "broken_sasl_auth_clients = yes" \
  "compatibility_level = 3.6" \
  "inet_interfaces = all" \
  "mailbox_size_limit = 0" \
  "message_size_limit = 52428800" \
  "mydestination = \$myhostname, localhost.\$mydomain, localhost" \
  "mynetworks = 127.0.0.0/8 [::ffff:127.0.0.0]/104 [::1]/128" \
  "recipient_delimiter = +" \
  "relayhost =" \
  "smtp_tls_security_level = may" \
  "smtp_tls_CApath = /etc/ssl/certs" \
  "smtpd_banner = \$myhostname ESMTP \$mail_name" \
  "smtpd_relay_restrictions = permit_mynetworks permit_sasl_authenticated defer_unauth_destination" \
  "smtpd_sasl_path = private/auth" \
  "smtpd_sasl_security_options = noanonymous" \
  "smtpd_sasl_type = dovecot" \
  "smtpd_tls_security_level = may" \
  "smtpd_tls_cert_file = ${CERT_CHAIN}" \
  "smtpd_tls_key_file = ${CERT_KEY}" \
  "virtual_alias_maps = hash:/etc/postfix/virtual_alias" \
  "virtual_gid_maps = static:5000" \
  "virtual_mailbox_base = /var/vmail" \
  "virtual_mailbox_domains = ${MAIL_DOMAIN}" \
  "virtual_mailbox_maps = hash:/etc/postfix/virtual_mailbox" \
  "virtual_minimum_uid = 5000" \
  "virtual_transport = lmtp:unix:private/dovecot-lmtp" \
  "virtual_uid_maps = static:5000"

postfix check
systemctl enable postfix dovecot
systemctl restart dovecot
systemctl restart postfix

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ "$INSTALL_HELPER" != "no" ]] && [[ -f "${SCRIPT_DIR}/add-mail-user.sh" ]]; then
  install -m 0755 "${SCRIPT_DIR}/add-mail-user.sh" /usr/local/sbin/add-mail-user.sh
  echo "==> Installed /usr/local/sbin/add-mail-user.sh"
fi

cat <<EOF

Done.

  Mail domain:     ${MAIL_DOMAIN}
  Server hostname: ${MAIL_HOSTNAME} (Postfix myhostname)

Next steps:
  1. DNS: MX -> ${MAIL_HOSTNAME} (or this host's A/AAAA), plus SPF/DKIM as needed.
  2. TLS: If you used snakeoil, run certbot for ${MAIL_HOSTNAME}, then:
       postconf -e smtpd_tls_cert_file=/etc/letsencrypt/live/${MAIL_HOSTNAME}/fullchain.pem \\
                 smtpd_tls_key_file=/etc/letsencrypt/live/${MAIL_HOSTNAME}/privkey.pem
       Update /etc/dovecot/conf.d/99-mail-site-tls.conf ssl_cert/ssl_key similarly.
       systemctl reload postfix dovecot
  3. Firewall: allow TCP 25, 587, 465 (submission), 993 (imaps) as required.
  4. Create mailboxes:
       sudo add-mail-user.sh -g firstuser
     (Roundcube and other webmail are not installed by this script.)

EOF
