#!/usr/bin/env bash
# TEMPLATE NOTE: Python str.format() template. All brace patterns are intentional, do not alter.
set -euo pipefail

# Feature flags. Override any of these from the bootstrap via the matching KASM_* env
# var (e.g. export KASM_ENABLE_AD_JOIN=1). Unset falls back to the default shown.
ENABLE_KASMVNC="${{KASM_ENABLE_KASMVNC:-0}}"
ENABLE_XRDP="${{KASM_ENABLE_XRDP:-1}}"
ENABLE_KDS="${{KASM_ENABLE_KDS:-1}}"
ENABLE_EPEL="${{KASM_ENABLE_EPEL:-1}}"
ENABLE_IPTABLES="${{KASM_ENABLE_IPTABLES:-1}}"
ENABLE_AD_JOIN="${{KASM_ENABLE_AD_JOIN:-0}}"

# Values provided by Kasm autoscale. When pasted directly, Kasm substitutes these
# placeholders into the script. When the script is hosted, bootstrap.sh exports them as
# KASM_* environment variables (those take precedence); the placeholder fallback is used
# only when the script is pasted directly.
KASM_UPSTREAM_AUTH_ADDRESS="${{KASM_UPSTREAM_AUTH_ADDRESS:-{upstream_auth_address}}}"
KASM_CHECKIN_JWT="${{KASM_CHECKIN_JWT:-{checkin_jwt}}}"
KASM_CONNECTION_USERNAME="${{KASM_CONNECTION_USERNAME:-{connection_username}}}"
KASM_CONNECTION_PASSWORD="${{KASM_CONNECTION_PASSWORD:-{connection_password}}}"
# The computer object name Kasm created for this server. Not set on every hypervisor
# (e.g. Proxmox, VMware may not run CloudBase-Init-equivalent provisioning), so it can
# be empty, matches Windows' -ServerName / {server_hostname} behavior exactly.
KASM_SERVER_HOSTNAME="${{KASM_SERVER_HOSTNAME:-{server_hostname}}}"
KASM_SERVER_ID="${{KASM_SERVER_ID:-{server_id}}}"

# AD join (only used when ENABLE_AD_JOIN=1)
AD_DOMAIN="${{KASM_DOMAIN:-{domain}}}"
AD_JOIN_PASSWORD="${{KASM_AD_JOIN_CREDENTIAL:-{ad_join_credential}}}"     # Kasm one-time machine-account password

# Optional: space-separated list of AD DNS servers (Domain Controller IPs) for SRV record
# resolution. Leave empty to use existing VNET/DHCP DNS configuration. Recommended for
# redundancy: "192.168.1.1 192.168.1.2" or omit to rely on preconfigured DNS.
AD_DNS_SERVER="${{KASM_AD_DNS_SERVER:-}}"   # e.g. export KASM_AD_DNS_SERVER="192.168.100.6 192.168.100.7"

# Set the machine's FQDN to <shortname>.<AD_DOMAIN> before joining. Required for the
# self-join to be allowed to write its own <AD_DOMAIN> SPNs (AD validated writes only
# permit SPNs matching dNSHostName). Without this, cloud-provider FQDNs (e.g.
# *.oraclevcn.com) cause CONSTRAINT_ATT_TYPE on servicePrincipalName during join.
SET_DOMAIN_FQDN="${{KASM_SET_DOMAIN_FQDN:-1}}"

# Logging: DEBUG < INFO < WARNING < ERROR < CRITICAL. KASM_LOG_LEVEL sets the minimum
# level that is written to the local log and forwarded to Kasm Workspaces.
LOG_LEVEL="${{KASM_LOG_LEVEL:-INFO}}"
LOG_LEVEL="$(printf '%s' "$LOG_LEVEL" | tr '[:lower:]' '[:upper:]')"

# TLS certificate verification for the log-forwarding request. Off by default, matching
# Windows' -VerifyKasmApiCert switch (also off unless explicitly passed).
VERIFY_API_CERT="${{KASM_VERIFY_API_CERT:-0}}"

_log_level_num() {{
  case "$1" in
    DEBUG)         echo 0 ;;
    INFO)          echo 1 ;;
    WARNING)       echo 2 ;;
    ERROR)         echo 3 ;;
    CRITICAL)      echo 4 ;;
    *)             echo 1 ;;
  esac
}}

_json_escape() {{
  local s="$1"
  s="${{s//\\/\\\\}}"
  s="${{s//\"/\\\"}}"
  s="${{s//$'\n'/\\n}}"
  s="${{s//$'\r'/\\r}}"
  s="${{s//$'\t'/\\t}}"
  printf '%s' "$s"
}}

# Forward one log line to Kasm Workspaces (POST
# /api/internal/desktop-service/servers/<server_id>/log-batches, bearer KASM_CHECKIN_JWT).
# Fire-and-forget: runs in the background so a slow/unreachable API never delays the
# install.
# POST $2 to $1 via curl if available, else wget (bootstrap.sh only guarantees one
# of the two is installed before rpm.sh's own "dnf install -y wget curl" runs).
# $4 is sent as a bearer token via stdin (curl) or a private temp wgetrc
# (wget) so it never appears on the command line.
# Echoes the resulting HTTP status code so the send_kasm_log and server_checkin
# retry loops behave the same regardless of which downloader is present. curl's
# error message goes to the optional file $5; wget is quiet, so it leaves none.
_http_post_status() {{
  local url="$1" body="$2" cert_opt="$3" auth_header="Authorization: Bearer $4" err_file="${{5:-/dev/null}}"
  if command -v curl >/dev/null 2>&1; then
    printf '%s\n' "$auth_header" | curl $cert_opt -sS -o /dev/null -w '%{{http_code}}' --max-time 10 \
      -X POST -H "Content-Type: application/json" -H @- -d "$body" "$url" 2>"$err_file"
    return
  fi
  local wget_cert_opt="" wget_config
  [ "$cert_opt" = "-k" ] && wget_cert_opt="--no-check-certificate"
  wget_config=$(mktemp) || return 0
  printf 'header = %s\n' "$auth_header" >"$wget_config"
  wget --config="$wget_config" $wget_cert_opt -q -O /dev/null --server-response --timeout=10 --tries=1 \
    --header="Content-Type: application/json" --post-data="$body" "$url" 2>&1 \
    | grep -oE 'HTTP/[0-9.]+ [0-9]+' | tail -1 | cut -d' ' -f2
  rm -f "$wget_config"
}}

send_kasm_log() {{
  local level="$1" message="$2"
  command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 || return 0
  [ -n "${{KASM_CHECKIN_JWT:-}}" ] && [ -n "${{KASM_UPSTREAM_AUTH_ADDRESS:-}}" ] && [ -n "${{KASM_SERVER_ID:-}}" ] || return 0

  local host msg_json body cert_opt url
  if [ -n "$KASM_SERVER_HOSTNAME" ]; then
    host="$KASM_SERVER_HOSTNAME"
  else
    host=$(hostname 2>/dev/null || echo unknown)
  fi
  if [ "$VERIFY_API_CERT" -eq 1 ]; then
    cert_opt=""
  else
    cert_opt="-k"
  fi
  local host_json level_json ingest_json entry
  host_json=$(_json_escape "$host")
  level_json=$(_json_escape "$level")
  msg_json=$(_json_escape "$message")
  ingest_json=$(_json_escape "$(date -u +%Y-%m-%dT%H:%M:%SZ)")
  entry=$(printf '{{"host":"%s","application":"startup-script","levelname":"%s","message":"%s","ingest_date":"%s"}}' \
    "$host_json" "$level_json" "$msg_json" "$ingest_json")
  body=$(printf '{{"log_message":[%s]}}' "$entry")
  url="https://$KASM_UPSTREAM_AUTH_ADDRESS/api/internal/desktop-service/servers/$KASM_SERVER_ID/log-batches"

  (
    set +e
    attempt=1
    while [ "$attempt" -le 3 ]; do
      code=$(_http_post_status "$url" "$body" "$cert_opt" "$KASM_CHECKIN_JWT")

      case "$code" in
        2??)
          exit 0
          ;;
      esac

      attempt=$((attempt + 1))
      if [ "$attempt" -le 3 ]; then
        sleep 2
      else
        printf '%s\tFailed to send log to Kasm Workspaces: HTTP %s\n' \
          "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${{code:-unknown}}" >>"$LOG_FILE" 2>/dev/null
      fi
    done
  ) &
}}

# Write a level-tagged, timestamped line locally and forward it to Kasm Workspaces.
# Messages below $LOG_LEVEL are dropped entirely (not written, not forwarded).
log() {{
  local level="$1"; shift
  local message="$*"
  local levelnum threshnum ts

  levelnum=$(_log_level_num "$level")
  threshnum=$(_log_level_num "$LOG_LEVEL")
  [ "$levelnum" -ge "$threshnum" ] || return 0

  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  if [ "$level" = "WARNING" ] || [ "$level" = "ERROR" ] || [ "$level" = "CRITICAL" ]; then
    printf '%s [%s] %s\n' "$ts" "$level" "$message" >&2
  else
    printf '%s [%s] %s\n' "$ts" "$level" "$message"
  fi

  send_kasm_log "$level" "$message"
}}

LOG_FILE="/var/log/kasm_install.log"
mkdir -p /var/log
touch "$LOG_FILE"
chmod 0600 "$LOG_FILE"
echo "===== KASM RPM INSTALL STARTED $(date) =====" >> "$LOG_FILE"
exec > >(stdbuf -oL -eL tee -a "$LOG_FILE") 2>&1

# Flags must be 0 or 1, anything else (e.g. a typo'd override) fails fast here.
validate_flag() {{
  case "$2" in
    0|1) ;;
    *) log ERROR "$1 must be 0 or 1 (got: '$2')"; exit 1 ;;
  esac
}}
validate_flag KASM_ENABLE_KASMVNC "$ENABLE_KASMVNC"
validate_flag KASM_ENABLE_XRDP "$ENABLE_XRDP"
validate_flag KASM_ENABLE_KDS "$ENABLE_KDS"
validate_flag KASM_ENABLE_EPEL "$ENABLE_EPEL"
validate_flag KASM_ENABLE_IPTABLES "$ENABLE_IPTABLES"
validate_flag KASM_ENABLE_AD_JOIN "$ENABLE_AD_JOIN"
validate_flag KASM_SET_DOMAIN_FQDN "$SET_DOMAIN_FQDN"
validate_flag KASM_VERIFY_API_CERT "$VERIFY_API_CERT"

# Detect OS, used by install_epel and install_kasmvnc
. /etc/os-release
OS_ID="$ID"
OS_MAJOR=$(echo "${{VERSION_ID:-}}" | cut -d'.' -f1)
log INFO "Detected OS: $OS_ID $OS_MAJOR"

# Wait for the package-manager lock (held during boot-time auto-patching) and
# retry transient download failures.
dnf() {{
  command dnf --setopt=lock_timeout=600 --setopt=retries=10 "$@"
}}

configure_iptables() {{
  log INFO "Adding firewall rules"

  if systemctl is-active --quiet firewalld; then
    # firewall-cmd hangs on D-Bus early in boot on Oracle Linux, so we avoid it and
    # let firewall-offline-cmd be the sole authority modifying the permanent config.
    # The daemon must be stopped first: this prevents runtime/permanent state from
    # diverging and avoids any requirement for a subsequent D-Bus-based reload. Enable
    # before stopping to keep the window without active rules as short as possible.
    # NOTE: if firewall behaviour regresses, revisit this stop -> offline -> start
    # sequence (and the enable-before-stop ordering) before changing anything else.
    systemctl enable firewalld || true
    systemctl stop firewalld || true

    if [ "$ENABLE_XRDP"    -eq 1 ]; then firewall-offline-cmd --add-port=3389/tcp || true; fi
    if [ "$ENABLE_KDS"     -eq 1 ]; then firewall-offline-cmd --add-port=4902/tcp || true; fi
    if [ "$ENABLE_KASMVNC" -eq 1 ]; then firewall-offline-cmd --add-port=5902/tcp || true; fi

    systemctl start firewalld || {{ log ERROR "firewalld failed to start; host firewall not active"; exit 1; }}
  else
    dnf install -y iptables-services
    systemctl enable iptables
    systemctl start iptables

    if [ "$ENABLE_XRDP"    -eq 1 ]; then iptables -I INPUT -p tcp --dport 3389 -j ACCEPT; fi
    if [ "$ENABLE_KDS"     -eq 1 ]; then iptables -I INPUT -p tcp --dport 4902 -j ACCEPT; fi
    if [ "$ENABLE_KASMVNC" -eq 1 ]; then iptables -I INPUT -p tcp --dport 5902 -j ACCEPT; fi

    service iptables save
  fi
}}

install_epel() {{
  log INFO "Installing EPEL for $OS_ID $OS_MAJOR"
  # dnf config-manager requires dnf-plugins-core; absent on minimal installs
  dnf install -y dnf-plugins-core
  case "$OS_ID" in
    ol)
      dnf install -y oracle-epel-release-el${{OS_MAJOR}}
      dnf config-manager --enable ol${{OS_MAJOR}}_developer_EPEL
      ;;
    rhel)
      dnf install -y "https://dl.fedoraproject.org/pub/epel/epel-release-latest-${{OS_MAJOR}}.noarch.rpm"
      # CodeReady Linux Builder is required for some EPEL package dependencies on RHEL.
      # The repo name differs between bare-metal RHEL, RHUI cloud images, and RHEL 9's 'crb' alias -
      # try each until one succeeds. 'powertools' is a CentOS-only fallback.
      ARCH=$(uname -m)
      dnf config-manager --enable "codeready-builder-for-rhel-${{OS_MAJOR}}-${{ARCH}}-rpms" 2>/dev/null \
        || dnf config-manager --enable "codeready-builder-for-rhel-${{OS_MAJOR}}-rhui-rpms" 2>/dev/null \
        || dnf config-manager --enable crb 2>/dev/null \
        || dnf config-manager --enable powertools 2>/dev/null \
        || log WARNING "Could not enable CodeReady Builder / CRB repo, some EPEL deps may not resolve"
      ;;
    *)
      log ERROR "EPEL install not supported for OS: $OS_ID"
      return 1
      ;;
  esac
}}

install_xfce() {{
  if ! dnf group info "Xfce" &>/dev/null; then
    if [ "$ENABLE_EPEL" -eq 0 ]; then
      log ERROR "Xfce group is not available in configured repos. Set ENABLE_EPEL=1 to install EPEL first."
    else
      log ERROR "Xfce group is not available even though EPEL was enabled. install_epel may have partially failed, check the log above for EPEL or CRB errors before retrying."
    fi
    return 1
  fi
  dnf groupinstall -y "Xfce"
  dnf install -y \
    supervisor \
    xfce4-terminal \
    xterm \
    xclip \
    dbus-x11 \
    xorg-x11-xauth \
    xorg-x11-server-Xorg
}}

# Optional: screenshot tooling
install_screenshot_tools() {{
  if dnf install -y gnome-screenshot; then
    log INFO "gnome-screenshot installed successfully"
  else
    log WARNING "gnome-screenshot not available; screenshot API may be limited on this system"
  fi
}}

install_kasmvnc() {{
  cd /tmp

  KASM_VNC_PATH=/usr/share/kasmvnc
  ARCH=$(uname -m)

  # RHEL and OL share binary-compatible RPMs; KasmVNC ships one Oracle build per major version
  case "$OS_ID-$OS_MAJOR" in
    ol-9|rhel-9)   KASMVNC_DISTRO="oracle_9" ;;
    ol-8|rhel-8)   KASMVNC_DISTRO="oracle_8" ;;
    *)
      log ERROR "KasmVNC: unsupported distro $OS_ID $OS_MAJOR"
      return 1
      ;;
  esac

  if [[ "$ARCH" == "x86_64" ]]; then
    BUILD_URL="https://github.com/kasmtech/KasmVNC/releases/download/v1.4.0/kasmvncserver_${{KASMVNC_DISTRO}}_1.4.0_x86_64.rpm"
  else
    BUILD_URL="https://github.com/kasmtech/KasmVNC/releases/download/v1.4.0/kasmvncserver_${{KASMVNC_DISTRO}}_1.4.0_aarch64.rpm"
  fi

  KASM_VNC_PASSWD="$KASM_CONNECTION_PASSWORD"
  KASM_VNC_USER="$KASM_CONNECTION_USERNAME"

  dnf install -y \
    gettext \
    openssl \
    libXfont2 \
    xorg-x11-fonts-Type1

  wget "$BUILD_URL" -O kasmvncserver.rpm
  dnf install -y ./kasmvncserver.rpm
  rm -f kasmvncserver.rpm

  [ ! -e $KASM_VNC_PATH/www/vnc.html ] && \
    ln -s $KASM_VNC_PATH/www/index.html $KASM_VNC_PATH/www/vnc.html

  mkdir -p $KASM_VNC_PATH/www/Downloads

  chown -R 0:0 $KASM_VNC_PATH
  chmod -R og-w $KASM_VNC_PATH
  chown -R 1000:0 $KASM_VNC_PATH/www/Downloads

  echo -e "$KASM_VNC_PASSWD\n$KASM_VNC_PASSWD\n" | \
    kasmvncpasswd -u $KASM_VNC_USER -w "/home/$KASM_VNC_USER/.kasmpasswd"

  chown -R 1000:0 "/home/$KASM_VNC_USER/.kasmpasswd"
  getent group ssl-cert >/dev/null 2>&1 && usermod -aG ssl-cert "$KASM_VNC_USER" || true

  su -l -c 'vncserver -select-de XFCE' $KASM_VNC_USER
}}

install_xrdp() {{
  # Precheck: verify xrdp is available; if not, EPEL must be enabled and working
  if ! dnf list available xrdp &>/dev/null; then
    if [ "$ENABLE_EPEL" -eq 0 ]; then
      log ERROR "xrdp is not available in configured repos. Set ENABLE_EPEL=1 to install EPEL first."
    else
      log ERROR "xrdp is not available even though EPEL was enabled. install_epel may have partially failed, check the log above for EPEL or CRB errors before retrying."
    fi
    return 1
  fi

  dnf install -y xrdp

  systemctl enable xrdp
  systemctl restart xrdp

  sleep 1

  echo "xfce4-session" > /etc/skel/.xsession
  echo "xfce4-session" > /etc/skel/.Xsession

  cat >/etc/xrdp/startwm.sh <<'EOF'
#!/bin/sh
unset DBUS_SESSION_BUS_ADDRESS
unset WAYLAND_DISPLAY
export XDG_SESSION_TYPE=x11
exec dbus-launch --exit-with-session xfce4-session
EOF

  chmod +x /etc/xrdp/startwm.sh

  sleep 1

  mkdir -p /etc/xdg/xfce4/xfconf/xfce-perchannel-xml

  bash -c 'cat >/etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-screensaver.xml <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xfce4-screensaver" version="1.0">
  <property name="lock" type="empty">
    <property name="enabled" type="bool" value="false"/>
  </property>
  <property name="blank-delay" type="int" value="0"/>
  <property name="lock-delay" type="int" value="0"/>
  <property name="idle-delay" type="int" value="0"/>
</channel>
EOF'

  bash -c 'cat >/etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-power-manager.xml <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xfce4-power-manager" version="1.0">
  <property name="xfce4-power-manager" type="empty">
    <property name="power-button-action" type="empty"/>
    <property name="show-tray-icon" type="bool" value="false"/>
    <property name="dpms-enabled" type="bool" value="false"/>
  </property>
</channel>
EOF'

  mkdir -p /etc/polkit-1/localauthority/50-local.d

  bash -c 'cat >/etc/polkit-1/localauthority/50-local.d/45-allow-colord.pkla <<EOF
[Allow Colord All Users]
Identity=unix-user:*
Action=org.freedesktop.color-manager.*
ResultActive=yes
EOF'

  sleep 1
  systemctl restart xrdp
}}

install_kds() {{

  ARCH=$(uname -m)
  case "$ARCH" in
    x86_64)          KDS_RPM_URL="https://kasmweb-build-artifacts.s3.amazonaws.com/kasm_desktop_service/kasm-desktop-service_0.0%2Bdevelop_amd64.rpm" ;;
    aarch64|arm64)   KDS_RPM_URL="https://kasmweb-build-artifacts.s3.amazonaws.com/kasm_desktop_service/kasm-desktop-service_0.0%2Bdevelop_arm64.rpm" ;;
    *)               log ERROR "Unsupported architecture: $ARCH"; exit 1 ;;
  esac

  cd /tmp
  wget "$KDS_RPM_URL" -O kasm-desktop-service.rpm

  dnf install -y ./kasm-desktop-service.rpm
  rm -f kasm-desktop-service.rpm

  sleep 2

  KASM_HOST_NAME="$KASM_UPSTREAM_AUTH_ADDRESS"
  REG_TOKEN="$KASM_CHECKIN_JWT"
  API_HOST=$(echo "$KASM_HOST_NAME" | cut -d'/' -f1 | cut -d':' -f1)
  API_PORT=443

  # Bound the check-in so an unreachable deployment cannot hang boot indefinitely.
  timeout 300 bash /opt/kasm-desktop-service/scripts/register_wizard.sh \
    --register \
    --no-gui \
    --api-host="$API_HOST" \
    --api-port="$API_PORT" \
    --token="$REG_TOKEN" \
  || {{ log ERROR "KDS registration failed or timed out against $API_HOST:$API_PORT"; exit 1; }}

  sleep 2

  systemctl enable kasm-desktop.service
  systemctl restart kasm-desktop.service || systemctl start kasm-desktop.service
}}

install_ad_dependencies() {{
  log INFO "Installing AD dependencies"
  dnf install -y \
    realmd sssd sssd-tools adcli \
    oddjob oddjob-mkhomedir \
    samba-common-tools \
    bind-utils \
    chrony
}}

set_domain_fqdn() {{
  # Make the host's FQDN <shortname>.<AD_DOMAIN> before joining. adcli derives
  # dNSHostName and the SPN set from the FQDN; AD's self-join "validated write"
  # only allows SPNs matching dNSHostName, so a cloud-provider FQDN (e.g.
  # *.oraclevcn.com) triggers CONSTRAINT_ATT_TYPE on servicePrincipalName and the
  # <AD_DOMAIN> SPNs/keytab entries are silently lost.
  [ "$SET_DOMAIN_FQDN" -eq 1 ] || return 0
  local short fqdn current
  short=$(hostname -s)
  fqdn="${{short,,}}.${{AD_DOMAIN}}"
  current=$(hostname -f 2>/dev/null || hostname)
  # If the FQDN is already within the AD domain (e.g. set automatically by DHCP/
  # cloud-init), leave it alone rather than rewriting and risking breakage.
  case "$current" in
    *".$AD_DOMAIN")
      log INFO "FQDN already within $AD_DOMAIN ($current), leaving as-is"
      return 0
      ;;
  esac
  log INFO "Setting FQDN to $fqdn for AD join (was: $current)"
  hostnamectl set-hostname "$fqdn"
  # Map the FQDN locally so hostname -f and adcli resolve it even when the forward
  # A record has not propagated yet in AD DNS.
  if ! grep -qE "\b$fqdn\b" /etc/hosts; then
    echo "127.0.1.1 $fqdn ${{short,,}}" >>/etc/hosts
  fi
}}

configure_dns_for_ad() {{
  if [ -z "$AD_DNS_SERVER" ]; then
    log INFO "AD_DNS_SERVER not set, relying on existing DNS to reach the domain"
    return
  fi
  if command -v nmcli >/dev/null 2>&1; then
    log INFO "Configuring DNS for AD via nmcli: $AD_DNS_SERVER"
    local dev nic
    dev=$(ip route show default 2>/dev/null | awk 'NR==1 {{print $5}}')
    if [ -z "$dev" ]; then
      log ERROR "Could not determine default route interface"
      exit 1
    fi
    nic=$(nmcli -t -f NAME,DEVICE connection show --active | awk -F: -v d="$dev" '$2 == d {{print $1}}' | head -1)
    if [ -z "$nic" ]; then
      log ERROR "No active NetworkManager connection found for device $dev"
      exit 1
    fi
    log INFO "Updating connection: $nic (device: $dev)"
    nmcli connection modify "$nic" ipv4.dns "$AD_DNS_SERVER" ipv4.ignore-auto-dns yes
    nmcli connection reload
    nmcli connection up "$nic" || log WARNING "nmcli connection up failed, DNS change may not be active until next reconnect"
  else
    log INFO "nmcli not available, configuring DNS via /etc/resolv.conf"
    local tmp target
    tmp=$(mktemp)
    for server in $AD_DNS_SERVER; do
      printf 'nameserver %s\n' "$server" >>"$tmp"
    done
    grep -v "^nameserver" /etc/resolv.conf >>"$tmp" || true
    if [ -L /etc/resolv.conf ]; then
      target=$(readlink -f /etc/resolv.conf)
      log INFO "/etc/resolv.conf is a symlink -> $target; writing to target to preserve link"
      cp "$tmp" "$target"
      rm -f "$tmp"
    else
      mv "$tmp" /etc/resolv.conf
    fi
  fi
}}

configure_krb5_realm() {{
  # Write a minimal krb5 default_realm ONLY when none is configured anywhere, active in
  # /etc/krb5.conf or any conf.d snippet. RHEL/OL ship it commented out, and adcli can
  # fail with "Configuration file does not specify default realm" when the realm cannot
  # be resolved from the system config. This is idempotent insurance: if the system (or a
  # previous run, an image bake, or krb5-user on Debian) already set a realm, it is left
  # untouched so a working configuration is never clobbered.
  local existing
  existing=$(grep -hE '^[[:space:]]*default_realm[[:space:]]*=' /etc/krb5.conf /etc/krb5.conf.d/*.conf 2>/dev/null | head -1 || true)
  if [ -n "$existing" ]; then
    log INFO "krb5 default_realm already configured ($existing), leaving as-is"
    return 0
  fi
  local realm
  realm=$(echo "$AD_DOMAIN" | tr '[:lower:]' '[:upper:]')
  log INFO "No krb5 default_realm found, writing: $realm"
  mkdir -p /etc/krb5.conf.d
  printf '[libdefaults]\n    default_realm = %s\n[domain_realm]\n    .%s = %s\n    %s = %s\n' \
    "$realm" "$AD_DOMAIN" "$realm" "$AD_DOMAIN" "$realm" >/etc/krb5.conf.d/kasm-ad.conf
}}

sync_time() {{
  log INFO "Syncing system clock (Kerberos requires <5 min skew)"
  systemctl enable --now chronyd
  # Wait up to ~30s for chrony to contact a source before stepping. Without this,
  # makestep can fire before any NTP sample is in and realm join later fails with
  # an opaque Kerberos clock-skew error.
  chronyc waitsync 6 0 0 5 || log WARNING "chrony did not reach a source within 30s"
  if ! chronyc makestep; then
    log WARNING "chronyc makestep failed, verify NTP port 123/UDP is reachable and clock skew is under 5 minutes before realm join"
  fi
}}

test_domain_resolution() {{
  log INFO "Testing DNS resolution for $AD_DOMAIN"
  # Pin dig to AD_DNS_SERVER when provided so the test bypasses any stale system
  # resolver state from before configure_dns_for_ad ran. Use only the first server.
  local dig_server=""
  if [ -n "$AD_DNS_SERVER" ]; then
    dig_server="@${{AD_DNS_SERVER%% *}}"
  fi
  local srv_query="_ldap._tcp.$AD_DOMAIN"
  if ! dig +short +time=5 +tries=2 $dig_server "$srv_query" SRV | grep -q '.'; then
    log ERROR "LDAP SRV records not found for $AD_DOMAIN via ${{AD_DNS_SERVER:-system resolver}}"
    log ERROR "timed out => 53 blocked/unreachable; SERVFAIL/REFUSED => wrong server/zone; NXDOMAIN => records missing"
    dig +time=5 +tries=2 $dig_server "$srv_query" SRV 2>&1 | sed 's/^/[dig] /' >&2
    exit 1
  fi
  realm discover "$AD_DOMAIN" >/dev/null || {{
    log ERROR "realm discovery failed for $AD_DOMAIN"
    exit 1
  }}
  log INFO "Domain resolution successful"
}}

join_domain() {{
  log INFO "Joining domain $AD_DOMAIN via one-time password"
  realm join --verbose --one-time-password="$AD_JOIN_PASSWORD" "$AD_DOMAIN" || {{
    log ERROR "Domain join failed"
    exit 1
  }}
  log INFO "Domain join successful"
}}

enable_homedir_creation() {{
  log INFO "Configuring sssd and home directory creation"
  if [ ! -f /etc/sssd/sssd.conf ]; then
    log ERROR "/etc/sssd/sssd.conf not found, realm join may not have completed successfully"
    exit 1
  fi
  if ! grep -q "ad_gpo_map_remote_interactive" /etc/sssd/sssd.conf; then
    sed -i '/^\[domain\//a ad_gpo_map_remote_interactive = +xrdp-sesman' /etc/sssd/sssd.conf
  fi
  chown root:root /etc/sssd/sssd.conf
  chmod 600 /etc/sssd/sssd.conf
  authselect select sssd with-mkhomedir --force || true
  systemctl enable --now oddjobd
  systemctl enable sssd
  systemctl restart sssd
}}

server_checkin() {{
  local max_attempts=5 delay=5 attempt=1 cert_opt code reason url err_file detail
  log INFO "Check-in: reporting server ready to $KASM_UPSTREAM_AUTH_ADDRESS"
  if [ -z "${{KASM_SERVER_ID:-}}" ]; then
    log ERROR "Check-in skipped: server_id is empty"
    return
  fi
  if [ "$VERIFY_API_CERT" -eq 1 ]; then
    cert_opt=""
  else
    cert_opt="-k"
  fi
  url="https://$KASM_UPSTREAM_AUTH_ADDRESS/api/internal/desktop-service/servers/$KASM_SERVER_ID/status-reports"
  err_file=$(mktemp) || err_file=/dev/null

  # Only no-response and 5xx are retried; a 4xx answer will not change on retry.
  while :; do
    code=$(_http_post_status "$url" '{{}}' "$cert_opt" "$KASM_CHECKIN_JWT" "$err_file") || true
    case "$code" in
      2??)
        log INFO "Check-in succeeded"
        break
        ;;
      401)
        log ERROR "Check-in rejected (HTTP 401): checkin_jwt is invalid or expired"
        break
        ;;
      403)
        log ERROR "Check-in rejected (HTTP 403): checkin_jwt is for a different server, or the API does not support check-in without the desktop service"
        break
        ;;
      404)
        log ERROR "Check-in rejected (HTTP 404): server $KASM_SERVER_ID not found"
        break
        ;;
      409)
        log WARNING "Check-in declined (HTTP 409): server is being destroyed"
        break
        ;;
      "" | 000)
        detail=$(head -n 1 "$err_file" 2>/dev/null) || true
        if [ -n "$detail" ]; then
          log WARNING "Check-in request error: $detail"
          reason="no response from $KASM_UPSTREAM_AUTH_ADDRESS"
        else
          reason="no response from $KASM_UPSTREAM_AUTH_ADDRESS (DNS, connection, TLS or timeout)"
        fi
        ;;
      5??)
        reason="API error (HTTP $code)"
        ;;
      *)
        log ERROR "Check-in rejected (HTTP $code)"
        break
        ;;
    esac
    if [ "$attempt" -ge "$max_attempts" ]; then
      log ERROR "Check-in failed after $max_attempts attempts: $reason; server will not be marked ready"
      break
    fi
    log WARNING "Check-in attempt $attempt/$max_attempts failed: $reason; retrying in ${{delay}}s"
    sleep "$delay"
    attempt=$((attempt + 1))
    delay=$((delay * 2))
  done
  [ "$err_file" = /dev/null ] || rm -f "$err_file"
}}

install_ad_join() {{
  if [ -z "$AD_DNS_SERVER" ]; then
    log INFO "AD_DNS_SERVER not set, relying on preconfigured DNS (VNET/DHCP) to resolve $AD_DOMAIN"
  fi
  if realm list 2>/dev/null | grep -Fiq "domain-name: $AD_DOMAIN"; then
    log INFO "Already joined to $AD_DOMAIN, skipping"
    return
  fi
  install_ad_dependencies
  set_domain_fqdn
  configure_dns_for_ad
  configure_krb5_realm
  sync_time
  test_domain_resolution
  join_domain
  enable_homedir_creation
  log INFO "AD join complete"
}}

sleep 5

dnf install -y wget curl || exit 1

# iptables-services is in base/appstream repos, so firewall setup runs before EPEL is configured
if [ "$ENABLE_IPTABLES" -eq 1 ]; then
  configure_iptables
fi

if [ "$ENABLE_EPEL" -eq 1 ]; then
  install_epel
fi

install_xfce
install_screenshot_tools || true

if [ "$ENABLE_KASMVNC" -eq 1 ]; then
  install_kasmvnc
fi

if [ "$ENABLE_XRDP" -eq 1 ]; then
  install_xrdp
fi

if [ "$ENABLE_AD_JOIN" -eq 1 ]; then
  install_ad_join
fi

if [ "$ENABLE_KDS" -eq 1 ]; then
  install_kds
fi

# Without KDS, check this server in to the Kasm Workspaces deployment directly.
# KDS handles its own check-in via register_wizard.sh when ENABLE_KDS=1.
if [ "$ENABLE_KDS" -eq 0 ]; then
  server_checkin
fi

echo "===== KASM RPM INSTALL COMPLETED $(date) ====="
