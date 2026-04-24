#!/usr/bin/env bash
# Manage virtual mailboxes and distribution-list aliases for innovatelhubltd.com.
#
# Create:   sudo ./add-mail-user.sh [-g] <localpart>
# Reset:   sudo ./add-mail-user.sh -r [-g] <localpart>
# List:    sudo ./add-mail-user.sh -L <list-localpart> -m "user1,user2,..."
#
#   -g     generate random password (create or reset only)
#   -r     reset password for an existing mailbox
#   -L     distribution list address (alias); use with -m
#   -m     comma-separated member localparts or full addresses (required with -L)
#   -h     help

set -euo pipefail

# Default domain; override on a server by writing the mail domain to:
#   /etc/mail/virtual-domain   (one line, e.g. example.com — see installation.sh)
DOMAIN="innovatelhubltd.com"
if [[ -f /etc/mail/virtual-domain ]]; then
  DOMAIN="$(tr -d '\r\n' </etc/mail/virtual-domain)"
fi
VMAIL_BASE="/var/vmail"
POSTFIX_MAP="/etc/postfix/virtual_mailbox"
POSTFIX_ALIAS="/etc/postfix/virtual_alias"
DOVECOT_USERS="/etc/dovecot/vmail-users"
VMAIL_UID="5000"
VMAIL_GID="5000"

usage() {
  cat <<EOF
Usage:
  $0 [-g] <localpart|user@${DOMAIN}>           Create a new mailbox
  $0 -r [-g] <localpart|user@${DOMAIN}>       Reset password (existing mailbox)
  $0 -L <list-localpart> -m "a,b,c"           Set distribution list (Postfix alias)

  -g  Generate a random password (create/reset only).
  -r  Reset mailbox password.
  -L  Local part for the list address (e.g. info -> info@${DOMAIN}). Requires -m.
  -m  List members: comma-separated localparts (kasum.alfy,charlie.tapawa) or full emails.

Distribution list:
  Mail to list@${DOMAIN} is delivered to each member mailbox. The list address must NOT
  already exist as a mailbox in ${POSTFIX_MAP} / ${DOVECOT_USERS}.

Examples:
  sudo $0 kasum.alfy
  sudo $0 -g kasum.alfy
  sudo $0 -r kasum.alfy
  sudo $0 -L info -m "kasum.alfy,charlie.tapawa,admin"
EOF
  exit "${1:-0}"
}

GEN_RANDOM=0
RESET_MODE=0
LIST_MODE=0
LIST_LOCAL=""
MEMBERS_RAW=""

while getopts "ghrL:m:" opt; do
  case "$opt" in
    g) GEN_RANDOM=1 ;;
    h) usage 0 ;;
    r) RESET_MODE=1 ;;
    L) LIST_MODE=1; LIST_LOCAL="$OPTARG" ;;
    m) MEMBERS_RAW="$OPTARG" ;;
    *) usage 1 ;;
  esac
done
shift $((OPTIND - 1))

if [[ "$LIST_MODE" -eq 1 ]]; then
  if [[ "$RESET_MODE" -eq 1 ]] || [[ "$GEN_RANDOM" -eq 1 ]]; then
    echo "Error: -L cannot be combined with -r or -g." >&2
    exit 1
  fi
  if [[ $# -ne 0 ]]; then
    echo "Error: extra arguments after options (use -L name -m \"...\" only)." >&2
    exit 1
  fi
  if [[ -z "${MEMBERS_RAW}" ]]; then
    echo "Error: distribution list requires -m \"member1,member2,...\"" >&2
    exit 1
  fi
else
  if [[ $# -ne 1 ]]; then
    echo "Usage: $0 [-g] [-r] <localpart>   OR   $0 -L <list> -m \"...\"" >&2
    exit 1
  fi
fi

resolve_local() {
  local RAW="$1"
  if [[ "$RAW" == *"@"* ]]; then
    LOCAL="${RAW%%@*}"
    local DOM="${RAW#*@}"
    if [[ "$DOM" != "$DOMAIN" ]]; then
      echo "Error: domain must be ${DOMAIN} (got: ${DOM})" >&2
      exit 1
    fi
  else
    LOCAL="$RAW"
  fi

  if [[ ! "$LOCAL" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "Error: local part must be letters, digits, . _ - only: ${LOCAL}" >&2
    exit 1
  fi

  EMAIL="${LOCAL}@${DOMAIN}"
  REL_PATH="${DOMAIN}/${LOCAL}/"
  MAILDIR_PATH="${VMAIL_BASE}/${DOMAIN}/${LOCAL}/Maildir"
}

if [[ "$LIST_MODE" -eq 1 ]]; then
  resolve_local "$LIST_LOCAL"
  LIST_EMAIL="$EMAIL"

  if [[ $(id -u) -ne 0 ]]; then
    echo "Error: run as root (sudo $0 ...)" >&2
    exit 1
  fi

  if grep -qF "${LIST_EMAIL} " "$POSTFIX_MAP" 2>/dev/null || grep -qF "${LIST_EMAIL}:" "$DOVECOT_USERS" 2>/dev/null; then
    echo "Error: ${LIST_EMAIL} is already a mailbox. Remove it first or pick another list name." >&2
    exit 1
  fi

  mapfile -t PARTS < <(echo "$MEMBERS_RAW" | tr ',' '\n')
  declare -a TARGETS=()
  for part in "${PARTS[@]}"; do
    part="$(echo "$part" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    [[ -z "$part" ]] && continue
    if [[ "$part" == *"@"* ]]; then
      mlocal="${part%%@*}"
      mdom="${part#*@}"
      if [[ "$mdom" != "$DOMAIN" ]]; then
        echo "Error: member must be @${DOMAIN}: ${part}" >&2
        exit 1
      fi
      memail="${part}"
    else
      memail="${part}@${DOMAIN}"
    fi
    if ! grep -qF "${memail} " "$POSTFIX_MAP" 2>/dev/null; then
      echo "Error: not a mailbox on this server (add it first): ${memail}" >&2
      exit 1
    fi
    TARGETS+=("$memail")
  done

  if [[ ${#TARGETS[@]} -eq 0 ]]; then
    echo "Error: no members parsed from -m." >&2
    exit 1
  fi

  RHS="$(IFS=,; echo "${TARGETS[*]}")"

  ensure_postfix_alias_maps() {
    local want="hash:${POSTFIX_ALIAS}"
    local cur
    cur="$(postconf -hx virtual_alias_maps 2>/dev/null || true)"
    if [[ "$cur" == *"${POSTFIX_ALIAS}"* ]]; then
      return 0
    fi
    if [[ -z "$cur" ]]; then
      postconf -e "virtual_alias_maps = ${want}"
    else
      postconf -e "virtual_alias_maps = ${cur} ${want}"
    fi
  }

  ensure_postfix_alias_maps
  touch "$POSTFIX_ALIAS"

  export UPSERT_ALIAS="$LIST_EMAIL"
  export UPSERT_RHS="$RHS"
  export ALIAS_PATH="$POSTFIX_ALIAS"
  python3 <<'PY'
import os
path = os.environ["ALIAS_PATH"]
alias = os.environ["UPSERT_ALIAS"]
rhs = os.environ["UPSERT_RHS"]
lines = []
try:
    lines = open(path, encoding="utf-8").read().splitlines()
except FileNotFoundError:
    pass
out = []
found = False
prefix = alias + " "
for line in lines:
    if line.startswith(prefix) or line.startswith(alias + "\t"):
        out.append(alias + " " + rhs)
        found = True
    else:
        out.append(line)
if not found:
    out.append(alias + " " + rhs)
open(path, "w", encoding="utf-8").write("\n".join(out) + "\n")
PY

  postmap "$POSTFIX_ALIAS"
  postfix check
  systemctl reload postfix

  echo
  echo "Distribution list: ${LIST_EMAIL} -> ${RHS}"
  echo "Postfix map: ${POSTFIX_ALIAS}"
  exit 0
fi

# --- mailbox create / reset (single user argument) ---
resolve_local "$1"

if [[ $(id -u) -ne 0 ]]; then
  echo "Error: run as root (sudo $0 ...)" >&2
  exit 1
fi

read_password() {
  if [[ "$GEN_RANDOM" -eq 1 ]]; then
    PW="$(openssl rand -base64 24)"
    echo "Generated password (save it now): ${PW}"
  else
    read -r -s -p "Password for ${EMAIL}: " PW
    echo
    read -r -s -p "Again: " PW2
    echo
    if [[ "$PW" != "$PW2" ]]; then
      echo "Error: passwords do not match." >&2
      exit 1
    fi
    if [[ ${#PW} -lt 8 ]]; then
      echo "Error: password should be at least 8 characters." >&2
      exit 1
    fi
  fi
}

replace_vmail_hash() {
  export HASH="$1"
  export MATCH_EMAIL="$EMAIL"
  export VMAIL_PATH="$DOVECOT_USERS"
  python3 <<'PY'
import os, re, sys

path = os.environ["VMAIL_PATH"]
email = os.environ["MATCH_EMAIL"]
nh = os.environ["HASH"]

lines = open(path, encoding="utf-8").read().splitlines()
out = []
found = False
pat = re.compile(r"^([^:]+):([^:]+):(.*)$")
for line in lines:
    m = pat.match(line)
    if m and m.group(1) == email:
        line = email + ":" + nh + ":" + m.group(3)
        found = True
    out.append(line)

if not found:
    sys.stderr.write("Error: no line for " + email + " in " + path + "\n")
    sys.exit(1)

open(path, "w", encoding="utf-8").write("\n".join(out) + "\n")
PY
}

if [[ "$RESET_MODE" -eq 1 ]]; then
  if ! grep -qF "${EMAIL}:" "$DOVECOT_USERS" 2>/dev/null; then
    echo "Error: ${EMAIL} not found in ${DOVECOT_USERS} (nothing to reset)." >&2
    exit 1
  fi

  read_password
  HASH="$(doveadm pw -s SHA512-CRYPT -p "$PW")"
  replace_vmail_hash "$HASH"

  chown root:dovecot "$DOVECOT_USERS"
  chmod 640 "$DOVECOT_USERS"
  systemctl restart dovecot

  if doveadm auth test "$EMAIL" "$PW" 2>/dev/null | grep -q succeeded; then
    echo "OK: Dovecot auth test passed for ${EMAIL}"
  else
    echo "Warning: auth test did not report success; check logs." >&2
  fi

  echo
  echo "Password reset for: ${EMAIL}"
  echo "Roundcube: https://mail.${DOMAIN}/roundcube/"
  exit 0
fi

# --- create ---
if grep -qF "${EMAIL} " "$POSTFIX_MAP" 2>/dev/null || grep -qF "${EMAIL}:" "$DOVECOT_USERS" 2>/dev/null; then
  echo "Error: ${EMAIL} already exists in maps." >&2
  exit 1
fi

read_password
HASH="$(doveadm pw -s SHA512-CRYPT -p "$PW")"

LINE_MAP="${EMAIL} ${REL_PATH}"
LINE_USER="${EMAIL}:${HASH}:${VMAIL_UID}:${VMAIL_GID}::${VMAIL_BASE}/${DOMAIN}/${LOCAL}::userdb_mail=maildir:${MAILDIR_PATH}"

printf '%s\n' "$LINE_MAP" >> "$POSTFIX_MAP"
printf '%s\n' "$LINE_USER" >> "$DOVECOT_USERS"

mkdir -p "${MAILDIR_PATH}/"{cur,new,tmp}
chown -R vmail:vmail "${VMAIL_BASE}/${DOMAIN}/${LOCAL}"

chown root:dovecot "$DOVECOT_USERS"
chmod 640 "$DOVECOT_USERS"

postmap "$POSTFIX_MAP"
systemctl restart dovecot postfix

if doveadm auth test "$EMAIL" "$PW" 2>/dev/null | grep -q succeeded; then
  echo "OK: Dovecot auth test passed for ${EMAIL}"
else
  echo "Warning: auth test did not report success; check logs." >&2
fi

echo
echo "Mailbox created: ${EMAIL}"
echo "Roundcube: https://mail.${DOMAIN}/roundcube/"
echo "Login with full email address and the password you set."
if [[ "$GEN_RANDOM" -eq 1 ]]; then
  echo "Password was printed above (generated mode)."
fi
