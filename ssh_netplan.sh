#!/usr/bin/env bash
#
# setup-remote-access.sh - first-boot remote access setup for Ubuntu 26.04 LTS
#
#   1. Installs your SSH key for a sudo user
#   2. Disables SSH password logins and SSH root login
#   3. Sets a static IPv4 address in netplan
#
# The network change reverts by itself after 5 minutes unless you confirm it,
# so a wrong address does not lock you out.
#
# FIRST, ON YOUR OWN COMPUTER, create a key pair (skip if you have a .pem):
#     ssh-keygen -t ed25519 -f server.pem       # makes server.pem + server.pem.pub
# Copy the PUBLIC half (server.pem.pub) and this script to the server:
#     scp server.pem.pub setup-remote-access.sh you@SERVER:
#
# THEN, ON THE SERVER (anything you leave out is prompted for):
#     sudo bash setup-remote-access.sh --key server.pem.pub --ip 192.168.1.50/24
#
# FINALLY, from your computer, log in at the new address and keep the change:
#     ssh -i server.pem you@192.168.1.50
#     sudo bash setup-remote-access.sh --confirm

set -Eeuo pipefail
umask 077

SSHD_DROPIN=/etc/ssh/sshd_config.d/00-remote-access.conf
NETPLAN_DIR=/etc/netplan
NETPLAN_FILE=$NETPLAN_DIR/99-static.yaml
CLOUD_CFG=/etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
ROLLBACK_UNIT=netplan-static-rollback
ROLLBACK_MINUTES=5

KEY='' LOGIN_USER='' IFACE='' ADDRESS='' GATEWAY='' DNS='' ASSUME_YES=0 CONFIRM=0

log()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARNING:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }
trap 'printf "\033[1;31mERROR:\033[0m failed at line %s\n" "$LINENO" >&2' ERR

usage() {
  cat <<'EOF'
Usage: sudo bash setup-remote-access.sh [options]

  --key KEY        Public key file, public key text, or private .pem file
  --user USER      Login user that gets the key (default: the user running sudo)
  --iface NAME     Network interface (default: the one with the default route)
  --ip ADDR/PREFIX Static IPv4 address, e.g. 192.168.1.50/24
  --gateway ADDR   Default gateway
  --dns LIST       Comma-separated IPv4 DNS servers
  --yes            Do not ask before applying
  --confirm        Keep a static IP applied by an earlier run
EOF
}

while (($#)); do
  case $1 in
    --key|--user|--iface|--ip|--gateway|--dns)
      (($# >= 2)) || die "$1 needs a value"
      case $1 in
        --key) KEY=$2 ;;       --user) LOGIN_USER=$2 ;;
        --iface) IFACE=$2 ;;   --ip) ADDRESS=$2 ;;
        --gateway) GATEWAY=$2 ;; --dns) DNS=$2 ;;
      esac
      shift 2 ;;
    --yes) ASSUME_YES=1; shift ;;
    --confirm) CONFIRM=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
done

((EUID == 0)) || die "run this with sudo"

rollback_pending() { systemctl is-active --quiet "$ROLLBACK_UNIT.timer"; }

if ((CONFIRM)); then
  rollback_pending || die "nothing to confirm: no pending change (it may already have been reverted)"
  systemctl stop "$ROLLBACK_UNIT.timer"
  log "Static IP kept. Automatic rollback cancelled."
  exit 0
fi

if rollback_pending; then
  die "an earlier IP change is still unconfirmed. Run with --confirm, or wait for it to revert."
fi

# ask VARIABLE "question" "default" - only prompts when the option was not given
ask() {
  local -n ref=$1
  [[ -z $ref ]] || return 0
  if [[ -t 0 ]]; then
    read -rp "$2${3:+ [$3]}: " ref
  fi
  ref=${ref:-$3}
  [[ -n $ref ]] || die "missing value: $2"
}

# --- Collect and check everything before changing anything -------------------

for c in netplan ip python3 ssh-keygen systemd-run; do
  command -v "$c" >/dev/null || die "required command not found: $c"
done
python3 -c 'import yaml' 2>/dev/null || die "python3-yaml is missing: apt install python3-yaml"

ask LOGIN_USER "Login user" "${SUDO_USER:-}"
[[ $LOGIN_USER != root ]] || die "root SSH login is being disabled; choose a normal user with --user"
id "$LOGIN_USER" >/dev/null 2>&1 || die "user '$LOGIN_USER' does not exist"
[[ " $(id -nG "$LOGIN_USER") " == *" sudo "* ]] ||
  die "'$LOGIN_USER' is not in the sudo group, so you would have no admin access. Fix: usermod -aG sudo $LOGIN_USER"
HOME_DIR=$(getent passwd "$LOGIN_USER" | cut -d: -f6)
[[ -d $HOME_DIR ]] || die "home directory $HOME_DIR does not exist"
GROUP=$(id -gn "$LOGIN_USER")

ask KEY "Public key (paste it, or give a file path)" ""
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
if [[ -f $KEY ]]; then
  if grep -q 'PRIVATE KEY-----' "$KEY"; then
    install -m 600 "$KEY" "$WORK/key"
    ssh-keygen -y -f "$WORK/key" >"$WORK/pub" || die "could not read the private key in $KEY"
    warn "$KEY is a PRIVATE key. The server does not need it: keep it on your computer and delete it here."
  else
    # Windows PowerShell's ">" saves UTF-16; also tolerate a UTF-8 BOM,
    # Windows line endings and blank lines
    case $(head -c 2 "$KEY" | od -An -tx1 | tr -d ' \n') in
      fffe|feff) iconv -f UTF-16 -t UTF-8 "$KEY" >"$WORK/raw" ;;
      *) cat "$KEY" >"$WORK/raw" ;;
    esac
    tr -d '\r' <"$WORK/raw" | sed -e $'1s/^\xef\xbb\xbf//' -e '/^[[:space:]]*$/d' >"$WORK/pub"
    # Convert PuTTYgen (SSH2) and PEM public keys to the OpenSSH format
    format=''
    case $(head -n 1 "$WORK/pub") in
      '---- BEGIN SSH2 PUBLIC KEY'*) format=RFC4716 ;;
      '-----BEGIN PUBLIC KEY'*) format=PKCS8 ;;
      '-----BEGIN RSA PUBLIC KEY'*) format=PEM ;;
    esac
    if [[ -n $format ]]; then
      mv "$WORK/pub" "$WORK/raw"
      ssh-keygen -i -m "$format" -f "$WORK/raw" >"$WORK/pub" || die "could not convert the public key in $KEY"
    fi
    [[ -s $WORK/pub ]] || die "$KEY is empty"
  fi
elif [[ $KEY != *' '* ]]; then
  die "no such file on this server: $KEY (copy the .pub file here first, or paste its text)"
else
  printf '%s\n' "$KEY" >"$WORK/pub"
fi
[[ $(grep -c '' "$WORK/pub") -eq 1 ]] || die "expected exactly one public key"
grep -Eq '^(ssh-|ecdsa-|sk-)' "$WORK/pub" ||
  die "not an OpenSSH public key: it should start with ssh-ed25519, ssh-rsa, ..."
FINGERPRINT=$(ssh-keygen -lf "$WORK/pub") || die "the public key is damaged or incomplete"
PUBKEY=$(<"$WORK/pub")

ask IFACE "Network interface" "$(ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')"
SYS=/sys/class/net/$IFACE
[[ -e $SYS ]] || die "interface '$IFACE' does not exist"
[[ ! -e $SYS/wireless ]] || die "$IFACE is Wi-Fi; this script handles wired interfaces only"
[[ ! -e $SYS/master && ! -e $SYS/bridge && ! -e $SYS/bonding ]] ||
  die "$IFACE is part of a bridge or bond; configure netplan by hand"

CURRENT=$(ip -4 -o addr show dev "$IFACE" scope global | awk 'NR==1{print $4}')
CUR_GW=$(ip -4 route show default dev "$IFACE" | awk 'NR==1{for(i=1;i<NF;i++) if($i=="via") print $(i+1)}')
CUR_DNS=$(resolvectl dns "$IFACE" 2>/dev/null | sed 's/^[^:]*://' | tr ' ' '\n' |
  grep -E '^[0-9]+(\.[0-9]+){3}$' | paste -sd, - || true)

ask ADDRESS "Static IP with prefix" "$CURRENT"
ask GATEWAY "Gateway" "$CUR_GW"
ask DNS "DNS servers, comma-separated" "${CUR_DNS:-1.1.1.1,8.8.8.8}"
DNS=${DNS// /}

python3 - "$ADDRESS" "$GATEWAY" "$DNS" <<'PY' || die "network settings are not valid"
import ipaddress, sys
addr, gw, dns = sys.argv[1:]
try:
    if "/" not in addr:
        raise ValueError("the IP needs a prefix, e.g. 192.168.1.50/24")
    i = ipaddress.IPv4Interface(addr)
    g = ipaddress.IPv4Address(gw)
    for d in dns.split(","):
        ipaddress.IPv4Address(d)
    if g not in i.network:
        raise ValueError(f"gateway {g} is outside {i.network}")
    if g == i.ip:
        raise ValueError("the IP and the gateway are the same")
    if i.network.prefixlen < 31 and i.ip in (i.network.network_address, i.network.broadcast_address):
        raise ValueError(f"{i.ip} is the network or broadcast address of {i.network}")
except ValueError as e:
    sys.exit(f"  {e}")
PY

NEW_IP=${ADDRESS%/*}
if ! ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$NEW_IP" &&
   command -v ping >/dev/null && ping -c 2 -W 1 "$NEW_IP" >/dev/null 2>&1; then
  die "$NEW_IP is already in use by another machine"
fi

cat <<EOF

  Login user : $LOGIN_USER
  SSH key    : $FINGERPRINT
  SSH        : password login OFF, root login OFF
  Interface  : $IFACE (now ${CURRENT:-no address})
  Static IP  : $ADDRESS
  Gateway    : $GATEWAY
  DNS        : $DNS

EOF
if ((!ASSUME_YES)); then
  [[ -t 0 ]] || die "no terminal to ask on; add --yes to go ahead"
  read -rp "Apply these settings? [y/N] " answer
  [[ $answer == [yY]* ]] || die "cancelled, nothing was changed"
fi

BACKUP=/var/backups/remote-access-$(date +%Y%m%d-%H%M%S)
mkdir -p "$BACKUP/netplan"

# --- 1. SSH key --------------------------------------------------------------

if [[ ! -x /usr/sbin/sshd ]]; then
  log "Installing openssh-server"
  apt-get update -q
  DEBIAN_FRONTEND=noninteractive apt-get install -yq openssh-server
fi

log "Installing the SSH key for $LOGIN_USER"
AUTH=$HOME_DIR/.ssh/authorized_keys
# Run as the user, so nothing in their home is written with root's rights
runuser -u "$LOGIN_USER" -- env AUTH="$AUTH" PUBKEY="$PUBKEY" bash -euc '
  umask 077
  mkdir -p "${AUTH%/*}"
  touch "$AUTH"
  if ! grep -Fxq -- "$PUBKEY" "$AUTH"; then
    # Do not glue the key onto an existing last line without a newline
    if [ -s "$AUTH" ] && [ -n "$(tail -c1 "$AUTH")" ]; then echo >>"$AUTH"; fi
    printf "%s\n" "$PUBKEY" >>"$AUTH"
  fi
  chmod 700 "${AUTH%/*}"
  chmod 600 "$AUTH"
' || die "could not write $AUTH (is ~/.ssh owned by $LOGIN_USER:$GROUP?)"
chmod go-w "$HOME_DIR"   # sshd ignores keys if the home directory is writable by others

# --- 2. SSH hardening --------------------------------------------------------

log "Disabling SSH password login and root login"
# sshd uses the FIRST value it reads, so the 00- prefix beats 50-cloud-init.conf,
# which often contains "PasswordAuthentication yes".
mkdir -p "${SSHD_DROPIN%/*}" /run/sshd
if [[ -f $SSHD_DROPIN ]]; then cp -a "$SSHD_DROPIN" "$BACKUP/sshd-dropin.conf"; fi
cat >"$SSHD_DROPIN" <<'EOF'
# Written by setup-remote-access.sh
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
PermitRootLogin no
EOF
chmod 644 "$SSHD_DROPIN"

undo_sshd() {
  if [[ -f $BACKUP/sshd-dropin.conf ]]; then
    cp -a "$BACKUP/sshd-dropin.conf" "$SSHD_DROPIN"
  else
    rm -f "$SSHD_DROPIN"
  fi
  die "$1. The SSH settings were put back and the network was not touched."
}

/usr/sbin/sshd -t || undo_sshd "sshd rejected the configuration"
# Check the settings sshd will really use, for the login user and for root
for u in "$LOGIN_USER" root; do
  effective=$(/usr/sbin/sshd -T -C "user=$u,host=localhost,addr=127.0.0.1") ||
    undo_sshd "could not read the effective SSH settings"
  for want in "pubkeyauthentication yes" "passwordauthentication no" \
              "kbdinteractiveauthentication no" "permitrootlogin no"; do
    # -i: OpenSSH 10.4 and later print "PubkeyAuthentication", older ones lower case
    if ! grep -Fixq "$want" <<<"$effective"; then
      actual=$(grep -i "^${want%% *} " <<<"$effective" || true)
      undo_sshd "expected '$want' for $u, but sshd reports '${actual:-nothing}'"
    fi
  done
done

# Ubuntu starts sshd through ssh.socket; an idle service picks up the new
# settings when the next connection starts it.
if systemctl is-active --quiet ssh.service || systemctl is-active --quiet ssh.socket; then
  systemctl try-reload-or-restart ssh.service
else
  systemctl enable --now ssh.service
fi

# --- 3. Static IP ------------------------------------------------------------

log "Writing the netplan configuration (backup in $BACKUP)"
find "$NETPLAN_DIR" -maxdepth 1 -name '*.yaml' -exec cp -a {} "$BACKUP/netplan/" \;

HAD_CLOUD_CFG=0
if [[ -f $CLOUD_CFG ]]; then HAD_CLOUD_CFG=1; fi
cat >"$BACKUP/rollback.sh" <<EOF
#!/bin/bash
# Puts back the network configuration from before setup-remote-access.sh
rm -f $NETPLAN_DIR/*.yaml
find $BACKUP/netplan -name '*.yaml' -exec cp -a {} $NETPLAN_DIR/ \;
if [ $HAD_CLOUD_CFG = 0 ]; then rm -f $CLOUD_CFG; fi
if [ "\${1:-}" != --files-only ]; then netplan apply; fi
EOF

undo_netplan() {
  bash "$BACKUP/rollback.sh" --files-only
  die "$1. The network files were put back; the SSH changes are still in place."
}

# Netplan merges all its files, so an old entry for this interface would add its
# DHCP or addresses to ours. Remove only that entry and leave other devices alone.
python3 - "$NETPLAN_DIR" "$NETPLAN_FILE" "$IFACE" "$(<"$SYS/address")" \
  "$ADDRESS" "$GATEWAY" "$DNS" <<'PY' || undo_netplan "could not update netplan"
import fnmatch, glob, os, sys
import yaml

directory, target, iface, mac, address, gateway, dns = sys.argv[1:]
KEEP = ("match", "set-name", "renderer", "mtu", "macaddress", "wakeonlan", "optional")

def write(path, data):
    with open(path, "w") as f:
        yaml.safe_dump(data, f, sort_keys=False)
    os.chmod(path, 0o600)

def is_ours(dev_id, dev, path):
    match = dev.get("match")
    if not match:
        return dev_id == iface
    if dev.get("set-name") == iface:
        return True
    if "macaddress" in match:
        return str(match["macaddress"]).lower() == mac.lower()
    names = match.get("name")
    if names is None:
        sys.exit(f"  {path}: '{dev_id}' matches by driver only; edit it by hand first")
    for name in names if isinstance(names, list) else [names]:
        if name == iface:
            return True
        if fnmatch.fnmatch(iface, name):
            sys.exit(f"  {path}: '{dev_id}' matches {iface} with the wildcard '{name}'; edit it by hand first")
    return False

new_id, kept = None, {}
for path in sorted(glob.glob(os.path.join(directory, "*.yaml"))):
    with open(path) as f:
        data = yaml.safe_load(f) or {}
    net = data.get("network") or {}
    eths = net.get("ethernets") or {}
    ours = [k for k, v in eths.items() if is_ours(k, v or {}, path)]
    for k in ours:
        old = eths.pop(k) or {}
        new_id = new_id or k
        kept.update({x: old[x] for x in KEEP if x in old})
    if ours:
        if not eths:
            del net["ethernets"]
        write(path, data)

kept.update({
    "dhcp4": False,
    "addresses": [address],
    "routes": [{"to": "default", "via": gateway}],
    "nameservers": {"addresses": dns.split(",")},
})
write(target, {"network": {"version": 2, "ethernets": {new_id or iface: kept}}})
PY

# Stop cloud-init from writing its own network configuration again
if [[ -d ${CLOUD_CFG%/*} ]]; then
  echo 'network: {config: disabled}' >"$CLOUD_CFG"
  chmod 644 "$CLOUD_CFG"
fi

netplan generate || undo_netplan "netplan rejected the configuration"

# Both steps run under systemd, so they finish even if this SSH session drops.
systemctl reset-failed "$ROLLBACK_UNIT.service" 2>/dev/null || true
systemd-run --quiet --collect --unit="$ROLLBACK_UNIT" --on-active="${ROLLBACK_MINUTES}min" \
  /bin/bash "$BACKUP/rollback.sh" || undo_netplan "could not schedule the automatic rollback"

cat <<EOF

  The address changes to $NEW_IP in a few seconds. If you are on SSH, this
  session may freeze. Within $ROLLBACK_MINUTES minutes, from your computer:

    ssh -i server.pem $LOGIN_USER@$NEW_IP
    sudo bash $(printf '%q' "$(realpath "$0")") --confirm

  Without --confirm, the old network settings come back automatically.

EOF

systemd-run --quiet --collect --on-active=3s --timer-property=AccuracySec=100ms \
  "$(command -v netplan)" apply

sleep 12
if ip -4 -o addr show dev "$IFACE" | grep -Fq " $ADDRESS "; then
  log "$IFACE now has $ADDRESS. Test the login above, then run --confirm."
else
  warn "$IFACE does not have $ADDRESS yet. Check: networkctl status $IFACE"
fi
