#!/usr/bin/env bash
# =====================================================================
#  clone-setup.sh  -  Personalize a cloned Ubuntu/Debian lab VM
#
#  Every question shows the CURRENT value in [brackets].
#  Press Enter to keep it. Only settings you actually change are applied.
#
#  - Hostname (+ /etc/hosts)
#  - Static IP / prefix, gateway, DNS on the interface you pick
#  - Clone identity reset (new machine-id + SSH host keys)
#    -> defaults to YES on a fresh clone (new MAC detected), NO otherwise
#
#  Usage:  sudo ./clone-setup.sh
#  Tip:    Run from the VMware console, not over SSH - an IP change
#          will drop an SSH session.
# =====================================================================
set -euo pipefail

# ---------------- Defaults (edit these for your lab) -----------------
DEFAULT_PREFIX=24                 # used when the interface has no IP yet
FALLBACK_DNS="8.8.8.8,1.1.1.1"    # suggested only if no DNS is detected
# ---------------------------------------------------------------------

MARKER=/var/lib/clone-setup/identity   # remembers MACs after an identity reset

RED=$'\e[31m'; GRN=$'\e[32m'; YLW=$'\e[33m'; BLU=$'\e[36m'; DIM=$'\e[2m'; RST=$'\e[0m'
info()  { echo "${BLU}[*]${RST} $*"; }
ok()    { echo "${GRN}[+]${RST} $*"; }
warn()  { echo "${YLW}[!]${RST} $*"; }
die()   { echo "${RED}[x]${RST} $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run as root:  sudo $0"

# ------------------------------ Helpers ------------------------------
valid_ip() {
    local ip=$1 o
    [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    IFS=. read -r -a octets <<< "$ip"
    for o in "${octets[@]}"; do (( 10#$o <= 255 )) || return 1; done
}

valid_hostname() {
    [[ $1 =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]
}

ask_yes() {   # ask_yes "question" Y|N
    local ans def=${2:-Y}
    read -rp "$1 [$( [[ $def == Y ]] && echo Y/n || echo y/N )]: " ans
    ans=${ans:-$def}
    [[ ${ans^^} == Y* ]]
}

current_dns() {   # prints comma-separated IPv4 DNS servers for $1
    local d=""
    if command -v resolvectl >/dev/null 2>&1; then
        d=$(resolvectl dns "$1" 2>/dev/null | sed 's/^[^:]*:[[:space:]]*//')
        [[ -z ${d// } ]] && d=$(resolvectl dns 2>/dev/null | awk -F': ' '/Global/{print $2}')
    fi
    if [[ -z ${d// } ]] && command -v nmcli >/dev/null 2>&1; then
        d=$(nmcli -g IP4.DNS device show "$1" 2>/dev/null | tr '|' ' ')
    fi
    if [[ -z ${d// } ]]; then
        d=$(awk '/^nameserver/ && $2 !~ /^127\./ {print $2}' /etc/resolv.conf 2>/dev/null)
    fi
    echo $d | tr ' ' '\n' | grep -E '^[0-9]+(\.[0-9]+){3}$' | paste -sd, - || true
}

current_macs() {
    for n in /sys/class/net/*; do
        [[ $(basename "$n") == lo ]] && continue
        cat "$n/address" 2>/dev/null
    done | sort | paste -sd, -
}

show() {  # show "Label" old new
    if [[ "$2" == "$3" ]]; then
        printf "  %-10s: %s ${DIM}(unchanged)${RST}\n" "$1" "${2:-none}"
    else
        printf "  %-10s: %s  ->  ${GRN}%s${RST}\n" "$1" "${2:-none}" "$3"
    fi
}

# ---------------------- 1. Choose the interface ----------------------
echo
echo "========== Lab VM clone setup =========="
echo "${DIM}Press Enter at any question to keep the current value.${RST}"
echo

mapfile -t IFACES < <(ip -o link show | awk -F': ' '{print $2}' | cut -d@ -f1 | grep -vE '^(lo|docker|br-|veth|virbr)')
(( ${#IFACES[@]} > 0 )) || die "No network interfaces found."

echo "Network interfaces:"
for i in "${!IFACES[@]}"; do
    cur=$(ip -4 -o addr show dev "${IFACES[$i]}" 2>/dev/null | awk '{print $4}' | paste -sd, -)
    state=$(cat "/sys/class/net/${IFACES[$i]}/operstate" 2>/dev/null || echo "?")
    printf "  %d) %-12s %-6s %s\n" "$((i+1))" "${IFACES[$i]}" "$state" "${cur:-no IPv4}"
done

while true; do
    read -rp "Select interface [1]: " sel
    sel=${sel:-1}
    if [[ $sel =~ ^[0-9]+$ ]] && (( sel >= 1 && sel <= ${#IFACES[@]} )); then
        IFACE=${IFACES[$((sel-1))]}; break
    fi
    warn "Invalid choice."
done

# ------------------------- Read current values ------------------------
CUR_HOST=$(hostname)
CUR_CIDR=$(ip -4 -o addr show dev "$IFACE" scope global 2>/dev/null | awk '{print $4}' | head -n1)
CUR_IP=${CUR_CIDR%/*}
CUR_PREFIX=${CUR_CIDR#*/}
[[ -z $CUR_CIDR ]] && { CUR_IP=""; CUR_PREFIX=""; }
CUR_GW=$(ip -4 route show default dev "$IFACE" 2>/dev/null | awk '{print $3}' | head -n1)
CUR_DNS=$(current_dns "$IFACE")
echo

# ----------------------------- 2. Hostname ----------------------------
while true; do
    read -rp "Hostname [$CUR_HOST]: " NEW_HOST
    NEW_HOST=${NEW_HOST:-$CUR_HOST}
    valid_hostname "$NEW_HOST" && break
    warn "Use letters, numbers and hyphens only (max 63 chars, no leading/trailing hyphen)."
done

# --------------------------- 3. IP / prefix ---------------------------
NET_SKIP=false
while true; do
    read -rp "IP address (x.x.x.x or x.x.x.x/nn) [${CUR_CIDR:-none}]: " IN_IP
    if [[ -z $IN_IP ]]; then
        if [[ -z $CUR_IP ]]; then
            warn "No current IP on $IFACE - network settings will be left alone."
            NET_SKIP=true
        fi
        NEW_IP=$CUR_IP; PREFIX=$CUR_PREFIX
        break
    fi
    NEW_IP=${IN_IP%/*}
    if [[ $IN_IP == */* ]]; then PREFIX=${IN_IP#*/}; else PREFIX=${CUR_PREFIX:-$DEFAULT_PREFIX}; fi
    if valid_ip "$NEW_IP" && [[ $PREFIX =~ ^[0-9]+$ ]] && (( PREFIX >= 1 && PREFIX <= 32 )); then
        break
    fi
    warn "Invalid IP or prefix."
done

if ! $NET_SKIP; then
    # ------------------------------ 4. Gateway ------------------------
    # Suggest the current gateway, unless the IP moved to another subnet
    GW_DEFAULT=$CUR_GW
    if [[ -z $GW_DEFAULT || ${GW_DEFAULT%.*} != "${NEW_IP%.*}" ]]; then
        GW_DEFAULT="${NEW_IP%.*}.1"
    fi
    while true; do
        read -rp "Gateway [$GW_DEFAULT]: " GATEWAY
        GATEWAY=${GATEWAY:-$GW_DEFAULT}
        valid_ip "$GATEWAY" && break
        warn "Invalid gateway."
    done

    # -------------------------------- 5. DNS --------------------------
    DNS_DEFAULT=${CUR_DNS:-$FALLBACK_DNS}
    while true; do
        read -rp "DNS servers, comma or space separated [$DNS_DEFAULT]: " IN_DNS
        IN_DNS=${IN_DNS:-$DNS_DEFAULT}
        NEW_DNS=$(echo "$IN_DNS" | tr ', ' '\n\n' | grep -v '^$' | paste -sd, -)
        bad=false
        for d in ${NEW_DNS//,/ }; do valid_ip "$d" || bad=true; done
        [[ -n $NEW_DNS ]] && ! $bad && break
        warn "Invalid DNS entry."
    done
else
    GATEWAY=$CUR_GW; NEW_DNS=$CUR_DNS
fi

# ------------------------- 6. Identity reset? -------------------------
MACS=$(current_macs)
if [[ -f $MARKER && $(cat "$MARKER") == "$MACS" ]]; then
    ID_DEFAULT=N; ID_HINT="identity already reset on this VM"
else
    ID_DEFAULT=Y; ID_HINT="looks like a fresh clone"
fi
echo
if ask_yes "Reset clone identity (new machine-id + SSH host keys)? ${DIM}($ID_HINT)${RST}" "$ID_DEFAULT"; then
    DO_IDENTITY=true
else
    DO_IDENTITY=false
fi

# ---------------------------- What changed? ---------------------------
CHG_HOST=false; [[ $NEW_HOST != "$CUR_HOST" ]] && CHG_HOST=true
CHG_NET=false
if ! $NET_SKIP; then
    [[ "$NEW_IP/$PREFIX" != "$CUR_CIDR" || $GATEWAY != "$CUR_GW" || $NEW_DNS != "$CUR_DNS" ]] && CHG_NET=true
fi

if ! $CHG_HOST && ! $CHG_NET && ! $DO_IDENTITY; then
    echo; ok "Nothing changed - exiting."; exit 0
fi

# ----------------------------- 7. Confirm -----------------------------
echo
echo "---------------- Summary ($IFACE) ----------------"
show "Hostname" "$CUR_HOST" "$NEW_HOST"
if ! $NET_SKIP; then
    show "IP"      "$CUR_CIDR" "$NEW_IP/$PREFIX"
    show "Gateway" "$CUR_GW"   "$GATEWAY"
    show "DNS"     "$CUR_DNS"  "$NEW_DNS"
fi
if $DO_IDENTITY; then
    printf "  %-10s: ${GRN}%s${RST}\n" "Identity" "reset (new machine-id + SSH keys)"
else
    printf "  %-10s: ${DIM}%s${RST}\n" "Identity" "keep"
fi
echo "--------------------------------------------------"
ask_yes "Apply these changes?" Y || die "Aborted, nothing changed."

BACKUP_DIR="/root/clone-setup-backup-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP_DIR"

# ------------------------ 8. Hostname + hosts -------------------------
if $CHG_HOST; then
    cp /etc/hosts "$BACKUP_DIR/hosts"
    hostnamectl set-hostname "$NEW_HOST"
    if grep -q '^127\.0\.1\.1' /etc/hosts; then
        sed -i "s/^127\.0\.1\.1.*/127.0.1.1\t$NEW_HOST/" /etc/hosts
    else
        printf '127.0.1.1\t%s\n' "$NEW_HOST" >> /etc/hosts
    fi
    sed -i "/[[:space:]]$CUR_HOST\$/d" /etc/hosts
    [[ -d /etc/cloud/cloud.cfg.d ]] && echo "preserve_hostname: true" > /etc/cloud/cloud.cfg.d/99-preserve-hostname.cfg
    ok "Hostname set to $NEW_HOST"
fi

# ---------------------------- 9. Network ------------------------------
if $CHG_NET; then
    [[ -d /etc/cloud/cloud.cfg.d ]] && echo "network: {config: disabled}" > /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg

    NM_ACTIVE=false
    systemctl is-active --quiet NetworkManager 2>/dev/null && NM_ACTIVE=true

    if command -v netplan >/dev/null 2>&1 && [[ -d /etc/netplan ]]; then
        info "Configuring via netplan"
        cp -a /etc/netplan "$BACKUP_DIR/netplan"
        rm -f /etc/netplan/*.yaml
        RENDERER=networkd; $NM_ACTIVE && RENDERER=NetworkManager
        cat > /etc/netplan/01-lab-static.yaml <<EOF
network:
  version: 2
  renderer: $RENDERER
  ethernets:
    $IFACE:
      dhcp4: false
      addresses: [$NEW_IP/$PREFIX]
      routes:
        - to: default
          via: $GATEWAY
      nameservers:
        addresses: [${NEW_DNS//,/, }]
EOF
        chmod 600 /etc/netplan/01-lab-static.yaml
        netplan generate
        netplan apply

    elif $NM_ACTIVE && command -v nmcli >/dev/null 2>&1; then
        info "Configuring via NetworkManager"
        CON=$(nmcli -g GENERAL.CONNECTION device show "$IFACE" 2>/dev/null || true)
        if [[ -z $CON ]]; then
            CON="lab-$IFACE"
            nmcli con add type ethernet ifname "$IFACE" con-name "$CON" >/dev/null
        fi
        nmcli con mod "$CON" ipv4.method manual \
            ipv4.addresses "$NEW_IP/$PREFIX" ipv4.gateway "$GATEWAY" \
            ipv4.dns "$NEW_DNS" ipv4.ignore-auto-dns yes connection.autoconnect yes
        nmcli con up "$CON" >/dev/null

    else
        info "Configuring via /etc/network/interfaces"
        cp /etc/network/interfaces "$BACKUP_DIR/interfaces" 2>/dev/null || true
        cat > /etc/network/interfaces <<EOF
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto $IFACE
iface $IFACE inet static
    address $NEW_IP/$PREFIX
    gateway $GATEWAY
EOF
        if [[ ! -L /etc/resolv.conf ]]; then
            cp /etc/resolv.conf "$BACKUP_DIR/resolv.conf" 2>/dev/null || true
            : > /etc/resolv.conf
            for d in ${NEW_DNS//,/ }; do echo "nameserver $d" >> /etc/resolv.conf; done
        fi
        ip addr flush dev "$IFACE"
        systemctl restart networking || { ifdown "$IFACE" 2>/dev/null; ifup "$IFACE"; }
    fi
    ok "Network set: $IFACE -> $NEW_IP/$PREFIX via $GATEWAY, DNS $NEW_DNS"
fi

# ------------------------ 10. Clone identity reset --------------------
if $DO_IDENTITY; then
    info "Regenerating machine-id"
    rm -f /etc/machine-id /var/lib/dbus/machine-id
    systemd-machine-id-setup >/dev/null
    [[ -d /var/lib/dbus ]] && ln -sf /etc/machine-id /var/lib/dbus/machine-id
    ok "New machine-id: $(cat /etc/machine-id)"

    if [[ -d /etc/ssh ]]; then
        info "Regenerating SSH host keys"
        rm -f /etc/ssh/ssh_host_*
        ssh-keygen -A >/dev/null
        systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true
        ok "New SSH host keys created"
    fi

    mkdir -p "$(dirname "$MARKER")"
    current_macs > "$MARKER"
fi

# ------------------------------- Done ---------------------------------
echo
ok "All done. Backups of changed configs: $BACKUP_DIR"
$CHG_NET && ip -4 -br addr show dev "$IFACE"
echo
if $DO_IDENTITY || $CHG_HOST; then
    if ask_yes "Reboot now so everything fully takes effect?" Y; then
        reboot
    else
        warn "Remember to reboot before using this clone."
    fi
fi
