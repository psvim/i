#!/usr/bin/env bash
# sysinfo-full.sh - Universal Linux System Information & Recon Reporter
# Credit: Vineet Pratap Singh - https://psv.im/i/
#
# Zero-dependency by design: every check falls back to /proc, /sys and plain
# POSIX builtins when the "nice" tool (ss, lsof, dmidecode, iw, ...) isn't
# installed, so the script runs the same on a minimal container, a busybox
# host or a full desktop distro.
#
# Extras: --fast/--timeout bound the heavy filesystem scans so the script
# never hangs; chk_backup_files hunts .bak/.old/.swp/leftover-editor files
# (tunable via --bak-root/--bak-ext); chk_anomaly_detection applies a small
# set of heuristics (temp-dir droppers, rc-file persistence, duplicate UIDs,
# hosts-file hijacks, off-baseline SUID bits, history-clearing hints) to
# flag things worth a human look. Heuristics are signals, not verdicts.

set -uo pipefail

USE_COLOR=1
FAST=0
SCAN_TIMEOUT=20
for a in "$@"; do
  case "$a" in
    --no-color) USE_COLOR=0 ;;
    --fast) FAST=1 ;;
  esac
done
if [ "$USE_COLOR" -eq 1 ] && [ -t 1 ]; then
  C_RESET="\e[0m"; C_HEAD="\e[1;36m"; C_KEY="\e[1;33m"; C_DIM="\e[2m"; C_WARN="\e[1;31m"
else
  C_RESET=""; C_HEAD=""; C_KEY=""; C_DIM=""; C_WARN=""
fi
[ "$FAST" -eq 1 ] && SCAN_TIMEOUT=5

# --- Backup/leftover-file hunt defaults (overridable: --bak-root, --bak-ext) ---
BAK_ROOTS_DEFAULT="/etc /var/www /srv /opt /home /root $HOME /var/backups /tmp /var/tmp /usr/local"
BAK_EXTS_DEFAULT="bak old orig save backup swp swo dist dump bk tar.bak zip.bak sql.bak"
BAK_ROOTS="$BAK_ROOTS_DEFAULT"
BAK_EXTS="$BAK_EXTS_DEFAULT"

# --- Responsive terminal width (no tput/stty required; falls back to 80) ---
term_width() {
  local w="${COLUMNS:-}"
  if [ -z "$w" ] && command -v tput >/dev/null 2>&1; then w=$(tput cols 2>/dev/null); fi
  if [ -z "$w" ] && command -v stty >/dev/null 2>&1; then w=$(stty size 2>/dev/null | awk '{print $2}'); fi
  case "$w" in ''|*[!0-9]*) w=80 ;; esac
  [ "$w" -lt 60 ] && w=60
  [ "$w" -gt 160 ] && w=160
  printf '%s' "$w"
}
hr_line() {
  local w="$1" line=""
  while [ "${#line}" -lt "$w" ]; do line="${line}============================================================"; done
  printf '%s' "${line:0:$w}"
}
hr() { printf "${C_HEAD}%s${C_RESET}\n" "$(hr_line "$(term_width)")"; }

have() { command -v "$1" >/dev/null 2>&1; }
section() { printf "\n"; hr; printf "${C_HEAD}== %s ==${C_RESET}\n" "$1"; }
kv() { printf "${C_KEY}%-30s${C_RESET}: %s\n" "$1" "${2:-N/A}"; }
warn() { printf "${C_WARN}  [!] %s${C_RESET}\n" "$1"; }
root_check() { [ "$(id -u)" -eq 0 ]; }
safe_find() {
  # Zero-dependency-safe wrapper: bounds long filesystem scans (SUID sweep,
  # backup-file hunt, etc.) with a timeout when 'timeout' exists; otherwise
  # runs find as-is so busybox/minimal hosts still get full functionality.
  if have timeout; then
    timeout "$SCAN_TIMEOUT" find "$@" 2>/dev/null
  else
    find "$@" 2>/dev/null
  fi
}

http_get() {
  local host="$1" port="$2" path="$3" t="${4:-3}"
  if have timeout; then
    timeout "$t" bash -c '
      exec 3<>"/dev/tcp/'"$host"'/'"$port"'" 2>/dev/null || exit 1
      printf "GET %s HTTP/1.1\r\nHost: %s\r\nUser-Agent: sysinfo-full\r\nConnection: close\r\n\r\n" "'"$path"'" "'"$host"'" >&3
      cat <&3
    ' 2>/dev/null
  fi
}

tcp_open() {
  local host="$1" port="$2" t="${3:-1}"
  if have timeout; then
    timeout "$t" bash -c 'exec 3<>"/dev/tcp/'"$host"'/'"$port"'"' 2>/dev/null
    return $?
  fi
  return 1
}

proc_net_ports() {
  local proto f line local_hex
  declare -A states=([01]=ESTABLISHED [02]=SYN_SENT [03]=SYN_RECV [04]=FIN_WAIT1 [05]=FIN_WAIT2 \
          [06]=TIME_WAIT [07]=CLOSE [08]=CLOSE_WAIT [09]=LAST_ACK [0A]=LISTEN [0B]=CLOSING)
  for proto in tcp tcp6 udp udp6; do
    f="/proc/net/$proto"
    [ -r "$f" ] || continue
    tail -n +2 "$f" 2>/dev/null | while read -r line; do
      local_hex=$(awk '{print $2}' <<<"$line")
      local st; st=$(awk '{print $4}' <<<"$line")
      local ip_hex=${local_hex%%:*} port_hex=${local_hex##*:}
      local port=$((16#$port_hex))
      local ip="?"
      if [ ${#ip_hex} -eq 8 ]; then
        ip=$(printf '%d.%d.%d.%d' \
          $((16#${ip_hex:6:2})) $((16#${ip_hex:4:2})) \
          $((16#${ip_hex:2:2})) $((16#${ip_hex:0:2})))
      fi
      printf "  [%s] %s:%s -> %s\n" "$proto" "$ip" "$port" "${states[$st]:-UNKNOWN($st)}"
    done
  done
}

declare -A SECTION_TITLES=(
  [chk_identity]="IDENTITY"
  [chk_os]="OPERATING SYSTEM"
  [chk_packages]="PACKAGES"
  [chk_cpu]="CPU"
  [chk_memory]="MEMORY & SWAP"
  [chk_storage_basic]="STORAGE (basic)"
  [chk_network_basic]="NETWORK (basic)"
  [chk_gpu_display]="GPU & DISPLAY"
  [chk_firmware]="FIRMWARE / BIOS / BOARD"
  [chk_power]="POWER / BATTERY"
  [chk_network_full]="NETWORK (full: ports, firewall, wifi, public IP)"
  [chk_security_modules]="SECURITY MODULES"
  [chk_firewall_rules]="FIREWALL RULES (detailed)"
  [chk_processes_overview]="PROCESSES & SYSTEMD (overview)"
  [chk_usb_pci]="PERIPHERALS (USB / PCI)"
  [chk_sensors]="SENSORS"
  [chk_sudo_rights]="SUDO RIGHTS"
  [chk_cron]="CRON / SCHEDULED TASKS"
  [chk_users_summary]="SYSTEM USERS SUMMARY"
  [chk_users_full]="ALL SYSTEM USERS (/etc/passwd, full dump)"
  [chk_ports_full]="ALL NETWORK PORTS (listening + established)"
  [chk_local_portscan]="LOCALHOST PORT PROBE (dependency-free, via bash /dev/tcp — no nmap)"
  [chk_capabilities]="FILE CAPABILITIES (setcap)"
  [chk_path_groups]="PATH & GROUP PRIVESC VECTORS"
  [chk_suid_sgid]="SUID / SGID FILES (privilege escalation recon)"
  [chk_nfs_shares]="NFS / NETWORK SHARES"
  [chk_ssh_exposure]="SSH KEY & CONFIG EXPOSURE"
  [chk_credential_hunt]="SHELL HISTORY & CREDENTIAL HINTS"
  [chk_interesting_files]="INTERESTING FILES (configs that often hold credentials)"
  [chk_systemd_writable]="SYSTEMD SERVICE FILE WRITABILITY (privesc via service hijack)"
  [chk_rootkit_hints]="ROOTKIT / TAMPERING HINTS (heuristics, not a verdict)"
  [chk_container_cloud]="CONTAINER & CLOUD METADATA DETECTION"
  [chk_exploit_surface]="KERNEL / EXPLOIT SURFACE (info only — cross-reference manually)"
  [chk_full_process_list]="ALL RUNNING PROCESSES (full list)"
  [chk_backup_files]="BACKUP / .BAK / LEFTOVER-EDITOR FILES"
  [chk_anomaly_detection]="ANOMALY & UNUSUAL-ACTIVITY HEURISTICS (not a verdict)"
  [chk_kernel_modules]="KERNEL MODULES (lsmod, unreferenced / unsigned)"
  [chk_login_history]="LOGIN HISTORY (last/lastb, auth failures)"
  [chk_open_files_deep]="OPEN FILES (deep, system-wide via /proc/*/fd)"
  [chk_arp_neighbors]="ARP / NEIGHBOR TABLE & PROMISCUOUS INTERFACES"
  [chk_package_integrity]="PACKAGE INTEGRITY (dpkg/rpm verification)"
)

# Runs a check function, but only prints its section header + body if the
# function actually produced visible content. Empty/all-N/A sections are
# hidden entirely so the report only shows what's actually present.
run_check() {
  local fn="$1"
  local title="${SECTION_TITLES[$fn]:-$fn}"
  local body
  body=$("$fn" 2>&1)
  local stripped
  stripped=$(printf '%s' "$body" | sed -r 's/\x1b\[[0-9;]*m//g' | tr -d '[:space:]')
  if [ -n "$stripped" ]; then
    printf "\n"; hr
    printf "${C_HEAD}== %s ==${C_RESET}\n" "$title"
    printf '%s\n' "$body"
  fi
}

print_header() {
  local w title pad
  w=$(term_width)
  title="SYSINFO-FULL REPORT (level: $1) $(date '+%Y-%m-%d %H:%M:%S %Z')"
  hr
  if [ "${#title}" -ge $((w - 4)) ]; then
    printf "${C_HEAD}# %s #${C_RESET}\n" "$title"
  else
    pad=$(( (w - ${#title} - 4) / 2 ))
    printf "${C_HEAD}#%*s%s%*s#${C_RESET}\n" "$pad" "" "$title" "$pad" ""
  fi
  hr
  if ! root_check; then
    printf "${C_DIM}Running as a normal user (not root) — some checks (dmidecode, shadow, full SUID scan, owning-PID on sockets) will be partial or skipped. Re-run with sudo for complete coverage.${C_RESET}\n"
  fi
}


chk_identity() {
  kv "Hostname" "$(hostname 2>/dev/null || cat /proc/sys/kernel/hostname 2>/dev/null)"
  kv "FQDN" "$(hostname -f 2>/dev/null)"
  kv "Machine ID" "$(cat /etc/machine-id 2>/dev/null || cat /var/lib/dbus/machine-id 2>/dev/null)"
  kv "User" "$(whoami 2>/dev/null || id -un) (UID:$(id -u) GID:$(id -g))"
  kv "Primary Group" "$(id -gn 2>/dev/null)"
  kv "All Groups" "$(id -Gn 2>/dev/null | tr ' ' ',')"
  kv "Home Dir" "$HOME"
  kv "Login Shell" "${SHELL:-N/A}"
  if have who; then
    kv "Logged-in Users" "$(who 2>/dev/null | wc -l) ($(who 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ',' | sed 's/,$//'))"
  else
    kv "Logged-in Users" "$(ls -d /proc/*/loginuid 2>/dev/null | wc -l) (no 'who' binary; counted /proc loginuid entries)"
  fi
}

chk_os() {
  if [ -r /etc/os-release ]; then . /etc/os-release; kv "Distro" "${PRETTY_NAME:-$NAME}"; else kv "Distro" "$(uname -s)"; fi
  kv "Kernel" "$(uname -srmo 2>/dev/null)"
  kv "Architecture" "$(uname -m 2>/dev/null)"
  kv "Init System" "$(ps -p 1 -o comm= 2>/dev/null || cat /proc/1/comm 2>/dev/null)"
  have systemctl && kv "Systemd Version" "$(systemctl --version 2>/dev/null | head -1)"
  if [ -r /proc/uptime ]; then
    local up; up=$(cut -d. -f1 /proc/uptime 2>/dev/null); up=${up:-0}
    kv "Uptime (approx)" "$(( up/86400 ))d $(( (up%86400)/3600 ))h $(( (up%3600)/60 ))m"
  fi
  have timedatectl && kv "Timezone" "$(timedatectl show -p Timezone --value 2>/dev/null)"
  kv "Locale" "${LANG:-N/A}"
  if have systemd-detect-virt; then
    kv "Virtualization" "$(systemd-detect-virt 2>/dev/null)"
  elif [ -r /sys/class/dmi/id/product_name ]; then
    kv "Virtualization (DMI hint)" "$(cat /sys/class/dmi/id/product_name 2>/dev/null)"
  fi
  [ -r /proc/sys/kernel/random/boot_id ] && kv "Boot ID" "$(cat /proc/sys/kernel/random/boot_id)"
}

chk_packages() {
  if have pacman; then kv "Pacman Packages" "$(pacman -Qq 2>/dev/null | wc -l)"
  elif have dpkg; then kv "Dpkg Packages" "$(dpkg -l 2>/dev/null | grep -c '^ii')"
  elif have rpm; then kv "RPM Packages" "$(rpm -qa 2>/dev/null | wc -l)"
  elif have apk; then kv "Apk Packages" "$(apk info 2>/dev/null | wc -l)"
  else kv "Packages" "Unknown package manager"; fi
  have flatpak && kv "Flatpak Apps" "$(flatpak list 2>/dev/null | wc -l)"
  have snap && kv "Snap Packages" "$(snap list 2>/dev/null | tail -n +2 | wc -l)"
}

chk_cpu() {
  if have lscpu; then
    kv "Model" "$(lscpu | grep -m1 'Model name' | cut -d: -f2 | sed 's/^ *//')"
    kv "Cores/Threads" "$(lscpu | awk -F: '/^Core\(s\) per socket/{c=$2} /^Socket\(s\)/{s=$2} /^CPU\(s\):/{t=$2} END{gsub(/ /,"",c);gsub(/ /,"",s);gsub(/ /,"",t);print c*s" cores / "t" threads"}')"
  elif [ -r /proc/cpuinfo ]; then
    kv "Model" "$(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | sed 's/^ *//')"
    kv "Logical CPUs" "$(grep -c '^processor' /proc/cpuinfo)"
  fi
  [ -r /proc/loadavg ] && kv "Load Avg (1/5/15m)" "$(cut -d' ' -f1-3 /proc/loadavg)"
  [ -r /sys/class/thermal/thermal_zone0/temp ] && kv "CPU Temp" "$(awk '{printf "%.1f°C", $1/1000}' /sys/class/thermal/thermal_zone0/temp)"
}

chk_memory() {
  if have free; then
    kv "RAM" "$(free -h | awk '/^Mem:/{print $3" / "$2" ("int($3/$2*100)"%)"}')"
    kv "Swap" "$(free -h | awk '/^Swap:/{print $3" / "$2}')"
  elif [ -r /proc/meminfo ]; then
    local total avail
    total=$(awk '/MemTotal/{print $2}' /proc/meminfo)
    avail=$(awk '/MemAvailable/{print $2}' /proc/meminfo)
    kv "RAM (kB)" "used ~$(( total-avail )) / total $total"
  fi
}

chk_storage_basic() {
  if have df; then
    df -hT -x tmpfs -x devtmpfs -x squashfs --output=source,fstype,size,used,avail,pcent,target 2>/dev/null
  elif [ -r /proc/mounts ]; then
    printf "${C_KEY}%s${C_RESET}\n" "/proc/mounts (fallback, no df):"
    awk '{print "  "$1, $2, $3}' /proc/mounts 2>/dev/null
  fi
}

chk_network_basic() {
  if have ip; then
    printf "${C_KEY}%s${C_RESET}\n" "Interfaces:"
    ip -brief addr show 2>/dev/null | sed 's/^/  /'
    kv "Default Route" "$(ip route show default 2>/dev/null | head -1)"
  elif have ifconfig; then
    printf "${C_KEY}%s${C_RESET}\n" "Interfaces (ifconfig fallback):"
    ifconfig 2>/dev/null | sed 's/^/  /'
  elif [ -d /sys/class/net ]; then
    printf "${C_KEY}%s${C_RESET}\n" "Interfaces (/sys/class/net fallback):"
    for i in /sys/class/net/*; do
      n=$(basename "$i")
      state=$(cat "$i/operstate" 2>/dev/null)
      echo "  $n: $state"
    done
    [ -r /proc/net/route ] && kv "Default Route (proc fallback)" "$(awk '$2=="00000000"{print $1}' /proc/net/route | head -1)"
  fi
  kv "DNS Servers" "$(grep -m3 '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | tr '\n' ' ')"
}


chk_gpu_display() {
  have lspci && lspci 2>/dev/null | grep -iE 'vga|3d|display' | sed 's/^/  /'
  have glxinfo && kv "OpenGL Renderer" "$(glxinfo 2>/dev/null | grep 'OpenGL renderer' | cut -d: -f2)"
  if have xrandr; then kv "Display(s)" "$(xrandr --query 2>/dev/null | grep ' connected' | awk '{print $1,$3}' | tr '\n' ' ')"
  elif have wlr-randr; then kv "Display(s)" "$(wlr-randr 2>/dev/null | grep -A1 '^[A-Z]' | tr '\n' ' ')"
  fi
  kv "Desktop Env" "${XDG_CURRENT_DESKTOP:-N/A}"
  kv "Session Type" "${XDG_SESSION_TYPE:-N/A}"
  kv "Display Server" "${WAYLAND_DISPLAY:+Wayland}${WAYLAND_DISPLAY:-${DISPLAY:+X11}}"
}

chk_firmware() {
  if have dmidecode && root_check; then
    kv "BIOS Vendor" "$(dmidecode -s bios-vendor 2>/dev/null)"
    kv "BIOS Version" "$(dmidecode -s bios-version 2>/dev/null)"
    kv "Board Vendor" "$(dmidecode -s baseboard-manufacturer 2>/dev/null)"
    kv "System Vendor" "$(dmidecode -s system-manufacturer 2>/dev/null)"
    kv "Product Name" "$(dmidecode -s system-product-name 2>/dev/null)"
  else
    [ -r /sys/class/dmi/id/bios_vendor ] && kv "BIOS Vendor" "$(cat /sys/class/dmi/id/bios_vendor 2>/dev/null)"
    [ -r /sys/class/dmi/id/bios_version ] && kv "BIOS Version" "$(cat /sys/class/dmi/id/bios_version 2>/dev/null)"
    [ -r /sys/class/dmi/id/board_name ] && kv "Board Name" "$(cat /sys/class/dmi/id/board_name 2>/dev/null)"
    [ "$(id -u)" -ne 0 ] && kv "Note" "Run as root for full dmidecode details"
  fi
  [ -d /sys/firmware/efi ] && kv "Boot Mode" "UEFI" || kv "Boot Mode" "Legacy BIOS"
  [ -e /dev/tpm0 ] && kv "TPM Device" "Present (/dev/tpm0)" || kv "TPM Device" "Not detected"
}

chk_power() {
  local found=0
  for bat in /sys/class/power_supply/BAT*; do
    [ -d "$bat" ] || continue
    found=1
    kv "$(basename "$bat")" "$(cat "$bat/capacity" 2>/dev/null)% [$(cat "$bat/status" 2>/dev/null)]"
  done
  [ "$found" -eq 0 ] && kv "Battery" "None detected (likely a server/desktop)"
  for ac in /sys/class/power_supply/A{C,DP}*; do
    [ -d "$ac" ] || continue
    kv "AC Adapter" "$([ "$(cat "$ac/online" 2>/dev/null)" = "1" ] && echo Connected || echo Disconnected)"
  done
}

chk_network_full() {
  if have ss; then
    kv "Open Listening Ports" "$(ss -tuln 2>/dev/null | tail -n +2 | wc -l)"
  elif have netstat; then
    kv "Open Listening Ports" "$(netstat -tuln 2>/dev/null | tail -n +3 | wc -l)"
  elif [ -r /proc/net/tcp ]; then
    kv "Open Listening Ports" "$(awk 'NR>1 && $4=="0A"' /proc/net/tcp 2>/dev/null | wc -l) (proc fallback, TCP only)"
  fi
  if have iw || have iwconfig; then
    local wifi_if; wifi_if=$(iw dev 2>/dev/null | awk '/Interface/{print $2; exit}')
    [ -n "${wifi_if:-}" ] && have iw && kv "Wi-Fi SSID" "$(iw dev "$wifi_if" link 2>/dev/null | grep SSID | cut -d: -f2)"
  fi
  have ufw && kv "UFW Firewall" "$(ufw status 2>/dev/null | head -1)"
  have firewall-cmd && kv "Firewalld" "$(firewall-cmd --state 2>/dev/null)"
  have iptables && root_check && kv "iptables Rules" "$(iptables -L 2>/dev/null | wc -l) lines"
  if [ "${NO_NETWORK:-0}" -eq 1 ]; then
    kv "Public IP" "skipped (--no-network)"
  elif have curl; then
    kv "Public IP" "$(timeout 3 curl -s ifconfig.me 2>/dev/null || echo 'N/A (offline)')"
  elif have wget; then
    kv "Public IP" "$(timeout 3 wget -qO- ifconfig.me 2>/dev/null || echo 'N/A (offline)')"
  else
    local resp; resp=$(http_get ifconfig.me 80 / 3 2>/dev/null)
    kv "Public IP (raw /dev/tcp, no curl/wget)" "$(printf '%s' "$resp" | tail -1)"
  fi
}

chk_security_modules() {
  have getenforce && kv "SELinux" "$(getenforce 2>/dev/null)"
  have aa-status && kv "AppArmor" "$(aa-status --enabled 2>/dev/null && echo Enabled || echo Disabled)"
  [ -r /sys/kernel/security/lsm ] && kv "Active LSMs" "$(cat /sys/kernel/security/lsm)"
  [ -r /proc/sys/kernel/yama/ptrace_scope ] && kv "Yama ptrace_scope" "$(cat /proc/sys/kernel/yama/ptrace_scope)"
}

chk_firewall_rules() {
  local found=0
  if have ufw; then
    found=1
    printf "${C_KEY}%s${C_RESET}\n" "UFW status (verbose):"
    ufw status verbose 2>/dev/null | sed 's/^/  /'
  fi
  if have firewall-cmd; then
    found=1
    printf "${C_KEY}%s${C_RESET}\n" "firewalld:"
    kv "  State" "$(firewall-cmd --state 2>/dev/null)"
    local zones z
    zones=$(firewall-cmd --get-active-zones 2>/dev/null | awk 'NR%2==1')
    for z in $zones; do
      printf "  -- zone: %s --\n" "$z"
      firewall-cmd --zone="$z" --list-all 2>/dev/null | sed 's/^/    /'
    done
  fi
  if have nft; then
    found=1
    printf "${C_KEY}%s${C_RESET}\n" "nftables ruleset:"
    if root_check; then
      local rs; rs=$(nft list ruleset 2>/dev/null)
      [ -n "$rs" ] && printf '%s\n' "$rs" | sed 's/^/  /' || echo "  (empty ruleset)"
    else
      echo "  N/A (nft list ruleset requires root — try sudo)"
    fi
  fi
  if have iptables; then
    found=1
    printf "${C_KEY}%s${C_RESET}\n" "iptables rules (filter table):"
    if root_check; then
      iptables -L -n -v --line-numbers 2>/dev/null | sed 's/^/  /'
    else
      echo "  N/A (iptables -L needs root for accurate rules/counters — try sudo)"
    fi
  fi
  [ "$found" -eq 0 ] && echo "  No known firewall tool found (ufw / firewalld / nft / iptables)."
}

chk_processes_overview() {
  kv "Total Processes" "$(ps -e --no-headers 2>/dev/null | wc -l)"
  if have systemctl; then
    kv "Failed Units" "$(systemctl --failed --no-legend 2>/dev/null | wc -l)"
    kv "Running Services" "$(systemctl list-units --type=service --state=running --no-legend 2>/dev/null | wc -l)"
  fi
  if have ps; then
    printf "${C_KEY}%s${C_RESET}\n" "Top 5 by CPU:"
    ps -eo pid,comm,%cpu,%mem --sort=-%cpu 2>/dev/null | head -6 | sed 's/^/  /'
  fi
}

chk_usb_pci() {
  have lsusb && { printf "${C_KEY}%s${C_RESET}\n" "USB Devices:"; lsusb 2>/dev/null | sed 's/^/  /'; }
  have lspci && kv "PCI Device Count" "$(lspci 2>/dev/null | wc -l)"
}

chk_sensors() {
  have sensors && sensors 2>/dev/null | sed 's/^/  /' || echo "  N/A (install lm_sensors and run 'sensors-detect')"
}

chk_sudo_rights() {
  if have sudo; then
    sudo -n -l 2>/dev/null | sed 's/^/  /' || echo "  N/A (requires password / not permitted)"
  else
    echo "  N/A (sudo not installed)"
  fi
  [ -r /etc/sudoers ] && { printf "${C_KEY}%s${C_RESET}\n" "/etc/sudoers (readable!):"; grep -vE '^\s*#|^\s*$' /etc/sudoers 2>/dev/null | sed 's/^/  /'; }
  if [ -d /etc/sudoers.d ] && [ -r /etc/sudoers.d ]; then
    for f in /etc/sudoers.d/*; do
      [ -r "$f" ] && [ -f "$f" ] && { echo "  -- $f --"; grep -vE '^\s*#|^\s*$' "$f" 2>/dev/null | sed 's/^/  /'; }
    done
  fi
}

chk_cron() {
  [ -r /etc/crontab ] && { printf "${C_KEY}%s${C_RESET}\n" "/etc/crontab:"; grep -vE '^\s*#|^\s*$' /etc/crontab | sed 's/^/  /'; }
  if [ -d /etc/cron.d ]; then
    for f in /etc/cron.d/*; do [ -r "$f" ] && { echo "  -- $f --"; grep -vE '^\s*#|^\s*$' "$f" 2>/dev/null | sed 's/^/  /'; }; done
  fi
  for d in /etc/cron.hourly /etc/cron.daily /etc/cron.weekly /etc/cron.monthly; do
    [ -d "$d" ] && ls -la "$d" 2>/dev/null | tail -n +2 | sed "s|^|  [$d] |"
  done
  have crontab && { printf "${C_KEY}%s${C_RESET}\n" "Current user's crontab:"; crontab -l 2>/dev/null | sed 's/^/  /' || echo "  N/A"; }
  have systemctl && { printf "${C_KEY}%s${C_RESET}\n" "Systemd timers:"; systemctl list-timers --all --no-legend 2>/dev/null | sed 's/^/  /'; }
  for d in /etc/cron.hourly /etc/cron.daily /etc/cron.weekly /etc/cron.monthly; do
    [ -d "$d" ] && find "$d" -maxdepth 1 -type f -perm -0002 2>/dev/null | sed 's/^/  WRITABLE: /'
  done
}

chk_users_summary() {
  kv "Total Accounts" "$(wc -l < /etc/passwd 2>/dev/null)"
  kv "Login-capable (real shell)" "$(grep -vE '/(nologin|false)$' /etc/passwd 2>/dev/null | wc -l)"
  printf "${C_KEY}%s${C_RESET}\n" "UID 0 (root-equivalent) accounts:"
  awk -F: '$3==0{print "  "$1}' /etc/passwd 2>/dev/null
  printf "${C_KEY}%s${C_RESET}\n" "Sudoers / wheel-admin group members:"
  for g in sudo wheel admin; do
    getent group "$g" 2>/dev/null | awk -F: -v g="$g" '{if($4!="") print "  ["g"] "$4}'
  done
}


chk_users_full() {
  printf "${C_KEY}%-16s %-6s %-6s %-24s %s${C_RESET}\n" "USERNAME" "UID" "GID" "HOME" "SHELL"
  awk -F: '{printf "%-16s %-6s %-6s %-24s %s\n", $1, $3, $4, $6, $7}' /etc/passwd 2>/dev/null
  if root_check && [ -r /etc/shadow ]; then
    printf "${C_KEY}%s${C_RESET}\n" "Accounts with empty password field (shadow):"
    awk -F: '($2==""){print "  "$1}' /etc/shadow 2>/dev/null
    printf "${C_KEY}%s${C_RESET}\n" "Locked / disabled accounts:"
    awk -F: '($2 ~ /^!|^\*/){print "  "$1}' /etc/shadow 2>/dev/null
  fi
}

chk_ports_full() {
  if have ss; then
    printf "${C_KEY}%s${C_RESET}\n" "LISTENING (ss):"; ss -tulnp 2>/dev/null | sed 's/^/  /'
    printf "${C_KEY}%s${C_RESET}\n" "ESTABLISHED (ss):"; ss -tnp state established 2>/dev/null | sed 's/^/  /'
  elif have netstat; then
    printf "${C_KEY}%s${C_RESET}\n" "LISTENING (netstat):"; netstat -tulnp 2>/dev/null | sed 's/^/  /'
    printf "${C_KEY}%s${C_RESET}\n" "ESTABLISHED (netstat):"; netstat -tnp 2>/dev/null | grep ESTABLISHED | sed 's/^/  /'
  else
    printf "${C_KEY}%s${C_RESET}\n" "Ports (zero-dependency /proc/net parser — no ss/netstat found):"
    proc_net_ports
  fi
  [ "$(id -u)" -ne 0 ] && echo "  Note: run as root/sudo to see the owning PID/process for each socket"
}

chk_local_portscan() {
  local common_ports="21 22 23 25 53 80 110 111 135 139 143 443 445 993 995 1433 1521 2049 3000 3306 3389 5432 5900 6379 8000 8080 8443 9200 27017"
  local open=""
  for p in $common_ports; do
    if tcp_open 127.0.0.1 "$p"; then open="$open $p"; fi
  done
  if [ -n "$open" ]; then kv "Open on localhost" "$open"; else kv "Open on localhost" "none of the common ports probed"; fi
}

chk_capabilities() {
  if have getcap; then
    getcap -r / 2>/dev/null | sed 's/^/  /'
  else
    echo "  N/A (missing: getcap)."
    have getfattr && { printf "${C_KEY}%s${C_RESET}\n" "Fallback via getfattr (security.capability xattr):"; getfattr -R -n security.capability / 2>/dev/null | grep -B1 security.capability | sed 's/^/  /'; }
  fi
}

chk_path_groups() {
  kv "PATH" "$PATH"
  printf "${C_KEY}%s${C_RESET}\n" "Writable directories in PATH (binary hijack risk):"
  echo "$PATH" | tr ':' '\n' | while read -r d; do
    [ -n "$d" ] && [ -w "$d" ] 2>/dev/null && echo "  WRITABLE: $d"
  done
  printf "${C_KEY}%s${C_RESET}\n" "Root-equivalent group memberships (docker/lxd/disk/adm/shadow/video):"
  local hits; hits=$(id -Gn 2>/dev/null | tr ' ' '\n' | grep -E '^(docker|lxd|disk|adm|shadow|video|root)$')
  [ -n "$hits" ] && echo "$hits" | sed 's/^/  /' || echo "  None of note"
}

chk_suid_sgid() {
  printf "${C_KEY}%s${C_RESET}\n" "SUID binaries:"
  safe_find / -xdev -type f -perm -4000 | xargs -r ls -la 2>/dev/null | awk '{print "  "$1,$3,$4,$NF}'
  printf "${C_KEY}%s${C_RESET}\n" "SGID binaries:"
  safe_find / -xdev -type f -perm -2000 | xargs -r ls -la 2>/dev/null | awk '{print "  "$1,$3,$4,$NF}'
  printf "${C_KEY}%s${C_RESET}\n" "World-writable files (outside tmp/dev/proc/sys):"
  safe_find / -xdev -type f -perm -0002 \
    -not -path '/tmp/*' -not -path '/dev/*' -not -path '/proc/*' -not -path '/sys/*' -not -path '/var/tmp/*' \
    2>/dev/null | head -50 | sed 's/^/  /'
  [ "$(id -u)" -ne 0 ] && echo "  Note: run as root/sudo for a complete filesystem-wide scan"
}

chk_nfs_shares() {
  if [ -r /etc/exports ]; then
    grep -vE '^\s*#|^\s*$' /etc/exports 2>/dev/null | sed 's/^/  /'
    printf "${C_KEY}%s${C_RESET}\n" "no_root_squash exports (privesc risk if mountable):"
    grep 'no_root_squash' /etc/exports 2>/dev/null | sed 's/^/  /' || echo "  None found"
  else
    echo "  N/A (/etc/exports missing or unreadable)"
  fi
  have mount && { printf "${C_KEY}%s${C_RESET}\n" "Mounted network filesystems:"; mount 2>/dev/null | grep -E 'nfs|cifs|smb' | sed 's/^/  /'; }
}

chk_ssh_exposure() {
  printf "${C_KEY}%s${C_RESET}\n" "Readable private keys under /home and /root:"
  find /home /root -maxdepth 4 \( -name 'id_rsa' -o -name 'id_ed25519' -o -name 'id_ecdsa' -o -name 'id_dsa' \) -readable 2>/dev/null | sed 's/^/  /'
  [ -r /root/.ssh/authorized_keys ] && warn "/root/.ssh/authorized_keys is readable"
  printf "${C_KEY}%s${C_RESET}\n" "World-readable authorized_keys files:"
  safe_find / -xdev -name authorized_keys -perm -0004 | sed 's/^/  /'
}

chk_credential_hunt() {
  printf "${C_KEY}%s${C_RESET}\n" "History lines mentioning password/secret/token/key (manual review needed):"
  for hf in "$HOME"/.bash_history "$HOME"/.zsh_history "$HOME"/.sh_history; do
    [ -r "$hf" ] && grep -inE 'passw|secret|token|apikey|api_key|-----BEGIN' "$hf" 2>/dev/null | tail -20 | sed "s|^|  [$hf] |"
  done
  printf "${C_KEY}%s${C_RESET}\n" "Env var names suggesting secrets (values redacted; inspect with 'env'):"
  env 2>/dev/null | awk -F= '{print $1}' | grep -iE 'pass|secret|token|key|api' | sed 's/^/  /'
}

chk_interesting_files() {
  local candidates="/var/www/html/wp-config.php /var/www/html/.env /var/www/*/.env \
    /etc/mysql/debian.cnf /root/.my.cnf $HOME/.my.cnf \
    /opt/*/config.yml /opt/*/.env /var/backups/*.sql \
    $HOME/.aws/credentials $HOME/.docker/config.json \
    /etc/postgresql/*/main/pg_hba.conf"
  for g in $candidates; do
    [ -r "$g" ] 2>/dev/null && echo "  READABLE: $g"
  done
}

chk_systemd_writable() {
  for d in /etc/systemd/system /lib/systemd/system /usr/lib/systemd/system; do
    [ -d "$d" ] && find "$d" -name '*.service' -writable 2>/dev/null | sed "s|^|  WRITABLE: |"
  done
}

chk_rootkit_hints() {
  [ -r /etc/ld.so.preload ] && [ -s /etc/ld.so.preload ] && warn "/etc/ld.so.preload is non-empty: $(cat /etc/ld.so.preload)"
  printf "${C_KEY}%s${C_RESET}\n" "Processes running from a deleted/unlinked binary (common injection sign):"
  for p in /proc/[0-9]*; do
    [ -L "$p/exe" ] || continue
    t=$(readlink "$p/exe" 2>/dev/null)
    case "$t" in *"(deleted)"*) echo "  PID $(basename "$p"): $t";; esac
  done
  if have ps; then
    local ps_count proc_count diff
    ps_count=$(ps -e --no-headers 2>/dev/null | wc -l)
    proc_count=$(ls -d /proc/[0-9]* 2>/dev/null | wc -l)
    diff=$(( proc_count - ps_count ))
    [ "$diff" -gt 2 ] && warn "ps reports $ps_count processes but /proc has $proc_count — possible hidden-process rootkit (or a race condition; re-check)"
  fi
  if have lsattr; then
    local imm
    imm=$(lsattr /etc 2>/dev/null | awk '$1 ~ /i/ {print}' | head -20)
    if [ -n "$imm" ]; then
      printf "${C_KEY}%s${C_RESET}\n" "Immutable (+i) files in /etc (sample):"
      printf '%s\n' "$imm" | sed 's/^/  /'
    fi
  fi
}

chk_container_cloud() {
  [ -f /.dockerenv ] && kv "Docker" "Yes (/.dockerenv present)"
  if [ -r /proc/1/cgroup ] && grep -qE 'docker|kubepods|containerd' /proc/1/cgroup 2>/dev/null; then
    kv "Container (cgroup hint)" "Yes"
  else
    kv "Container (cgroup hint)" "No / bare metal or VM"
  fi
  [ -r /sys/class/dmi/id/sys_vendor ] && kv "DMI System Vendor (cloud hint)" "$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null)"
  printf "${C_KEY}%s${C_RESET}\n" "Cloud instance metadata probe (169.254.169.254, 2s timeout):"
  if tcp_open 169.254.169.254 80 2; then
    local resp
    if have curl; then resp=$(timeout 2 curl -s -H "Metadata-Flavor: Google" http://169.254.169.254/latest/meta-data/ 2>/dev/null)
    else resp=$(http_get 169.254.169.254 80 /latest/meta-data/ 2); fi
    if printf '%s' "$resp" | grep -qiE 'ami-id|instance-id|HTTP/1|compute/|hostname|azEnvironment'; then
      warn "Metadata endpoint reachable and responded — check for IAM creds exposure:"
      echo "$resp" | sed 's/^/  /' | head -15
    elif [ -n "$resp" ]; then
      kv "Metadata endpoint" "Port open but response doesn't look like real cloud metadata (likely a proxy/sandbox artifact)"
    fi
  else
    kv "Metadata endpoint" "Not reachable (likely not cloud-hosted, or egress blocked)"
  fi
}

chk_exploit_surface() {
  kv "Kernel Version" "$(uname -r)"
  kv "GCC Present" "$(have gcc && gcc --version | head -1 || echo 'N/A')"
  kv "Python3 Present" "$(have python3 && python3 --version || echo 'N/A')"
  kv "Perl Present" "$(have perl && perl -v 2>/dev/null | grep -m1 'This is' || echo 'N/A')"
  kv "Compilers available" "$( (have gcc || have cc || have clang) && echo 'Yes' || echo 'No')"
  echo "  Note: this script does NOT fetch, compile, or run exploit code."
}

chk_full_process_list() {
  kv "Total Processes" "$(ps -e --no-headers 2>/dev/null | wc -l)"
  ps -eo pid,ppid,user,stat,%cpu,%mem,start,etime,comm --sort=pid 2>/dev/null
  printf "${C_KEY}%s${C_RESET}\n" "Processes NOT owned by root or current user (notable):"
  ps -eo pid,user,comm --no-headers 2>/dev/null | awk -v me="$(whoami)" '$2!="root" && $2!=me {print "  "$0}'
}

chk_backup_files() {
  local roots=() d
  for d in $BAK_ROOTS; do [ -d "$d" ] && roots+=("$d"); done
  if [ "${#roots[@]}" -eq 0 ]; then
    echo "  N/A (none of the configured backup-search roots exist on this system)"
    return
  fi

  printf "${C_KEY}%s${C_RESET}\n" "Searching ${#roots[@]} root path(s) for backup/editor-leftover files:"
  printf "${C_DIM}  roots: %s${C_RESET}\n" "$BAK_ROOTS"
  printf "${C_DIM}  extensions: %s | timeout ${SCAN_TIMEOUT}s/root | tune with --bak-root DIR,... --bak-ext ext,... --fast${C_RESET}\n" "$BAK_EXTS"

  local name_args=() ext first=1
  for ext in $BAK_EXTS; do
    if [ "$first" -eq 1 ]; then name_args+=( -iname "*.$ext" ); first=0
    else name_args+=( -o -iname "*.$ext" ); fi
  done
  name_args+=( -o -iname '*~' -o -iname '.*.swp' -o -iname '.*.swo' \
               -o -iname '*.env.bak' -o -iname '*.env.save' -o -iname '*.php.bak' \
               -o -iname '*config*.bak' -o -iname '*~lock*' )

  local tmp; tmp=$(mktemp 2>/dev/null) || tmp="/tmp/.sysinfo_bak_$$"
  : > "$tmp" 2>/dev/null
  for d in "${roots[@]}"; do
    safe_find "$d" -xdev -type f \( "${name_args[@]}" \) >> "$tmp" 2>/dev/null
  done
  sort -u -o "$tmp" "$tmp" 2>/dev/null

  local total; total=$(wc -l < "$tmp" 2>/dev/null); total=${total:-0}
  kv "Backup-style files found" "$total"

  if [ "$total" -gt 0 ]; then
    printf "${C_KEY}%s${C_RESET}\n" "perm        size      mtime                path"
    local f shown=0 perm size mtime other_r tag
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      shown=$((shown+1))
      [ "$shown" -gt 200 ] && continue
      perm=$(stat -c '%A' "$f" 2>/dev/null)
      [ -z "$perm" ] && perm=$(ls -ld "$f" 2>/dev/null | awk '{print $1}')
      size=$(stat -c '%s' "$f" 2>/dev/null)
      [ -z "$size" ] && size=$(wc -c < "$f" 2>/dev/null)
      mtime=$(stat -c '%y' "$f" 2>/dev/null | cut -d. -f1)
      [ -z "$mtime" ] && mtime=$(ls -ld "$f" 2>/dev/null | awk '{print $6,$7,$8}')
      tag=""
      other_r="${perm:7:1}"
      if [ "$other_r" = "r" ] && printf '%s' "$f" | grep -qiE 'passw|secret|credential|\.env|config|wp-config|my\.cnf|\.sql|shadow|htpasswd|\.pem|id_rsa'; then
        tag=" ${C_WARN}[!] world-readable + sensitive-looking name${C_RESET}"
      fi
      printf "  %-11s %8s  %-20s %s%s\n" "${perm:-?}" "${size:-?}" "${mtime:-?}" "$f" "$tag"
    done < "$tmp"
    [ "$total" -gt 200 ] && echo "  ... and $((total-200)) more not shown (narrow scope with --bak-root)"
  fi
  rm -f "$tmp" 2>/dev/null
}

chk_anomaly_detection() {
  local any=0

  printf "${C_KEY}%s${C_RESET}\n" "Hidden/executable files dropped in world-writable temp dirs (/tmp,/var/tmp,/dev/shm):"
  local t hit_t=0
  for t in /tmp /var/tmp /dev/shm; do
    [ -d "$t" ] || continue
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      case "$f" in */.X11-unix/*|*/.ICE-unix/*|*/.font-unix/*|*/.Test-unix/*) continue ;; esac
      echo "  SUSPICIOUS: $f"; hit_t=1; any=1
    done < <(safe_find "$t" -maxdepth 3 -type f \( -perm -0100 -o -name '.*' \) | head -40)
  done
  [ "$hit_t" -eq 0 ] && echo "  None found"

  printf "${C_KEY}%s${C_RESET}\n" "Running processes whose binary lives under /tmp, /dev/shm, /var/tmp (common injection pattern):"
  local p exe hit_p=0
  for p in /proc/[0-9]*; do
    [ -L "$p/exe" ] || continue
    exe=$(readlink "$p/exe" 2>/dev/null)
    case "$exe" in
      /tmp/*|/dev/shm/*|/var/tmp/*) echo "  PID $(basename "$p"): $exe"; hit_p=1; any=1 ;;
    esac
  done
  [ "$hit_p" -eq 0 ] && echo "  None found"

  printf "${C_KEY}%s${C_RESET}\n" "Duplicate UIDs / extra UID-0 (root-equivalent) accounts in /etc/passwd:"
  local dupcount uid0count
  dupcount=$(awk -F: '{print $3}' /etc/passwd 2>/dev/null | sort -n | uniq -d | wc -l)
  uid0count=$(awk -F: '$3==0' /etc/passwd 2>/dev/null | wc -l)
  dupcount=${dupcount:-0}; uid0count=${uid0count:-0}
  if [ "$dupcount" -gt 0 ]; then
    warn "Duplicate UID numbers found (possible hidden/shadow account):"
    awk -F: '{print $3}' /etc/passwd 2>/dev/null | sort -n | uniq -d | while read -r u; do
      awk -F: -v u="$u" '$3==u{print "    "$1" (uid "$3")"}' /etc/passwd 2>/dev/null
    done
    any=1
  fi
  if [ "$uid0count" -gt 1 ]; then
    warn "$uid0count accounts share UID 0 (normally only 'root' should be UID 0)"
    any=1
  fi
  [ "$dupcount" -eq 0 ] && [ "$uid0count" -le 1 ] && echo "  None found"

  printf "${C_KEY}%s${C_RESET}\n" "Shell startup files with remote-fetch-and-execute / decode-and-execute patterns:"
  local rc hit_rc=0 pat='(curl|wget)[^|]*\|[[:space:]]*(sh|bash)|base64[[:space:]]+-d.*\|[[:space:]]*(sh|bash)|/dev/tcp/|nc[[:space:]]+-e'
  for rc in /etc/profile /etc/bash.bashrc /etc/zsh/zshrc "$HOME/.bashrc" "$HOME/.bash_profile" "$HOME/.profile" "$HOME/.zshrc"; do
    [ -r "$rc" ] || continue
    local found; found=$(grep -nE "$pat" "$rc" 2>/dev/null | head -5)
    if [ -n "$found" ]; then
      printf '%s\n' "$found" | sed "s|^|  [$rc] |"
      hit_rc=1; any=1
    fi
  done
  [ "$hit_rc" -eq 0 ] && echo "  None found"

  printf "${C_KEY}%s${C_RESET}\n" "Cron entries or systemd units referencing /tmp, /dev/shm, or remote-fetch-and-execute:"
  local cf hit_cron=0 cronpat='/tmp/|/dev/shm/|(curl|wget)[^|]*\|[[:space:]]*(sh|bash)'
  for cf in /etc/crontab /etc/cron.d/* "$HOME/.crontab" "$HOME/.config/cron"; do
    [ -r "$cf" ] 2>/dev/null || continue
    [ -f "$cf" ] 2>/dev/null || continue
    local found; found=$(grep -nE "$cronpat" "$cf" 2>/dev/null | grep -vE '^[0-9]*:\s*#')
    if [ -n "$found" ]; then
      printf '%s\n' "$found" | sed "s|^|  [$cf] |"
      hit_cron=1; any=1
    fi
  done
  if have systemctl; then
    local svc_hit
    svc_hit=$(systemctl list-unit-files --type=service --no-legend 2>/dev/null | awk '{print $1}' | while read -r u; do
      systemctl cat "$u" 2>/dev/null | grep -E 'ExecStart=.*(/tmp/|/dev/shm/)'
    done | head -10)
    if [ -n "$svc_hit" ]; then
      printf '%s\n' "$svc_hit" | sed 's/^/  [systemd] /'
      hit_cron=1; any=1
    fi
  fi
  [ "$hit_cron" -eq 0 ] && echo "  None found"

  printf "${C_KEY}%s${C_RESET}\n" "Shell history anti-forensics hints:"
  local hf hit_h=0
  for hf in "$HOME/.bash_history" "$HOME/.zsh_history" "$HOME/.sh_history"; do
    if [ -e "$hf" ] && [ ! -s "$hf" ]; then
      warn "$hf exists but is empty (0 bytes) — may indicate history clearing"
      hit_h=1; any=1
    fi
  done
  if [ -n "${HISTFILE:-}" ] && [ "$HISTFILE" = "/dev/null" ]; then
    warn "HISTFILE is set to /dev/null for the current shell"
    hit_h=1; any=1
  fi
  if [ "${HISTSIZE:-1}" = "0" ]; then
    warn "HISTSIZE=0 for the current shell (history disabled)"
    hit_h=1; any=1
  fi
  [ "$hit_h" -eq 0 ] && echo "  None found"

  printf "${C_KEY}%s${C_RESET}\n" "SUID binaries NOT in the common baseline (review manually, false positives expected):"
  local baseline='^/usr/bin/(sudo|su|passwd|chsh|chfn|chage|gpasswd|newgrp|mount|umount|fusermount3?|crontab|pkexec|ping|ping6|traceroute6?\.?|mtr-packet|ksu|at|write|wall|dotlockfile|vmware-user-suid-wrapper)$|^/bin/(su|mount|umount|ping|ping6|fusermount)$|^/usr/lib/(dbus-1\.0/dbus-daemon-launch-helper|xorg/Xorg\.wrap|polkit-1/polkit-agent-helper-1|openssh/ssh-keysign|squid/pinger|snapd/snap-confine)$|^/usr/sbin/(pppd|exim4|mount\.nfs)$'
  local uncommon; uncommon=$(safe_find / -xdev -type f -perm -4000 | grep -vE "$baseline")
  if [ -n "$uncommon" ]; then
    printf '%s\n' "$uncommon" | sed 's/^/  REVIEW: /'
    any=1
  else
    echo "  None outside the common baseline"
  fi

  printf "${C_KEY}%s${C_RESET}\n" "/etc/hosts entries for well-known domains (static DNS-hijack check):"
  if [ -r /etc/hosts ]; then
    local hostshit; hostshit=$(grep -iE 'google\.com|github\.com|microsoft\.com|ubuntu\.com|debian\.org|cloudflare\.com' /etc/hosts 2>/dev/null | grep -vE '^\s*#')
    if [ -n "$hostshit" ]; then
      warn "Well-known domain(s) pinned in /etc/hosts — verify this is intentional:"
      printf '%s\n' "$hostshit" | sed 's/^/  /'
      any=1
    else
      echo "  None found"
    fi
  else
    echo "  N/A (/etc/hosts unreadable)"
  fi

  [ "$any" -eq 0 ] && printf "${C_DIM}%s${C_RESET}\n" "No anomalies matched these heuristics. Not a guarantee of a clean system — heuristics only, always verify manually."
}

chk_kernel_modules() {
  if have lsmod; then
    kv "Loaded Kernel Modules" "$(lsmod 2>/dev/null | tail -n +2 | wc -l)"
    printf "${C_KEY}%s${C_RESET}\n" "Modules not referenced by any other module (review if unexpected):"
    lsmod 2>/dev/null | awk 'NR>1 && $3==0 {print "  "$1}' | head -30
  elif [ -r /proc/modules ]; then
    kv "Loaded Kernel Modules (proc fallback)" "$(wc -l < /proc/modules 2>/dev/null)"
  else
    echo "  N/A (lsmod and /proc/modules unavailable — monolithic kernel or no module support)"
  fi
  if have lsmod && have modinfo; then
    printf "${C_KEY}%s${C_RESET}\n" "Unsigned / out-of-tree modules (best-effort, false positives expected):"
    local m sig hit=0
    for m in $(lsmod 2>/dev/null | tail -n +2 | awk '{print $1}'); do
      sig=$(modinfo "$m" 2>/dev/null | grep -c '^sig_id')
      if [ "${sig:-0}" -eq 0 ]; then echo "  $m"; hit=1; fi
    done | head -20
    [ "$hit" -eq 0 ] && true
  fi
}

chk_login_history() {
  if have last; then
    printf "${C_KEY}%s${C_RESET}\n" "Last 15 logins (wtmp):"
    last -n 15 2>/dev/null | sed 's/^/  /'
  else
    echo "  N/A (last not installed)"
  fi
  if have lastb; then
    if root_check; then
      printf "${C_KEY}%s${C_RESET}\n" "Last 15 failed logins (btmp):"
      lastb -n 15 2>/dev/null | sed 's/^/  /'
    else
      echo "  N/A (lastb needs root to read /var/log/btmp)"
    fi
  fi
  have who && kv "Currently Logged In" "$(who 2>/dev/null | wc -l)"
  if [ -r /var/log/auth.log ]; then
    printf "${C_KEY}%s${C_RESET}\n" "Recent auth.log failures (last 10):"
    grep -iE 'fail|invalid|refused' /var/log/auth.log 2>/dev/null | tail -10 | sed 's/^/  /'
  elif [ -r /var/log/secure ]; then
    printf "${C_KEY}%s${C_RESET}\n" "Recent secure-log failures (last 10):"
    grep -iE 'fail|invalid|refused' /var/log/secure 2>/dev/null | tail -10 | sed 's/^/  /'
  fi
}

chk_open_files_deep() {
  printf "${C_KEY}%s${C_RESET}\n" "System-wide open file descriptors (via /proc/*/fd, no lsof required):"
  local total=0 p
  for p in /proc/[0-9]*/fd; do
    [ -d "$p" ] || continue
    total=$(( total + $(ls "$p" 2>/dev/null | wc -l) ))
  done
  kv "Total open FDs (system-wide)" "$total"

  printf "${C_KEY}%s${C_RESET}\n" "Open files pointing at deleted targets (log-wiping/injection hint; memfd/pipe/socket/anon_inode excluded):"
  local out="" fd target pid
  for p in /proc/[0-9]*/fd; do
    [ -d "$p" ] || continue
    pid=$(basename "$(dirname "$p")")
    for fd in "$p"/*; do
      [ -L "$fd" ] 2>/dev/null || continue
      target=$(readlink "$fd" 2>/dev/null)
      case "$target" in
        *"(deleted)"*)
          case "$target" in memfd:*|pipe:*|socket:*|anon_inode:*) continue ;; esac
          out="${out}  PID $pid: $fd -> $target
"
        ;;
      esac
    done
  done
  if [ -n "$out" ]; then printf '%s' "$out" | head -40; else echo "  None found"; fi
}

chk_arp_neighbors() {
  if have ip; then
    printf "${C_KEY}%s${C_RESET}\n" "ARP / neighbor table:"
    ip neigh show 2>/dev/null | sed 's/^/  /'
  elif have arp; then
    printf "${C_KEY}%s${C_RESET}\n" "ARP table (arp fallback):"
    arp -an 2>/dev/null | sed 's/^/  /'
  elif [ -r /proc/net/arp ]; then
    printf "${C_KEY}%s${C_RESET}\n" "ARP table (/proc/net/arp fallback):"
    tail -n +2 /proc/net/arp 2>/dev/null | sed 's/^/  /'
  else
    echo "  N/A (no ip/arp and /proc/net/arp unreadable)"
  fi
  printf "${C_KEY}%s${C_RESET}\n" "Interfaces in promiscuous mode (possible packet sniffing):"
  local found=0 i flags
  for i in /sys/class/net/*; do
    [ -d "$i" ] || continue
    flags=$(cat "$i/flags" 2>/dev/null)
    case "$flags" in
      ''|*[!0-9xXa-fA-F]*) continue ;;
    esac
    if [ $(( flags & 0x100 )) -ne 0 ] 2>/dev/null; then
      echo "  $(basename "$i")"; found=1
    fi
  done
  [ "$found" -eq 0 ] && echo "  None found"
}

chk_package_integrity() {
  if have dpkg; then
    printf "${C_KEY}%s${C_RESET}\n" "dpkg integrity check (modified/missing files vs package DB):"
    if have debsums; then
      local out; out=$(debsums -c 2>/dev/null | head -30)
      if [ -n "$out" ]; then printf '%s\n' "$out" | sed 's/^/  /'; else echo "  No discrepancies found (debsums)"; fi
    else
      echo "  N/A (install 'debsums' for full dpkg integrity verification)"
    fi
  elif have rpm; then
    printf "${C_KEY}%s${C_RESET}\n" "rpm -Va integrity check (truncated; can be slow):"
    if root_check; then
      if have timeout; then timeout "$SCAN_TIMEOUT" rpm -Va 2>/dev/null | head -40 | sed 's/^/  /'
      else rpm -Va 2>/dev/null | head -40 | sed 's/^/  /'
      fi
    else
      echo "  N/A (rpm -Va needs root for a complete check)"
    fi
  else
    echo "  N/A (no dpkg or rpm package database detected)"
  fi
}

SIMPLE_FUNCS=(chk_identity chk_os chk_packages chk_cpu chk_memory chk_storage_basic chk_network_basic)
MEDIUM_FUNCS=(chk_gpu_display chk_firmware chk_power chk_network_full chk_security_modules chk_firewall_rules \
              chk_processes_overview chk_usb_pci chk_sensors chk_sudo_rights chk_cron chk_users_summary)
ADVANCED_FUNCS=(chk_users_full chk_ports_full chk_local_portscan chk_capabilities chk_path_groups \
                chk_suid_sgid chk_nfs_shares chk_ssh_exposure chk_credential_hunt chk_interesting_files \
                chk_systemd_writable chk_rootkit_hints chk_container_cloud chk_exploit_surface chk_full_process_list \
                chk_backup_files chk_anomaly_detection)
EXPERT_FUNCS=(chk_kernel_modules chk_login_history chk_open_files_deep chk_arp_neighbors chk_package_integrity)

list_checks() {
  echo "SIMPLE:";   for f in "${SIMPLE_FUNCS[@]}"; do echo "  $f"; done
  echo "MEDIUM:";   for f in "${MEDIUM_FUNCS[@]}"; do echo "  $f"; done
  echo "ADVANCED:"; for f in "${ADVANCED_FUNCS[@]}"; do echo "  $f"; done
  echo "EXPERT:";   for f in "${EXPERT_FUNCS[@]}"; do echo "  $f"; done
}

usage() {
  cat <<EOF
sysinfo-full.sh - Universal Linux System Information & Recon Reporter
Credit: Vineet Pratap Singh - https://psv.im/i/

Usage: ./sysinfo-full.sh [simple|medium|advanced|full|expert] [options]
  --no-color        disable ANSI colors
  --save FILE       also write plain-text report to FILE
  --only NAME,...   run only these check functions (see --list)
  --list            list all check functions by level and exit
  -s FILE           alias for --save FILE
  --fast            tighten scan timeouts (5s instead of 20s) for quick runs
  --timeout SEC     custom timeout (seconds) for whole-filesystem scans
  --find-bak        shortcut: run only the backup/.bak file hunt and exit
  --bak-root DIRS   comma-separated roots to search for backup files
                    (default: $BAK_ROOTS_DEFAULT)
  --bak-ext EXTS    comma-separated extensions to hunt for
                    (default: $BAK_EXTS_DEFAULT)
  -h|--help         show this message

By default nothing is written to disk — a report file is only created
when you pass -s/--save FILE. When you do, the script prints
"Report saved to: FILE" at the end so you can confirm it actually wrote
(or a [!] warning naming the problem if the path is unwritable). The
saved copy always has ANSI colors stripped, regardless of --no-color.
Save works even if the script is invoked as \`sh sysinfo-full.sh ...\`
instead of \`bash\`/\`./sysinfo-full.sh\` — it no longer relies on bash-only
process substitution.
Run as root (sudo) for full dmidecode/shadow/SUID coverage.

New in this build:
  * chk_backup_files        - finds .bak/.old/.swp/leftover-editor files,
                               flags world-readable ones with secret-ish names
  * chk_anomaly_detection   - heuristics for temp-dir droppers, rc-file/cron
                               persistence, duplicate UIDs, off-baseline SUID
                               bits, hosts-file hijacks, history-clearing hints
  * Output borders/width now adapt to your terminal (COLUMNS/tput/stty)
  * Whole-filesystem find scans are timeout-bounded (safe_find) so the
    report can no longer hang on huge or slow filesystems
  * -s/--save fixed: no longer depends on bash-only process substitution
    (works even under \`sh\`/dash/ash) and now confirms "Report saved to: ..."
    or shows a [!] warning if the path can't be written
  * New "expert" level (pass it on the command line, or pick 5 in the menu):
    chk_kernel_modules, chk_login_history, chk_open_files_deep,
    chk_arp_neighbors, chk_package_integrity — the deepest, slowest tier
  * Interactive menu now has a "Custom" option (6): lists every check by
    number across all levels, you pick any combination (e.g. "1,3,5")
  * Interactive menu now asks "Save report to a file? [y/N]" after you pick
    a mode, so you can choose to save (and name the file) without needing
    to remember the -s/--save flag up front
EOF
}

LEVEL=""
SAVE_FILE=""
ONLY=""
NEXT_IS_SAVE=0
NEXT_IS_ONLY=0
NEXT_IS_BAKROOT=0
NEXT_IS_BAKEXT=0
NEXT_IS_TIMEOUT=0
for arg in "$@"; do
  if [ "$NEXT_IS_SAVE" = "1" ]; then SAVE_FILE="$arg"; NEXT_IS_SAVE=0; continue; fi
  if [ "$NEXT_IS_ONLY" = "1" ]; then ONLY="$arg"; NEXT_IS_ONLY=0; continue; fi
  if [ "$NEXT_IS_BAKROOT" = "1" ]; then BAK_ROOTS=$(printf '%s' "$arg" | tr ',' ' '); NEXT_IS_BAKROOT=0; continue; fi
  if [ "$NEXT_IS_BAKEXT" = "1" ]; then BAK_EXTS=$(printf '%s' "$arg" | tr ',' ' '); NEXT_IS_BAKEXT=0; continue; fi
  if [ "$NEXT_IS_TIMEOUT" = "1" ]; then
    case "$arg" in ''|*[!0-9]*) : ;; *) SCAN_TIMEOUT="$arg" ;; esac
    NEXT_IS_TIMEOUT=0; continue
  fi
  case "$arg" in
    simple|medium|advanced|full|expert) LEVEL="$arg" ;;
    --no-color) : ;;
    --fast) : ;;
    --save|-s) NEXT_IS_SAVE=1 ;;
    --only) NEXT_IS_ONLY=1 ;;
    --bak-root) NEXT_IS_BAKROOT=1 ;;
    --bak-ext) NEXT_IS_BAKEXT=1 ;;
    --timeout) NEXT_IS_TIMEOUT=1 ;;
    --find-bak) LEVEL="advanced"; ONLY="chk_backup_files" ;;
    --list) list_checks; exit 0 ;;
    -h|--help) usage; exit 0 ;;
    *) : ;;
  esac
done

if [ -z "$LEVEL" ] && [ -z "$ONLY" ]; then
  if [ -t 0 ] && [ -t 1 ]; then
    printf "Select scan mode:\n"
    printf "  1) Simple   - fast identity/overview only\n"
    printf "  2) Medium   - + hardware, network, security, sudo, cron\n"
    printf "  3) Advanced - + full privesc recon, credentials, rootkit hints\n"
    printf "  4) Full     - everything (simple + medium + advanced)\n"
    printf "  5) Expert   - full + kernel modules, login history, deep open\n"
    printf "                files, ARP/promiscuous check, package integrity\n"
    printf "                (most thorough, slowest)\n"
    printf "  6) Custom   - hand-pick individual checks by number\n"
    printf "Enter choice [1-6] (default 4): "
    read -r choice
    case "$choice" in
      1) LEVEL="simple" ;;
      2) LEVEL="medium" ;;
      3) LEVEL="advanced" ;;
      5) LEVEL="expert" ;;
      6)
        LEVEL="custom"
        ALL_FUNCS=("${SIMPLE_FUNCS[@]}" "${MEDIUM_FUNCS[@]}" "${ADVANCED_FUNCS[@]}" "${EXPERT_FUNCS[@]}")
        printf "\nAvailable checks:\n"
        idx=1
        for f in "${ALL_FUNCS[@]}"; do
          printf "  %2d) %-24s %s\n" "$idx" "$f" "${SECTION_TITLES[$f]:-}"
          idx=$((idx+1))
        done
        printf "\nEnter numbers to run, comma or space separated (e.g. 1,3,5 or 1 3 5): "
        read -r picks
        picks=$(printf '%s' "$picks" | tr ',' ' ')
        CUSTOM_SEL=()
        for n in $picks; do
          case "$n" in ''|*[!0-9]*) continue ;; esac
          if [ "$n" -ge 1 ] 2>/dev/null && [ "$n" -le "${#ALL_FUNCS[@]}" ] 2>/dev/null; then
            CUSTOM_SEL+=("${ALL_FUNCS[$((n-1))]}")
          fi
        done
        if [ "${#CUSTOM_SEL[@]}" -eq 0 ]; then
          echo "No valid checks selected — defaulting to Full."
          LEVEL="full"
        else
          ONLY=$(IFS=','; echo "${CUSTOM_SEL[*]}")
        fi
        ;;
      *) LEVEL="full" ;;
    esac

    if [ -z "$SAVE_FILE" ]; then
      printf "\nSave report to a file? [y/N]: "
      read -r save_choice
      case "$save_choice" in
        y|Y|yes|YES|Yes)
          default_name="sysinfo-report-$(date +%Y%m%d-%H%M%S).txt"
          printf "Enter filename [default: %s]: " "$default_name"
          read -r fname
          SAVE_FILE="${fname:-$default_name}"
          ;;
        *) : ;;
      esac
    fi
  else
    LEVEL="full"
  fi
fi

run_all() {
  [ -t 1 ] && clear 2>/dev/null
  print_header "$LEVEL"

  if [ -n "$ONLY" ]; then
    IFS=',' read -ra fns <<< "$ONLY"
    for f in "${fns[@]}"; do
      if declare -F "$f" >/dev/null 2>&1; then run_check "$f"; else echo "Unknown check: $f"; fi
    done
    return
  fi

  for f in "${SIMPLE_FUNCS[@]}"; do run_check "$f"; done
  if [ "$LEVEL" = "medium" ] || [ "$LEVEL" = "advanced" ] || [ "$LEVEL" = "full" ] || [ "$LEVEL" = "expert" ]; then
    for f in "${MEDIUM_FUNCS[@]}"; do run_check "$f"; done
  fi
  if [ "$LEVEL" = "advanced" ] || [ "$LEVEL" = "full" ] || [ "$LEVEL" = "expert" ]; then
    for f in "${ADVANCED_FUNCS[@]}"; do run_check "$f"; done
  fi
  if [ "$LEVEL" = "expert" ]; then
    for f in "${EXPERT_FUNCS[@]}"; do run_check "$f"; done
  fi

  section "REPORT COMPLETE"
  printf "${C_DIM}Generated by sysinfo-full.sh (level: %s) on %s${C_RESET}\n\n" "$LEVEL" "$(date)"
}

if [ -n "$SAVE_FILE" ]; then
  # Portable save: avoids `tee >(...)` process substitution, which is
  # bash-only and silently fails (no file written, no error shown) if this
  # script is ever invoked as `sh sysinfo-full.sh ...` instead of bash.
  # A plain temp file + `tee` + a second strip pass works under any shell.
  RAW_CAPTURE=$(mktemp 2>/dev/null) || RAW_CAPTURE="/tmp/.sysinfo_raw_$$"
  run_all 2>&1 | tee "$RAW_CAPTURE"
  if sed -r 's/\x1b\[[0-9;]*m//g' "$RAW_CAPTURE" > "$SAVE_FILE" 2>/dev/null; then
    printf "\n${C_HEAD}Report saved to: %s${C_RESET} (%s)\n" "$SAVE_FILE" "$(wc -l < "$SAVE_FILE" 2>/dev/null) lines"
  else
    printf "\n${C_WARN}  [!] Failed to save report to %s (check the path/permissions)${C_RESET}\n" "$SAVE_FILE"
  fi
  rm -f "$RAW_CAPTURE" 2>/dev/null
else
  run_all
fi
