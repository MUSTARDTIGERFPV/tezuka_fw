#!/bin/bash
# Modified by Christos Nikolaou (SV1EIA) 2026.
# Christos Nikolaou can be reached by email at : sv1eia@gmail.com

SERIAL_PORT="/dev/ttyACM0"
MQTT_FIFO="/tmp/mqtt_fifo"
WG_CONF="/mnt/jffs2/etc/wireguard/wg0.conf"
CLASSIFIER_TEMPLATES="/mnt/jffs2/classifier/templates.bin"
BANDPLAN_FILE="/mnt/jffs2/bandplan.json"

folder=$(grep -rl 'ad9361-phy' /sys/bus/iio/devices/*/name 2>/dev/null | head -1 | xargs dirname)/
if [ -z "$folder" ] || [ "$folder" = "/" ]; then
  echo "ERROR: Could not find IIO device with name 'ad9361-phy'" >&2
  exit 1
fi

xadc_folder=$(grep -rl 'xadc' /sys/bus/iio/devices/*/name 2>/dev/null | head -1 | xargs dirname 2>/dev/null)/
dds_folder=$(grep -rl 'cf-ad9361-dds-core-lpc' /sys/bus/iio/devices/*/name 2>/dev/null | head -1 | xargs dirname 2>/dev/null)/
adc_folder=$(grep -rl 'cf-ad9361-lpc'         /sys/bus/iio/devices/*/name 2>/dev/null | head -1 | xargs dirname 2>/dev/null)/
debug_folder="/sys/kernel/debug/iio/$(basename "${folder%/}")/"

# Static version strings — read once at startup, never change at runtime
IIO_VERSION=$(iio_info --version 2>/dev/null | awk 'NR==1{print $3; exit}')
STATIC_HW_MODEL=$(grep 'hw_model='                 /etc/libiio.ini | sed 's,hw_model=,,')
STATIC_FW_VERSION=$(grep 'fw_version='             /etc/libiio.ini | sed 's,fw_version=,,')
STATIC_FIRMWARE_VERSION=$(grep 'firmware_version=' /etc/libiio.ini | sed 's,firmware_version=,,')
STATIC_LINUX=$(uname -r)
STATIC_UBOOT=$(grep '^uboot '     /opt/VERSIONS 2>/dev/null | cut -d' ' -f2)
STATIC_BR=$(grep '^buildroot '    /opt/VERSIONS 2>/dev/null | cut -d' ' -f2)
STATIC_FPGA=$(grep '^fpga '       /opt/VERSIONS 2>/dev/null | cut -d' ' -f2)
HAVE_GPSPIPE=0; command -v gpspipe >/dev/null 2>&1 && HAVE_GPSPIPE=1

# debugfs folders of the ADC and DDS cores (their direct_reg_access holds the
# underflow/overflow status read in the sampler)
adc_debug_folder=""; [ "$adc_folder" != "/" ] && adc_debug_folder="/sys/kernel/debug/iio/$(basename "${adc_folder%/}")/"
dds_debug_folder=""; [ "$dds_folder" != "/" ] && dds_debug_folder="/sys/kernel/debug/iio/$(basename "${dds_folder%/}")/"

# Base XO oscillator frequency — captured before any correction is applied
XO_BASE=$(<"${folder}xo_correction" 2>/dev/null)
XO_BASE=${XO_BASE:-40000000}

# axi_vcxo_ctrl reference-discipline IP — present only on some boards
# (currently libre). Detected once from the live devicetree, base address
# taken from the node name itself (vcxoctrl@<hex base>), rather than
# assumed — boards without this node/status=okay just get VCXO_BASE="" and
# fall back to the old refclk_source-only reporting in dump_clkref().
VCXO_BASE=""
for _vn in /sys/firmware/devicetree/base/amba_pl@0/vcxoctrl@*; do
  [ -e "$_vn" ] || continue
  _vst=$(tr -d '\0' < "$_vn/status" 2>/dev/null)
  if [ "$_vst" = "okay" ] || [ "$_vst" = "ok" ]; then
    VCXO_BASE="0x${_vn##*@}"
  fi
  break
done
unset _vn _vst

# ADF4001 reference control (PlutoSky R2 and boards built the same way).
# The board overlay describes the EMIO lines in /etc/refclk.conf; without
# that file, or without the libgpiod tools, this block stays inert and
# dump_clkref() falls back to the refclk_source-only reporting.
REFCLK_HW=""
REFCLK_CHIP=""
if [ -r /etc/refclk.conf ]; then
  . /etc/refclk.conf
fi
if [ "$REFCLK_HW" = adf4001 ] && command -v gpioget >/dev/null 2>&1; then
  REFCLK_CHIP=$(gpiodetect 2>/dev/null | sed -n "s/^\(gpiochip[0-9]*\) \[${REFCLK_CHIP_LABEL:-zynq_gpio}\].*/\1/p" | head -n 1)
  [ -n "$REFCLK_CHIP" ] || REFCLK_HW=""
else
  REFCLK_HW=""
fi

# auto | external | internal, from the u-boot environment (see S22refclk)
# Reads the FWENV cache (see refresh_fwenv); the mode is left in REPLY.
refclk_mode () {
  local a=${FWENV[refclk_auto]//[^a-zA-Z0-9]/} s=${FWENV[refclk_source]//[^a-zA-Z0-9]/}
  case "$a" in
    off|no|0) if [ "$s" = external ]; then REPLY=external; else REPLY=internal; fi ;;
    *) REPLY=auto ;;
  esac
}

_init_freq=$(<"${folder}out_altvoltage0_RX_LO_frequency" 2>/dev/null)
_init_sr=$(<"${folder}in_voltage_sampling_frequency" 2>/dev/null)
echo "${_init_freq:-280000000}" > /tmp/sweep_frequency
echo "${_init_sr:-2400000}"    > /tmp/sweep_span
echo 0                          > /tmp/sweep_on

# List of current values for different settings
declare -A VMAP=(
  [${folder}out_voltage0_rf_port_select]='tx/ant'
  [${folder}in_voltage0_rf_port_select]='rx/ant'
  [${folder}out_altvoltage1_TX_LO_frequency]='tx/frequency'
  [${folder}out_altvoltage0_RX_LO_frequency]='rx/frequency'
  [${folder}out_altvoltage1_TX_LO_powerdown]='tx/active'
  [${folder}out_altvoltage0_RX_LO_powerdown]='rx/active'
  [${folder}out_voltage_rf_bandwidth]='tx/bandwidth'
  [${folder}in_voltage_rf_bandwidth]='rx/bandwidth'
  [${folder}out_voltage_sampling_frequency]='tx/sampling'
  [${folder}in_voltage_sampling_frequency]='rx/sampling'
  [${folder}in_voltage0_gain_control_mode]='rx/gain_mode'
  [${folder}in_voltage0_hardwaregain]='rx/gain'
  [${folder}out_voltage0_hardwaregain]='tx/gain'
  [${folder}in_voltage0_rssi]='rx/rssi'
  [${folder}in_voltage0_bb_dc_offset_tracking_en]='rx/bb_dc_tracking'
  [${folder}in_voltage0_quadrature_tracking_en]='rx/quad_tracking'
  [${folder}in_voltage0_rf_dc_offset_tracking_en]='rx/rf_dc_tracking'
  [${folder}in_voltage_filter_fir_en]='rx/fir_enable'
  [${folder}xo_correction]='main/freq_correction'
  [${folder}ensm_mode]='main/ensm_mode'
  [${folder}rx_path_rates]='main/rx_path_rates'
  [${folder}tx_path_rates]='main/tx_path_rates'
  [${debug_folder}adi,1rx-1tx-mode-use-rx-num]='rx/rfinput'
  [${debug_folder}adi,1rx-1tx-mode-use-tx-num]='tx/rfoutput'
  [${debug_folder}adi,2rx-2tx-mode-enable]='system/2r2t'
  [${debug_folder}loopback]='rx/loopback'
)

# List of possible values (capabilities/caps) for reported values settings
declare -A cVMAP=(
  [${folder}out_voltage_rf_port_select_available]='caps/tx/ant'
  [${folder}in_voltage_rf_port_select_available]='caps/rx/ant'
  [${folder}out_altvoltage1_TX_LO_frequency_available]='caps/tx/frequency'
  [${folder}out_altvoltage0_RX_LO_frequency_available]='caps/rx/frequency'
  [${folder}out_voltage_rf_bandwidth_available]='caps/tx/bandwidth'
  [${folder}in_voltage_rf_bandwidth_available]='caps/rx/bandwidth'
  [${folder}xo_correction_available]='caps/main/freq_correction'
  [${folder}out_voltage_sampling_frequency_available]='caps/tx/sampling'
  [${folder}in_voltage_sampling_frequency_available]='caps/rx/sampling'
  [${folder}in_voltage_gain_control_mode_available]='caps/rx/gain_mode'
  [${folder}in_voltage0_hardwaregain_available]='caps/rx/gain'
  [${folder}out_voltage0_hardwaregain_available]='caps/tx/gain'
  [${folder}ensm_mode_available]='caps/main/ensm_mode'
)

# Reverse map: cmd/<path> → sysfs file to write
declare -A rVMAP=(
  [rx/gain]=${folder}in_voltage0_hardwaregain
  [tx/gain]=${folder}out_voltage0_hardwaregain
  [rx/gain_mode]=${folder}in_voltage0_gain_control_mode
  [tx/frequency]=${folder}out_altvoltage1_TX_LO_frequency
  [rx/sampling]=${folder}in_voltage_sampling_frequency
  [tx/sampling]=${folder}out_voltage_sampling_frequency
  [rx/bandwidth]=${folder}in_voltage_rf_bandwidth
  [tx/bandwidth]=${folder}out_voltage_rf_bandwidth
  [rx/ant]=${folder}in_voltage0_rf_port_select
  [tx/ant]=${folder}out_voltage0_rf_port_select
  [rx/active]=${folder}out_altvoltage0_RX_LO_powerdown
  [tx/active]=${folder}out_altvoltage1_TX_LO_powerdown
  [rx/fir_enable]=${folder}in_voltage_filter_fir_en
  [rx/bb_dc_tracking]=${folder}in_voltage0_bb_dc_offset_tracking_en
  [rx/quad_tracking]=${folder}in_voltage0_quadrature_tracking_en
  [rx/rf_dc_tracking]=${folder}in_voltage0_rf_dc_offset_tracking_en
  [main/freq_correction]=${folder}xo_correction
  [main/ensm_mode]=${folder}ensm_mode
  [siggen/frequency]=${dds_folder}out_altvoltage0_TX1_I_F1_frequency
  [siggen/scale]=${dds_folder}out_altvoltage0_TX1_I_F1_scale
  [siggen/enable]=${dds_folder}out_altvoltage0_TX1_I_F1_raw
)

# ============================================================
#  CACHE + PERSISTENT CONNECTIONS
# ============================================================

declare -A CACHE

rm -f "$MQTT_FIFO"
mkfifo "$MQTT_FIFO"

# mqtt_pubd keeps ONE persistent MQTT connection open for the life of this
# script and publishes each "topic\tpayload" line from the FIFO on it —
# no per-message process spawn, no per-message TCP/MQTT handshake. Replaces
# the previous "spawn mosquitto_pub per line" reader, which made a burst of
# commands (e.g. rapid frequency tuning, each triggering several state
# echoes) visibly lag/"buffer" behind the connect+publish+disconnect cost
# of each individual mosquitto_pub invocation.
/usr/bin/mqtt_pubd -i "tezuka_pub" < "$MQTT_FIFO" &
MQTT_PID=$!

exec 4>"$MQTT_FIFO"

SERIAL_FD=""
if [ -e "${SERIAL_PORT}" ]; then
  exec 5>"${SERIAL_PORT}"
  SERIAL_FD=5
fi

cleanup () {
  exec 4>&- 2>/dev/null
  [ -n "$SERIAL_FD" ] && exec 5>&- 2>/dev/null
  exec 7>&- 2>/dev/null
  kill "$MQTT_PID" 2>/dev/null
  rm -f "$MQTT_FIFO"
}
trap cleanup EXIT

# ============================================================
#  LOW-LEVEL PUBLISH HELPERS
# ============================================================

mqtt_publish () {
  printf '%s\t%s\n' "state/${1}" "${2}" >&4
}

serial_publish () {
  [ -n "$SERIAL_FD" ] && echo "${1} ${2}" >&5
}

# Only sends when the value differs from what was last sent (the broker keeps
# topics retained). publish_force always sends. CACHE is also what the periodic
# re-send in the main loop walks.
publish () {
  local key="$1" val="$2"
  if [ "${CACHE[$key]-$'\001unset'}" != "$val" ]; then
    mqtt_publish "$key" "$val"
    CACHE[$key]="$val"
    serial_publish "$key" "$val"
  fi
}

publish_force () {
  mqtt_publish "$1" "$2"
  CACHE[$1]="$2"
  serial_publish "$1" "$2"
}

read_file () {
  if [ -r "$1" ]; then
    echo "$(<"$1")"
  else
    echo 'n/a'
  fi
}


# Fork-free counterparts of read_file for the 2 s status loop. rd sets REPLY
# to what "$(read_file f)" would give (n/a when f is not readable); rd_raw to
# what "$(cat f 2>/dev/null)" would give (empty when missing). Both strip the
# trailing newlines as command substitution does.
rd_raw () {
  REPLY=""
  { IFS= read -r -d '' REPLY < "$1"; } 2>/dev/null
  while [[ $REPLY == *$'\n' ]]; do REPLY=${REPLY%$'\n'}; done
  return 0
}

rd () {
  if [ -r "$1" ]; then rd_raw "$1"; else REPLY='n/a'; fi
}

# The whole u-boot environment with one fw_printenv call, into FWENV
declare -A FWENV
# FWENV_KEYS lists what is used from the cache; the grep keeps the parse loop
# to those lines (parsing all ~270 variables in bash took ~100 ms).
FWENV_KEYS='overclock_profile|operator_name|call|locator|wireguard_enabled|classifier_enabled|refclk_auto|refclk_source'
load_fwenv () {
  local _l
  FWENV=()
  while IFS= read -r _l; do
    FWENV[${_l%%=*}]=${_l#*=}
  done < <(fw_printenv 2>/dev/null | grep -E "^($FWENV_KEYS)=")
}

# Every fw_printenv reads the environment from QSPI flash, so the 2 s loop
# does not call it each cycle: FWENV is reloaded only when
#  - env_dirty was called, i.e. this script has just written the environment
#    (fw_setenv in a cmd/ handler; those run in subshells, so the marker is a
#    file, set after the write has finished), or
#  - FWENV_TTL seconds have passed, which bounds how stale a value written by
#    anything else (ssh, update.sh, S22refclk, the web UI) can be.
FWENV_TTL=60
FWENV_DIRTY=/tmp/api_controller.env_dirty
FWENV_AT=-1
env_dirty () { : > "$FWENV_DIRTY"; }
FWENV_RELOADED=0
refresh_fwenv () {
  FWENV_RELOADED=0
  if [ "$FWENV_AT" -lt 0 ] || [ -e "$FWENV_DIRTY" ] || [ $(( SECONDS - FWENV_AT )) -ge "$FWENV_TTL" ]; then
    rm -f "$FWENV_DIRTY"
    load_fwenv
    FWENV_AT=$SECONDS
    FWENV_RELOADED=1
  fi
}

# prefix_to_mask without the subshell: the mask in REPLY
prefix_to_mask_v () {
  local p=$1 i octet m="" b
  for i in 1 2 3 4; do
    b=$(( p > 8 ? 8 : p < 0 ? 0 : p ))
    octet=$(( b == 0 ? 0 : 256 - (1 << (8 - b)) ))
    m="${m:+$m.}$octet"
    p=$(( p - b ))
  done
  REPLY=$m
}

# Boolean state ("1"/"0") for a /sys/class/leds/<name> — used by both the
# periodic gpio/<name> publish below and the cmd/gpio/<name> handler, so
# both always agree on what "on" means regardless of that LED's actual
# max_brightness range (some are 0/1 GPIO LEDs, some are 0-255 PWM).
led_state () {
  local b; b=$(read_file "/sys/class/leds/$1/brightness")
  if [ "$b" != "n/a" ] && [ "$b" -gt 0 ] 2>/dev/null; then echo 1; else echo 0; fi
}

prefix_to_mask () {
  local p=$1 i octet m=""
  for i in 1 2 3 4; do
    local b=$(( p > 8 ? 8 : p < 0 ? 0 : p ))
    octet=$(( b == 0 ? 0 : 256 - (1 << (8 - b)) ))
    m="${m:+$m.}$octet"
    p=$(( p - b ))
  done
  echo "$m"
}

# Publishes non-secret WireGuard tunnel status only. The private key (and any
# peer preshared-key) must NEVER reach a state/ topic — the dashboard's MQTT
# broker is unauthenticated (allow_anonymous, no TLS on the WS port it uses),
# and every state/ publish is retained, so anything sent here is effectively
# permanent and world-readable. "wg show <iface> dump"'s first line is the
# interface line whose first field is the actual PRIVATE key — it is
# intentionally never read here. The device's own public key comes from the
# separate "wg show <iface> public-key" call instead, and on the one peer
# line we keep, field 2 (preshared-key) is explicitly discarded.
publish_vpn_status () {
  local up=0 pubkey="" peer_pubkey="" endpoint="" allowed_ips="" handshake=0 rx=0 tx=0 _psk _keepalive
  if [ -e /sys/class/net/wg0 ]; then
    up=1
    pubkey=$(wg show wg0 public-key 2>/dev/null)
    read -r peer_pubkey _psk endpoint allowed_ips handshake rx tx _keepalive \
      < <(wg show wg0 dump 2>/dev/null | tail -n +2 | head -1)
  fi
  local json upb=false
  [ "$up" = 1 ] && upb=true
  printf -v json '{"up":%s,"pubkey":"%s","peer_pubkey":"%s","endpoint":"%s","allowed_ips":"%s","latest_handshake":%s,"rx_bytes":%s,"tx_bytes":%s}' \
    "$upb" \
    "$pubkey" "${peer_pubkey:-}" "${endpoint:-}" "${allowed_ips:-}" "${handshake:-0}" "${rx:-0}" "${tx:-0}"
  publish "vpn/status" "$json"
}

# ============================================================
#  DATA PUBLISHING: slow-changing values (bash)
#
#  What changes every few seconds (cpu, temperatures, rates, the AD9361
#  attributes, sweep and overload state, LEDs) is sampled by the awk process
#  started below. Everything here changes rarely, so it is looked at every
#  SLOW_TICKS cycles, on a command, or when the u-boot environment was just
#  rewritten. publish() only sends a topic when its value changed, so a run
#  that finds nothing new sends nothing.
# ============================================================

dump_static () {
  rd /etc/serial; publish "main/serial" "$REPLY"
  publish "main/hw_model"          "$STATIC_HW_MODEL"
  publish "main/fw_version"        "$STATIC_FW_VERSION"
  publish "main/firmware_version"  "$STATIC_FIRMWARE_VERSION"
  publish "main/linux"             "$STATIC_LINUX"

  [ -n "$STATIC_UBOOT" ] && publish "main/uboot"     "$STATIC_UBOOT"
  [ -n "$STATIC_BR" ]    && publish "main/buildroot" "$STATIC_BR"
  [ -n "$STATIC_FPGA" ]  && publish "main/fpga"      "$STATIC_FPGA"
  [ -n "$IIO_VERSION" ] && publish "main/iio" "$IIO_VERSION"
}

# Topics that come from the u-boot environment (FWENV cache)
dump_fwenv () {
  [ -n "${FWENV[overclock_profile]}" ] && publish "system/overclock" "${FWENV[overclock_profile]}"

  # Station identity - device is the source of truth (u-boot env), the
  # Dashboard's Operator page reflects these instead of its own localStorage.
  publish "operator/name"     "${FWENV[operator_name]}"
  publish "operator/callsign" "${FWENV[call]}"
  publish "operator/locator"  "${FWENV[locator]}"

  if [ "${FWENV[wireguard_enabled]}" = "1" ]; then publish "vpn/enabled" on; else publish "vpn/enabled" off; fi

  if [ "${FWENV[classifier_enabled]}" = "1" ]; then publish "classifier/enabled" on; else publish "classifier/enabled" off; fi

  # what the sampler needs from the environment for the ADF4001 reference
  if [ -n "$SAMPLER_REFCLK" ]; then
    refclk_mode
    echo "refclk $REPLY ${FWENV[refclk_source]:-internal}" >&7
  fi
}

dump_clkref () {
  # Reference clock status. On boards with the vctcxo_lock IP (VCXO_BASE
  # set at startup — see top of file), read real registers per
  # vctcxo_lock.md: 0x0C dac_ref_sel selects the source (there is no
  # auto-classification bit in this IP's status word — 0x10 only carries
  # locked[0]/ref_present[1], bits [31:2] are unused), 0x08 live DAC
  # setpoint (the loop's actual correction output). "Frequency" here is
  # just the nominal rate implied by the selected mode, not a measured
  # value — this IP has no register for that (unlike the old
  # axi_vcxo_ctrl design this replaced on libre). Boards without the IP
  # fall back to the old refclk_source-only reporting (no real
  # lock-detect there).
  if [ -n "$VCXO_BASE" ]; then
    local _v0c _v10 _v08
    _v0c=$(devmem "$(( VCXO_BASE + 0x0C ))" 32 2>/dev/null)
    _v10=$(devmem "$(( VCXO_BASE + 0x10 ))" 32 2>/dev/null)
    _v08=$(devmem "$(( VCXO_BASE + 0x08 ))" 32 2>/dev/null)

    if [[ "$_v0c" =~ ^(0x)?[0-9a-fA-F]+$ ]]; then
      case $(( _v0c & 0x3 )) in
        0) publish "system/clkref/source" "10mhz"; publish "system/clkref/frequency" "10000000" ;;
        1|2) publish "system/clkref/source" "pps";  publish "system/clkref/frequency" "1" ;;
        *) publish "system/clkref/source" "none";   publish "system/clkref/frequency" "n/a" ;;
      esac
    else
      publish "system/clkref/source"    "n/a"
      publish "system/clkref/frequency" "n/a"
    fi

    if [[ "$_v10" =~ ^(0x)?[0-9a-fA-F]+$ ]]; then
      publish "system/clkref/lock" "$(( _v10 & 1 ))"
    else
      publish "system/clkref/lock" "0"
    fi

    if [[ "$_v08" =~ ^(0x)?[0-9a-fA-F]+$ ]]; then
      publish "system/clkref/correction" "$(( _v08 & 0xFFFF ))"
    else
      publish "system/clkref/correction" "n/a"
    fi
  elif [ -z "$SAMPLER_REFCLK" ]; then
    local _clkref_src; _clkref_src=${FWENV[refclk_source]}
    _clkref_src=${_clkref_src:-internal}
    publish "system/clkref/source"      "$_clkref_src"
    if [ "$_clkref_src" = "external" ]; then
      publish "system/clkref/lock"      "0"
    else
      publish "system/clkref/lock"      "1"
    fi
    publish "system/clkref/frequency"   "n/a"
    publish "system/clkref/correction"  "n/a"
  fi
}

dump_net () {
  local _iface _cidr _mac _gw _dns _line _f
  # default route: the first line of /proc/net/route with destination 0,
  # gateway in little-endian hex
  _gw=""
  while read -r _iface _f _line _; do
    if [ "$_f" = "00000000" ] && [ "$_line" != "Gateway" ]; then
      _gw="$(( 0x${_line:6:2} )).$(( 0x${_line:4:2} )).$(( 0x${_line:2:2} )).$(( 0x${_line:0:2} ))"
      break
    fi
  done < /proc/net/route 2>/dev/null
  publish "net/gateway" "${_gw:-n/a}"
  _dns=""
  if [ -r /etc/resolv.conf ]; then
    while read -r _f _line _; do
      [ "$_f" = nameserver ] && { _dns=$_line; break; }
    done < /etc/resolv.conf
  fi
  publish "net/dns" "${_dns:-n/a}"
  # one ip call for the IPv4 addresses of all interfaces
  declare -A _addr4=()
  while read -r _ _iface _f _cidr _; do
    [ "$_f" = inet ] && [ -z "${_addr4[$_iface]}" ] && _addr4[$_iface]=$_cidr
  done < <(ip -o -4 addr show 2>/dev/null)
  for _iface in usb0 eth0; do
    [ -d "/sys/class/net/$_iface" ] || continue
    _cidr=${_addr4[$_iface]}
    rd "/sys/class/net/$_iface/address"; _mac=$REPLY
    [ "$_mac" = "n/a" ] && _mac=""
    [ -n "$_cidr" ] && publish "net/$_iface/ip"   "${_cidr%%/*}"
    if [ -n "$_cidr" ] && [[ "$_cidr" == */* ]]; then
      prefix_to_mask_v "${_cidr##*/}"; publish "net/$_iface/mask" "$REPLY"
    fi
    [ -n "$_mac" ] && publish "net/$_iface/mac" "$_mac"
  done
}

# iio_ws_proxy and gpsd: one cat over /proc/*/comm instead of pgrep/pidof
dump_procs () {
  local _comms _have_gpsd=0
  _comms=$'\n'$(cat /proc/[0-9]*/comm 2>/dev/null)$'\n'
  case $_comms in
    *iio_ws_proxy*) publish "system/iqtape" "on";  publish "system/siggen" "on" ;;
    *)              publish "system/iqtape" "off"; publish "system/siggen" "off" ;;
  esac
  case $_comms in *$'\n'gpsd$'\n'*) _have_gpsd=1 ;; esac

  # GPS fix and Maidenhead locator, polled through gpsd
  if [ "$_have_gpsd" = 1 ] && [ "$HAVE_GPSPIPE" = 1 ]; then
    poll_gps &
  else
    printf 'none' > /tmp/gps_fix
  fi
  local _gfix _gloc
  rd_raw /tmp/gps_fix; _gfix=$REPLY
  rd_raw /tmp/gps_locator; _gloc=$REPLY
  publish "system/gps/fix" "${_gfix:-none}"
  [ -n "$_gloc" ] && publish "system/gps/locator" "$_gloc"
}

# $1 = 1 for everything (start, after a command), else only what can change
# on its own. $2 = 1 to include the network block and the process scan, which
# run at the slower NET_TICKS cadence.
dump_slow () {
  local full=$1 net=$2
  [ "$full" = 1 ] && dump_static
  refresh_fwenv
  if [ "$full" = 1 ] || [ "$FWENV_RELOADED" = 1 ]; then dump_fwenv; fi
  publish_vpn_status
  dump_clkref
  if [ "$full" = 1 ] || [ "$net" = 1 ]; then dump_net; dump_procs; fi
}


do_sweep_stop () {
  echo 0 > "${debug_folder}adi,rx-fastlock-pincontrol-enable"
  cat "${folder}out_altvoltage0_RX_LO_frequency" > /dev/null
  echo 0 > "${folder}out_altvoltage0_RX_LO_fastlock_store"
  echo 0 > "${folder}out_altvoltage0_RX_LO_fastlock_recall"
}

do_sweep_start () {
  local FREQ_CENTRAL="$1" SPAN="$2"
  local FREQ_MINI=47000000 SR_MINI=2100000
  # SR wider than SPAN/8: only the inner 70% of each band is used, so step = SR*0.7
  # 8 * SR * 0.7 = SPAN  →  SR = SPAN * 5 / 28
  local SR=$(( SPAN * 5 / 28 ))
  [ "$SR" -lt "$SR_MINI" ] && SR=$SR_MINI
  # Centre-to-centre spacing between adjacent sub-bands
  local FREQ_STEP=$(( SR * 7 / 10 ))

  echo "manual" > "${folder}in_voltage0_gain_control_mode"
  publish_force "rx/gain_mode" "manual"
  echo 0 > "${folder}in_out_voltage_filter_fir_en"
  echo "$SR" > "${folder}in_voltage_sampling_frequency"
  echo $(( SR * 3 / 2 )) > "${folder}in_voltage_rf_bandwidth"

  local FREQ1=$(( FREQ_CENTRAL - 7 * FREQ_STEP / 2 ))
  if [ "$FREQ1" -lt "$FREQ_MINI" ]; then
    FREQ1=$FREQ_MINI
    FREQ_CENTRAL=$(( FREQ1 + 7 * FREQ_STEP / 2 ))
  fi

  local i FREQ
  for i in 0 1 2 3 4 5 6 7; do
    FREQ=$(( FREQ1 + i * FREQ_STEP ))
    echo "$FREQ" > "${folder}out_altvoltage0_RX_LO_frequency"
    echo "$i" > "${folder}out_altvoltage0_RX_LO_fastlock_store"
  done

  echo "$FREQ_CENTRAL" > "${folder}out_altvoltage0_RX_LO_frequency"
  echo 1 > "${debug_folder}adi,rx-fastlock-pincontrol-enable"
  echo 0 > "${folder}out_altvoltage0_RX_LO_fastlock_recall"

gpioset gpiochip0 63=0
gpioset gpiochip0 64=0
gpioset gpiochip0 65=0
  
}

# ============================================================
#  GPS HELPER
# ============================================================

poll_gps () {
  local raw fix="none" lat="" lon="" locator="" mode=""
  raw=$(timeout 3 gpspipe -w -n 15 2>/dev/null | grep -m1 '"class":"TPV"')
  if [ -n "$raw" ]; then
    # fields cut out with the shell's own regex matcher (this used to be three awk runs)
    [[ $raw =~ \"mode\":([0-9]+) ]] && mode=${BASH_REMATCH[1]}
    [[ $raw =~ \"lat\":([^,\}]+) ]] && lat=${BASH_REMATCH[1]}
    [[ $raw =~ \"lon\":([^,\}]+) ]] && lon=${BASH_REMATCH[1]}
    case "${mode:-0}" in
      3) fix="3D" ;;
      2) fix="2D" ;;
      *) fix="none" ;;
    esac
    if [ -n "$lat" ] && [ -n "$lon" ]; then
      # the locator cell is ~2.5 x 5 km: skip the awk run while the position
      # has not moved in the third decimal (~100 m)
      local _ll=""
      [[ $lat =~ ^(-?[0-9]+\.[0-9]{0,3}) ]] && _ll=${BASH_REMATCH[1]}
      [[ $lon =~ ^(-?[0-9]+\.[0-9]{0,3}) ]] && _ll="$_ll,${BASH_REMATCH[1]}"
      rd_raw /tmp/gps_ll
      if [ "$_ll" != "$REPLY" ] || [ ! -s /tmp/gps_locator ]; then
        printf '%s' "$_ll" > /tmp/gps_ll
        locator=$(awk -v la="$lat" -v lo="$lon" 'BEGIN {
          lo += 180; la += 90
          A = int(lo / 20);        B = int(la / 10)
          C = int((lo % 20) / 2);  D = int(la % 10)
          E = int((lo % 2) * 12);  F = int((la % 1) * 24)
          printf "%c%c%d%d%c%c", 65+A, 65+B, C, D, 97+E, 97+F
        }')
        printf '%s' "$locator" > /tmp/gps_locator
      fi
    fi
  fi
  printf '%s' "$fix" > /tmp/gps_fix
}

# ============================================================
#  MAIA-HTTPD REST HELPERS
# ============================================================

spectro_fps () {
  (
    local http_code
    http_code=$(curl -s -o /dev/null -w "%{http_code}" -X PATCH http://localhost/api/spectrometer \
      -H "Content-Type: application/json" \
      -d "{\"output_sampling_frequency\": $1}" 2>/dev/null)
    if [ "${http_code:-0}" -ge 200 ] && [ "${http_code:-0}" -lt 300 ]; then
      publish_force "spectro/fps" "$1"
    else
      publish_force "spectro/fps" "error:${http_code:-unreachable}"
    fi
  ) &
}

spectro_mode () {
  (
    local http_code
    http_code=$(curl -s -o /dev/null -w "%{http_code}" -X PATCH http://localhost/api/spectrometer \
      -H "Content-Type: application/json" \
      -d "{\"mode\": \"$1\"}" 2>/dev/null)
    if [ "${http_code:-0}" -ge 200 ] && [ "${http_code:-0}" -lt 300 ]; then
      publish_force "spectro/mode" "$1"
    else
      publish_force "spectro/mode" "error:${http_code:-unreachable}"
    fi
  ) &
}

ddc_design () {
  (
    local http_code
    http_code=$(curl -s -o /dev/null -w "%{http_code}" -X PUT http://localhost/api/ddc/design \
      -H "Content-Type: application/json" \
      -d "{\"passband_ripple\": 0.01, \"stopband_attenuation_db\": $2, \"decimation\": $1, \"stopband_one_over_f\": true, \"transition_bandwidth\": 0.05, \"frequency\": 0}" 2>/dev/null)
    if [ "${http_code:-0}" -ge 200 ] && [ "${http_code:-0}" -lt 300 ]; then
      publish_force "ddc/design" "$1/$2"
    else
      publish_force "ddc/design" "error:${http_code:-unreachable}"
    fi
  ) &
}

spectro_input () {
  (
    local http_code
    http_code=$(curl -s -o /dev/null -w "%{http_code}" -X PATCH http://localhost/api/spectrometer \
      -H "Content-Type: application/json" \
      -d "{\"input\": \"$1\"}" 2>/dev/null)
    if [ "${http_code:-0}" -ge 200 ] && [ "${http_code:-0}" -lt 300 ]; then
      publish_force "spectro/input" "$1"
    else
      publish_force "spectro/input" "error:${http_code:-unreachable}"
    fi
  ) &
}

# ============================================================
#  COMMAND PARSER
# ============================================================

parse_cmd () {
  local cmd="${1//cmd\//}"
  local val="$2"

  if [ "${rVMAP[$cmd]}" ]; then
    echo "${val}" > "${rVMAP[$cmd]}"
    publish_force "$cmd" "$(read_file "${rVMAP[$cmd]}")"
    [ "$cmd" = "main/freq_correction" ] && publish_force "system/xo_correction" "$(read_file "${folder}xo_correction")"
  else
    case $cmd in
    rx/rfinput)          /root/switch_rfinput.sh "rx${val}"; publish_force "rx/rfinput" "$(read_file "${debug_folder}adi,1rx-1tx-mode-use-rx-num")" ;;
    tx/rfoutput)         /root/switch_rfoutput.sh "tx${val}"; publish_force "tx/rfoutput" "$(read_file "${debug_folder}adi,1rx-1tx-mode-use-tx-num")" ;;
    
    rx/span | rx/sweep/span)
      local SPAN; SPAN=$(printf "%0.f" "$val")
      echo "$SPAN" > /tmp/sweep_span

      local current_frequency; current_frequency=$(cat /tmp/sweep_frequency 2>/dev/null)
      current_frequency=${current_frequency:-280000000}

      # Clamp to max sweep span (SR = SPAN*5/28 must not exceed AD9361 max ~61 MHz)
      local SPAN_MAX=344000000
      [ "$SPAN" -gt "$SPAN_MAX" ] && SPAN=$SPAN_MAX
      echo "$SPAN" > /tmp/sweep_span

      # Threshold: 43 MHz = 61 MHz × 0.70 — max usable single-band span with 15% edge trim
      if [ "$SPAN" -gt "43000000" ]; then
        spectro_input "AD9361"
        echo "1" > /tmp/sweep_on
        publish_force "rx/sweep/activate"  "1"
        publish_force "rx/sweep/engaged"   "1"
        do_sweep_start "$current_frequency" "$SPAN"
      else
        echo "0" > /tmp/sweep_on
        publish_force "rx/sweep/activate"  "0"
        publish_force "rx/sweep/engaged"   "0"
        do_sweep_stop
        if [ "$SPAN" -lt 2400000 ]; then
          local DEC=$(( (2400000 ) / SPAN ))
          [ "$DEC" -lt 4 ] && DEC=4
          local SR=$(( DEC * SPAN ))
          echo "$SR" > "${folder}in_voltage_sampling_frequency" 2>/dev/null
          echo "$SPAN" > "${folder}in_voltage_rf_bandwidth" 2>/dev/null
          publish_force "rx/sampling"   "$(read_file "${folder}in_voltage_sampling_frequency")"
          publish_force "rx/bandwidth"  "$(read_file "${folder}in_voltage_rf_bandwidth")"
          if [ "$DEC" -lt 20 ]; then
            ddc_design "$DEC" 65
          else
            ddc_design "$DEC" 45
          fi
          spectro_input "DDC"
        else
          spectro_input "AD9361"  
          echo "$SPAN" > "${folder}in_voltage_sampling_frequency" 2>/dev/null
          echo "$SPAN" > "${folder}in_voltage_rf_bandwidth" 2>/dev/null
          publish_force "rx/sampling"   "$(read_file "${folder}in_voltage_sampling_frequency")"
          publish_force "rx/bandwidth"  "$(read_file "${folder}in_voltage_rf_bandwidth")"
        fi
      fi
      publish_force "rx/span"       "$SPAN"
      publish_force "rx/sweep/span" "$SPAN"
      local cur_fps; cur_fps=$(cat /tmp/spectro_fps 2>/dev/null)
      if [ -n "$cur_fps" ]; then
        if [ "$(cat /tmp/sweep_on 2>/dev/null)" = "1" ]; then
          spectro_fps $(( cur_fps * 8 ))
        else
          spectro_fps "$cur_fps"
        fi
      fi
    ;;

    rx/frequency | rx/sweep/frequency)
      local FREQ; FREQ=$(printf "%0.f" "$val")
      echo "$FREQ" > /tmp/sweep_frequency
      
      local current_span; current_span=$(cat /tmp/sweep_span 2>/dev/null)
      current_span=${current_span:-2400000}
      local sweep_on; sweep_on=$(cat /tmp/sweep_on 2>/dev/null)
      sweep_on=${sweep_on:-0}

      if [ "$sweep_on" == "1" ] || [ "$current_span" -gt "43000000" ]; then
        echo "1" > /tmp/sweep_on
        publish_force "rx/sweep/engaged" "1"
        do_sweep_start "$FREQ" "$current_span"
      else
        echo "0" > /tmp/sweep_on
        publish_force "rx/sweep/engaged" "0"
        echo "$FREQ" > "${folder}out_altvoltage0_RX_LO_frequency"
      fi
      publish_force "rx/frequency" "$FREQ"
      publish_force "rx/sweep/frequency" "$FREQ"
    ;;

    rx/sweep/activate)
      local current_frequency; current_frequency=$(cat /tmp/sweep_frequency 2>/dev/null)
      current_frequency=${current_frequency:-280000000}
      local current_span; current_span=$(cat /tmp/sweep_span 2>/dev/null)
      current_span=${current_span:-2400000}

      if [ "$val" == "1" ]; then
        echo "1" > /tmp/sweep_on
        publish_force "rx/sweep/engaged" "1"
        do_sweep_start "$current_frequency" "$current_span"
      else
        echo "0" > /tmp/sweep_on
        publish_force "rx/sweep/engaged" "0"
        do_sweep_stop
      fi
      publish_force "rx/sweep/activate" "$val"
    ;;

    spectro/fps)
      echo "$val" > /tmp/spectro_fps
      spectro_fps "$val"
      publish_force "spectro/fps" "$val"
    ;;

    spectro/mode)
      spectro_mode "$val"
      publish_force "spectro/mode" "$val"
    ;;

    spectro/input)
      spectro_input "$val"
    ;;

    ddc/design)
      ddc_design $(echo "$val" | cut -d'/' -f1) $(echo "$val" | cut -d'/' -f2)
    ;;

    rx/loopback)
      echo "$val" > "${debug_folder}loopback" 2>/dev/null
      if [ "$val" = "2" ]; then
        killall -9 watchconsoletx.sh 2>/dev/null
        echo 0 > "${folder}out_altvoltage1_TX_LO_powerdown"
      else
        /root/watchconsoletx.sh &
      fi
      publish_force "rx/loopback" "$(read_file "${debug_folder}loopback")"
    ;;
    system/iqtape)
      if [ "$val" = "on" ]; then
        if pgrep -x iio_ws_proxy >/dev/null 2>&1; then
          killall iio_ws_proxy 2>/dev/null
          while pgrep -x iio_ws_proxy >/dev/null 2>&1; do sleep 0.1; done
        fi
        /usr/bin/iio_ws_proxy -1 &
        publish_force "system/iqtape" "on"
        publish_force "system/siggen" "on"
      else
        killall iio_ws_proxy 2>/dev/null
        publish_force "system/iqtape" "off"
        publish_force "system/siggen" "off"
      fi
    ;;
    system/siggen)
      if [ "$val" = "on" ]; then
        if pgrep -x iio_ws_proxy >/dev/null 2>&1; then
          killall iio_ws_proxy 2>/dev/null
          while pgrep -x iio_ws_proxy >/dev/null 2>&1; do sleep 0.1; done
        fi
        /usr/bin/iio_ws_proxy -l -T &
        publish_force "system/siggen" "on"
        publish_force "system/iqtape" "on"
      else
        killall iio_ws_proxy 2>/dev/null
        publish_force "system/siggen" "off"
        publish_force "system/iqtape" "off"
      fi
    ;;
    system/clkref/source)
      # dac_ref_sel (vctcxo_lock reg 0x0C, bits[1:0]) is software-selected —
      # the IP has no auto-classification of what's on the wire (see
      # vctcxo_lock.md). Only meaningful on boards with the IP (VCXO_BASE set).
      [ -n "$VCXO_BASE" ] || return
      local _sel
      case "$val" in
        10mhz) _sel=0 ;;
        pps)   _sel=1 ;;
        none)  _sel=3 ;;
        *) return ;;
      esac
      local _cur; _cur=$(devmem "$(( VCXO_BASE + 0x0C ))" 32 2>/dev/null)
      [[ "$_cur" =~ ^(0x)?[0-9a-fA-F]+$ ]] || _cur=0
      devmem "$(( VCXO_BASE + 0x0C ))" 32 "$(( (_cur & ~0x3) | _sel ))" >/dev/null 2>&1
      publish_force "system/clkref/source" "$val"
    ;;
    system/clkref/mode)
      # ADF4001 boards: auto | external | internal, stored in the u-boot
      # environment and applied by S22refclk (see /etc/refclk.conf)
      [ "$REFCLK_HW" = adf4001 ] || return
      case "$val" in
        auto|external|internal) ;;
        *) return ;;
      esac
      /etc/init.d/S22refclk set "$val" >/dev/null 2>&1
      env_dirty
      publish_force "system/clkref/mode" "$val"
    ;;
    system/reboot)
      if [ "$val" = "poweroff" ]; then poweroff; else reboot; fi
    ;;
    system/logrequest)
      ( dmesg 2>/dev/null | while IFS= read -r line; do
          /usr/bin/mosquitto_pub -i "tezuka_log" -t "state/system/log" -m "$line"
        done ) &
    ;;
    system/overclock_cap)
      (
        profiles=()
        while IFS= read -r f; do
          profiles+=("\"$(basename "$f")\"")
        done < <(find /boot/overclock -maxdepth 1 -type f 2>/dev/null | sort)
        json="[$(IFS=,; echo "${profiles[*]}")]"
        /usr/bin/mosquitto_pub -r -i "tezuka_oc" -t "state/system/overclock_cap" -m "$json"
      ) &
    ;;
    system/overclock)
      [[ "$val" =~ ^[a-zA-Z0-9_.+-]+$ ]] || return
      ( fw_setenv overclock_profile "$val" 2>/dev/null; env_dirty
        /usr/bin/mosquitto_pub -r -i "tezuka_oc" -t "state/system/overclock" -m "$val" ) &
    ;;
    vpn/enabled)
      if [ "$val" = "on" ]; then
        if [ ! -f "$WG_CONF" ]; then
          publish_force "vpn/enabled" "off"
          return
        fi
        { fw_setenv wireguard_enabled "1" 2>/dev/null; env_dirty; } &
        /etc/init.d/S51wireguard start
      else
        { fw_setenv wireguard_enabled "0" 2>/dev/null; env_dirty; } &
        /etc/init.d/S51wireguard stop
      fi
      publish_force "vpn/enabled" "$val"
      publish_vpn_status &
    ;;
    vpn/config)
      # Payload is base64 (never raw conf text) — the mosquitto_sub/read loop
      # that feeds parse_cmd is line-based, so a multi-line wg-quick conf
      # would otherwise be shredded. This topic is a one-shot write: the
      # decoded conf (private key included) is never echoed back to any
      # state/ topic — see publish_vpn_status's comment on why.
      [[ "$val" =~ ^[A-Za-z0-9+/=]+$ ]] || return
      local tmp="/tmp/wg0.conf.$$"
      echo "$val" | base64 -d > "$tmp" 2>/dev/null || { rm -f "$tmp"; return; }
      # Sanitize artifacts commonly produced by third-party config
      # exporters before handing this to wg-quick: CRLF line endings, and
      # a trailing comma left on a comma-separated value (e.g.
      # "AllowedIPs = 0.0.0.0/0," with nothing after it) — the latter
      # makes wg setconf's address parser choke on an empty token.
      sed -i -e $'s/\r$//' -e 's/[[:space:]]*,[[:space:]]*$//' "$tmp"
      grep -q '^\[Interface\]' "$tmp" || { rm -f "$tmp"; return; }
      install -D -m 600 -o root -g root "$tmp" "$WG_CONF"
      rm -f "$tmp"
      if [ "$(fw_printenv -n wireguard_enabled 2>/dev/null)" = "1" ]; then
        /etc/init.d/S51wireguard restart
      fi
      publish_vpn_status &
    ;;
    classifier/enabled)
      if [ "$val" = "on" ]; then
        { fw_setenv classifier_enabled "1" 2>/dev/null; env_dirty; } &
        /etc/init.d/S61classifier start
      else
        { fw_setenv classifier_enabled "0" 2>/dev/null; env_dirty; } &
        /etc/init.d/S61classifier stop
      fi
      publish_force "classifier/enabled" "$val"
    ;;
    classifier/templates)
      # Same one-shot base64-over-MQTT transport as vpn/config, for the
      # same reason: the mosquitto_sub/read dispatch loop is line-based
      # and templates.bin is binary. Not secret like a private key, so
      # (unlike vpn/config) this is fine to be readable at 644.
      [[ "$val" =~ ^[A-Za-z0-9+/=]+$ ]] || return
      local tmp="/tmp/templates.bin.$$"
      echo "$val" | base64 -d > "$tmp" 2>/dev/null || { rm -f "$tmp"; return; }
      # Sanity-check the header (magic "SCFT" + version 1) before
      # installing — classifier.c would just log and idle on a bad file,
      # but rejecting garbage here avoids overwriting a working template
      # set with a corrupt upload.
      [ "$(head -c4 "$tmp")" = "SCFT" ] || { rm -f "$tmp"; return; }
      install -D -m 644 -o root -g root "$tmp" "$CLASSIFIER_TEMPLATES"
      rm -f "$tmp"
      if [ "$(fw_printenv -n classifier_enabled 2>/dev/null)" = "1" ]; then
        /etc/init.d/S61classifier restart
      fi
    ;;
    bandplan/data)
      # Plain JSON text, not base64 — unlike vpn/config and
      # classifier/templates (binary/sensitive), a band-plan edit is
      # JSON.stringify() output with no embedded newlines, so it's safe
      # as a normal one-shot MQTT command payload. Only a light
      # structural check here (real JSON validation would need a parser
      # this rootfs doesn't carry) — malformed input just fails to load
      # client-side on the next fetch, it can't corrupt anything else.
      # No daemon restart needed either: S59bandplan's symlink means
      # maia-httpd reads this file straight off disk on every request.
      case "$val" in
        \[*\]) ;;
        *) return ;;
      esac
      printf '%s' "$val" > "$BANDPLAN_FILE"
    ;;
    operator/name)
      [[ "$val" =~ ^[a-zA-Z0-9\ ._-]*$ ]] || return
      { fw_setenv operator_name "$val" 2>/dev/null; env_dirty; } &
      publish_force "operator/name" "$val"
    ;;
    operator/callsign)
      # No "/" — it's a topic-level separator and this gets embedded in
      # pluto/<callsign>/... topics.
      [[ "$val" =~ ^[a-zA-Z0-9_-]*$ ]] || return
      { fw_setenv call "$val" 2>/dev/null; env_dirty; } &
      publish_force "operator/callsign" "$val"
    ;;
    operator/locator)
      [[ "$val" =~ ^[a-zA-Z0-9]*$ ]] || return
      { fw_setenv locator "$val" 2>/dev/null; env_dirty; } &
      publish_force "operator/locator" "$val"
    ;;
    gpio/*)
      local led="${cmd#gpio/}"
      [[ "$led" =~ ^[A-Za-z0-9_:.-]+$ ]] || return
      [ -d "/sys/class/leds/$led" ] || return
      if [ "$val" = "1" ]; then
        echo "$(read_file "/sys/class/leds/$led/max_brightness")" > "/sys/class/leds/$led/brightness" 2>/dev/null
      else
        echo 0 > "/sys/class/leds/$led/brightness" 2>/dev/null
      fi
      publish_force "gpio/$led" "$(led_state "$led")"
    ;;
    system/getdebugiio)
      (
        while IFS= read -r filepath; do
          fname=$(basename "$filepath")
          fval=$(timeout 1 cat "$filepath" 2>/dev/null)
          /usr/bin/mosquitto_pub -i "tezuka_dbg" \
            -t "state/system/debugiio/$fname" -m "$fval"
        done < <(find "${debug_folder}" -maxdepth 1 -type f 2>/dev/null | sort)
      ) &
    ;;
    system/getenv)
      if [[ "$val" == "all" ]]; then
        (
          n=0; cur_name=""; cur_val=""
          while IFS= read -r line; do
            if [[ "$line" == *=* ]] && [[ "${line%%=*}" =~ ^[a-zA-Z0-9_]+$ ]]; then
              if [[ -n "$cur_name" ]]; then
                /usr/bin/mosquitto_pub -r -i "tezuka_env" \
                  -t "state/system/env/$cur_name" -m "$cur_val"
                (( n++ ))
              fi
              cur_name="${line%%=*}"
              cur_val="${line#*=}"
            elif [[ -n "$cur_name" ]]; then
              cur_val+=$'\n'"$line"
            fi
          done < <(fw_printenv 2>/dev/null)
          if [[ -n "$cur_name" ]]; then
            /usr/bin/mosquitto_pub -r -i "tezuka_env" \
              -t "state/system/env/$cur_name" -m "$cur_val"
            (( n++ ))
          fi
          /usr/bin/mosquitto_pub -r -i "tezuka_env" -t "state/system/env_count" -m "$n"
        ) &
      else
        [[ "$val" =~ ^[a-zA-Z0-9_]+$ ]] || return
        ( result=$(fw_printenv "$val" 2>/dev/null)
          /usr/bin/mosquitto_pub -r -i "tezuka_env" \
            -t "state/system/env/$val" -m "${result#*=}" ) &
      fi
    ;;
    system/setenv/*)
      local param="${cmd#system/setenv/}"
      [[ "$param" =~ ^[a-zA-Z0-9_]+$ ]] || return
      ( fw_setenv "$param" "$val" 2>/dev/null; env_dirty
        result=$(fw_printenv "$param" 2>/dev/null)
        /usr/bin/mosquitto_pub -r -i "tezuka_env" \
          -t "state/system/env/$param" -m "${result#*=}" ) &
    ;;
    system/kalibrate/scan)
      (
        KID="tezuka_kal_$$"
        kpub()  { /usr/bin/mosquitto_pub    -i "$KID" -t "state/system/kalibrate/$1" -m "$2"; }
        kpub_r(){ /usr/bin/mosquitto_pub -r -i "$KID" -t "state/system/kalibrate/$1" -m "$2"; }
        kpub_r "status" "scanning"
        echo "$XO_BASE" > "${folder}xo_correction" 2>/dev/null
        cur_gain=$(awk '{print int($1)}' "${folder}in_voltage0_hardwaregain" 2>/dev/null)
        json="["; first=1
        while IFS= read -r line; do
          kpub "log" "$line"
          if [[ "$line" =~ chan:[[:space:]]*([0-9]+)[[:space:]]*\(([0-9.]+)MHz.*power:[[:space:]]*([-0-9.]+) ]]; then
            [ "$first" -eq 0 ] && json+=","
            json+="{\"chan\":${BASH_REMATCH[1]},\"freq\":${BASH_REMATCH[2]},\"power\":${BASH_REMATCH[3]}}"
            first=0
          fi
        done < <(kal -s "$val" ${cur_gain:+-g "$cur_gain"} 2>&1)
        if [ "$first" -eq 1 ]; then
          kpub_r "status" "error"
        else
          json+="]"
          kpub_r "channels" "$json"
          kpub_r "status" "done"
        fi
      ) &
    ;;
    system/kalibrate/run)
      (
        KID="tezuka_kal_$$"
        kpub()  { /usr/bin/mosquitto_pub    -i "$KID" -t "state/system/kalibrate/$1" -m "$2"; }
        kpub_r(){ /usr/bin/mosquitto_pub -r -i "$KID" -t "state/system/kalibrate/$1" -m "$2"; }
        kpub_r "status" "calibrating"
        echo "$XO_BASE" > "${folder}xo_correction" 2>/dev/null
        cur_gain=$(awk '{print int($1)}' "${folder}in_voltage0_hardwaregain" 2>/dev/null)
        ppm=""; ppb=""
        while IFS= read -r line; do
          kpub "log" "$line"
          if [[ "$line" =~ [Ee]rror:[[:space:]]*([-0-9.]+)[[:space:]]ppm[[:space:]]*\(([-0-9.]+)[[:space:]]ppb\) ]]; then
            ppm="${BASH_REMATCH[1]}"
            ppb="${BASH_REMATCH[2]}"
          fi
        done < <(kal -c "$val" ${cur_gain:+-g "$cur_gain"} 2>&1)
        if [ -n "$ppm" ]; then
          new_xo=$(awk "BEGIN{printf \"%d\", $XO_BASE + $XO_BASE * $ppm / 1000000}")
          echo "$new_xo" > "${folder}xo_correction" 2>/dev/null
          actual_xo=$(<"${folder}xo_correction" 2>/dev/null)
          /usr/bin/mosquitto_pub -r -i "$KID" -t "state/main/freq_correction" -m "${actual_xo:-$new_xo}"
          /usr/bin/mosquitto_pub -r -i "$KID" -t "state/system/xo_correction" -m "${actual_xo:-$new_xo}"
          kpub_r "result_ppm" "$ppm"
          kpub_r "result_ppb" "$ppb"
          kpub_r "status" "done"
        else
          kpub_r "status" "error"
        fi
      ) &
    ;;
    esac
  fi
}

# ============================================================
#  SAMPLER
# ============================================================

FLUSH_FLAG=/tmp/api_controller.flush
SLOW_TICKS=5        # bash-side values: every 5 cycles (10 s)
NET_TICKS=6         # network block, process scan, GPS: every 6th of those (60 s)
RESEND_TICKS=30     # re-send every retained topic once a minute (30 cycles)

# What the awk sampler publishes as-is: kind, tier, topic, file. Kinds: r =
# the file as it is, h = empty -> n/a, f = first line only, l = LED (brightness
# > 0 -> 1). Tier 0 is read every cycle, tier 1 (settings that only change when
# somebody sets them; a command forces a read) every SLOW_TICKS cycles, and
# tier 2 (capability lists, buffer sizes, hostname) every 6th of those.
SAMPLER_CFG=/tmp/api_controller.watch
{
  for K in "${!VMAP[@]}"; do
    case ${VMAP[$K]} in
      rx/rssi|rx/gain|tx/gain) _t=0 ;;
      *) _t=1 ;;
    esac
    printf 'r\t%s\t%s\t%s\n' "$_t" "${VMAP[$K]}" "$K"
  done
  for K in "${!cVMAP[@]}"; do printf 'r\t2\t%s\t%s\n' "${cVMAP[$K]}" "$K"; done
  printf 'r\t1\t%s\t%s\n' system/xo_correction "${folder}xo_correction"
  printf 'r\t2\t%s\t%s\n' rx/buffer_size "${adc_folder}buffer/length"
  printf 'r\t2\t%s\t%s\n' tx/buffer_size "${dds_folder}buffer/length"
  printf 'f\t2\t%s\t%s\n' main/fir_config "${folder}filter_fir_config"
  printf 'h\t2\t%s\t%s\n' net/hostname /proc/sys/kernel/hostname
  for _l in /sys/class/leds/*/; do
    [ -d "$_l" ] || continue
    _n=${_l%/}; printf 'l\t0\tgpio/%s\t%sbrightness\n' "${_n##*/}" "$_l"
  done
} > "$SAMPLER_CFG"
unset _l _n _t

# debugfs folders with a direct_reg_access (the sampler checks every time that
# the file is there, so it recovers when the IIO drivers are reloaded)
_dbg=$debug_folder; _adcdbg=$adc_debug_folder; _ddsdbg=$dds_debug_folder
_xadc=$xadc_folder
# ADF4001 reference lines (PlutoSky R2): read in the sampler, one gpioget per slow cycle
SAMPLER_REFCLK=""; _refchip=""; _refoffs=""
if [ -z "$VCXO_BASE" ] && [ "$REFCLK_HW" = adf4001 ]; then
  SAMPLER_REFCLK=1; _refchip=$REFCLK_CHIP
  _b=${REFCLK_EMIO_BASE:-54}
  _refoffs="$(( _b + ${REFCLK_I_PRESENT:-33} )) $(( _b + ${REFCLK_I_CP:-35} )) $(( _b + ${REFCLK_I_LOCK:-52} )) $(( _b + ${REFCLK_I_STATE:-53} )) $(( _b + ${REFCLK_I_STATE:-53} + 1 ))"
  for _i in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    _refoffs="$_refoffs $(( _b + ${REFCLK_I_COUNT:-36} + _i ))"
  done
  unset _b _i
fi
_ser=""; [ -n "$SERIAL_FD" ] && _ser="/dev/fd/$SERIAL_FD"

read -r -d '' SAMPLER_AWK <<'AWKEOF'
# Sampler for the values that change every few seconds. One long-lived awk
# process replaces what used to be ~2400 lines of interpreted bash per cycle.
# Input lines on stdin: "tick" (sample now), "flush" (forget what was
# published, so the next tick re-sends everything).  Output: "state/<topic>\t<value>"
# lines for mqtt_pubd, and only for topics whose value changed (plus a full
# re-send every HB_TICKS ticks, so a restarted broker gets its retained topics back).
function rdf(p,   l, v, n, r) {
  r = (getline l < p)
  if (r < 0) { close(p); return "n/a" }
  v = ""; n = 0
  while (r > 0) { v = (n ? v "\n" l : l); n++; r = (getline l < p) }
  close(p)
  return v
}
function out(t, v) {
  printf "state/%s\t%s\n", t, v
  ob += length(t) + length(v) + 8
  if (ob > 500) { fflush(); ob = 0 }
}
function emit(t, v) {
  v = v ""
  if ((t in last) && last[t] == v) return
  last[t] = v
  out(t, v)
  if (serial != "") printf "%s %s\n", t, v > serial
}
function wr(p, v) { printf "%s\n", v > p; close(p) }
function wok(p,   l, r) { r = (getline l < p); close(p); return r >= 0 }
# the debugfs files vanish when the FPGA image or the IIO drivers are reloaded,
# and awk exits when it cannot open a file for writing, so check first
function regread(dbg, addr,   p, l, r) {
  if (dbg == "") return ""
  p = dbg "direct_reg_access"
  if (!wok(p)) return ""
  printf "%s\n", addr > p; close(p)
  r = (getline l < p); close(p)
  return (r > 0) ? l : ""
}
function bit(v, n,   p) { p = 1; while (n-- > 0) p *= 2; return int((v + 0) / p) % 2 }
function num(x) { return sprintf("%.0f", x) }

BEGIN {
  FS = "\t"
  nw = 0
  while ((getline line < cfg) > 0) {
    split(line, a, "\t"); nw++; wk[nw] = a[1]; wi[nw] = a[2]; wt[nw] = a[3]; wp[nw] = a[4]
  }
  close(cfg)
  if (hb_ticks == "") hb_ticks = 30
  if (slow_ticks == "") slow_ticks = 5
  nt = -1
}

$0 == "flush" { fl = 1; next }
index($0, "refclk ") == 1 { split($0, rc, " "); rmode = rc[2]; rsrc = rc[3]; next }
$0 != "tick" { next }

{
  # leave when the script that started us is gone
  if ((getline l < ("/proc/" mainpid "/stat")) < 0) exit
  close("/proc/" mainpid "/stat")
  nt++
  all = 0
  if (fl) { delete last; fl = 0; all = 1 }
  slow = (all || nt % slow_ticks == 0)
  slow2 = (all || nt % (slow_ticks * 6) == 0)

  # files published as they are (tier 1 every slow_ticks cycles, tier 2 every 6th of those)
  for (i = 1; i <= nw; i++) {
    if (wi[i] == 1 && !slow) continue
    if (wi[i] == 2 && !slow2) continue
    v = rdf(wp[i])
    if (wk[i] == "h") { if (v == "") v = "n/a" }
    else if (wk[i] == "f") { if (v != "n/a") { j = index(v, "\n"); if (j) v = substr(v, 1, j - 1) } }
    else if (wk[i] == "l") v = (v != "n/a" && v + 0 > 0) ? 1 : 0
    emit(wt[i], v)
  }

  # sweep state, from live signals only, never from /tmp/sweep_on itself (that
  # latches: a high rate once set it to 1, and changing the rate back down
  # through cmd/rx/sampling does not touch the file)
  if (slow) {
  hw = rdf(dbgdir "adi,rx-fastlock-pincontrol-enable"); if (hw == "n/a") hw = ""
  sf = rdf("/tmp/sweep_frequency"); if (sf == "n/a") sf = ""
  ss = rdf("/tmp/sweep_span"); if (ss == "n/a") ss = ""
  hsr = rdf(folder "in_voltage_sampling_frequency")
  if (hw == "1" || (hsr != "n/a" && hsr + 0 > 43000000)) {
    emit("rx/sweep/engaged", 1); emit("rx/sweep/activate", 1); wr("/tmp/sweep_on", "1")
  } else {
    emit("rx/sweep/engaged", 0); emit("rx/sweep/activate", 0); wr("/tmp/sweep_on", "0")
    # single-band mode: keep sweep_span in step with the hardware rate
    if (ss + 0 >= 2400000 && hsr != "n/a" && hsr != "" && hsr + 0 >= 2400000) { ss = hsr; wr("/tmp/sweep_span", hsr) }
  }
  emit("rx/sweep/frequency", (sf == "" ? 0 : sf))
  emit("rx/span", (ss == "" ? 0 : ss))
  emit("rx/sweep/span", (ss == "" ? 0 : ss))
  }

  v = regread(dbg, "0x5E"); emit("rx/overload", bit(v, 0))
  v = regread(dbg, "0x5F"); emit("tx/overload", (int((v + 0) / 4) % 32 != 0) ? 1 : 0)

  # cpu load, smoothed
  getline l < "/proc/stat"; close("/proc/stat")
  split(l, c, " ")
  tot = c[2] + c[3] + c[4] + c[5] + c[6] + c[7] + c[8]
  wrk = tot - c[5] - c[6]
  if (ptot > 0) {
    dt = tot - ptot; dw = wrk - pwrk; cs = 0
    if (dt > 0) cs = int(dw * 100 / dt)
    if (cs > 100) cs = 100
    ema = int((ema * 7 + cs * 3) / 10)
    emit("main/cpu", ema)
  }
  ptot = tot; pwrk = wrk

  if (slow) {
  mt = 1; ma = 1
  while ((getline l < "/proc/meminfo") > 0) {
    split(l, m, " ")
    if (m[1] == "MemTotal:") { if (m[2] + 0 > 0) mt = m[2] }
    else if (m[1] == "MemAvailable:") { ma = m[2]; break }
  }
  close("/proc/meminfo")
  emit("main/mem", int((mt - ma) * 100 / mt))

  v = rdf(folder "in_temp0_input")
  if (v != "n/a") emit("main/temp", int(v / 1000))
  v = rdf(xadc "in_temp0_input")
  if (v == "n/a" && xadc != "" && xadc != "/") {
    xr = rdf(xadc "in_temp0_raw"); xo = rdf(xadc "in_temp0_offset")
    if (xr != "n/a") v = (xr + xo) * 123
  }
  if (v != "n/a") emit("main/fpga_temp", int(v / 1000) - 20)
  }

  getline l < "/proc/uptime"; close("/proc/uptime")
  split(l, u, " "); j = index(u[1], "."); emit("main/uptime", j ? substr(u[1], 1, j - 1) : u[1])

  # DMA interrupt counts: sum of the numeric fields on the 7c42 (tx) and 7c40 (rx) lines
  htx = 0; hrx = 0
  while ((getline l < "/proc/interrupts") > 0) {
    if (!index(l, "7c4")) continue
    if (index(l, "7c42")) w = 1; else if (index(l, "7c40")) w = 2; else continue
    n = split(l, f, " "); s = 0
    for (j = 2; j <= n; j++) if (f[j] ~ /^[0-9]+$/) s += f[j]
    if (w == 1) { if (!htx) { htx = 1; txn = s } } else { if (!hrx) { hrx = 1; rxn = s } }
  }
  close("/proc/interrupts")

  txr = 0
  if (htx && txp > 0) { txr = int((txn - txp) / 2); emit("tx/dma_transfer", num(txr)) }
  if (htx) txp = txn
  v = (txr > 0) ? regread(ddsdbg, "0x80000088") : ""
  if (v != "" && bit(v, 2) && txr > 0) { emit("tx/underflow", 1); if (wok(ddsdbg "direct_reg_access")) wr(ddsdbg "direct_reg_access", "0x80000088 " v) }
  else emit("tx/underflow", 0)

  rxr = 0
  if (hrx && rxp > 0) { rxr = int((rxn - rxp) / 2); emit("rx/dma_transfer", num(rxr)) }
  if (hrx) rxp = rxn
  v = (rxr > 0) ? regread(adcdbg, "0x80000088") : ""
  if (v != "" && bit(v, 2) && rxr > 0) { emit("rx/underflow", 1); if (wok(adcdbg "direct_reg_access")) wr(adcdbg "direct_reg_access", "0x80000088 " v) }
  else emit("rx/underflow", 0)

  # byte counters of the IQ interface and usb0 (fields 2 and 10 of their line)
  hi = 0; hu = 0
  while ((getline l < "/proc/net/dev") > 0) {
    split(l, f, " ")
    if (!hi && index(f[1], iqif ":") == 1) { hi = 1; irx = f[2]; itx = f[10] }
    else if (!hu && index(f[1], "usb0:") == 1) { hu = 1; urx = f[2]; utx = f[10] }
    if (hi && hu) break
  }
  close("/proc/net/dev")
  if (hi) {
    if (iinit) { emit("rx/rate", num(int((irx - irxp) / 2))); emit("tx/rate", num(int((itx - itxp) / 2))) }
    irxp = irx; itxp = itx; iinit = 1
  }
  if (hu) {
    if (uinit) { emit("usb/rx_rate", num(int((urx - urxp) / 2))); emit("usb/tx_rate", num(int((utx - utxp) / 2))) }
    urxp = urx; utxp = utx; uinit = 1
  }

  # ADF4001 reference: one gpioget for every line (present, charge pump, lock,
  # state, and the 16-bit frequency counter), on slow cycles
  if (slow && refchip != "" && rmode != "") {
    cmd = "gpioget " refchip " " refoffs " 2>/dev/null"
    vals = ""; r = (cmd | getline vals); close(cmd)
    if (r > 0 && split(vals, g, " ") == 21) {
      emit("system/clkref/hw", "adf4001"); emit("system/clkref/mode", rmode)
      emit("system/clkref/present", g[1]); emit("system/clkref/lock", g[3]); emit("system/clkref/cp", g[2])
      st = g[4] g[5]
      emit("system/clkref/state", st == "00" ? "absent" : st == "10" ? "acquire" : st == "01" ? "locked" : st == "11" ? "recheck" : "unknown")
      cnt = 0; w = 1
      for (j = 6; j <= 21; j++) { cnt += g[j] * w; w *= 2 }
      emit("system/clkref/count", cnt)
      if (g[1] == 1) { emit("system/clkref/source", "10mhz"); emit("system/clkref/frequency", refnom) }
      else { emit("system/clkref/source", "none"); emit("system/clkref/frequency", "n/a") }
      emit("system/clkref/correction", "n/a")
    } else {
      # lines unreadable: what u-boot says, no lock detect
      emit("system/clkref/source", rsrc)
      emit("system/clkref/lock", rsrc == "external" ? 0 : 1)
      emit("system/clkref/frequency", "n/a"); emit("system/clkref/correction", "n/a")
    }
  }

  if (nt % hb_ticks == hb_ticks - 1) for (t in last) out(t, last[t])
  fflush(); ob = 0
}
AWKEOF

# ticks go to the sampler on fd 7; its stdout is the mqtt_pubd FIFO. If it ever
# dies (it should not), the main loop starts it again.
start_sampler () {
  exec 7> >(exec awk -v cfg="$SAMPLER_CFG" -v mainpid=$$ -v folder="$folder" -v xadc="$_xadc" \
    -v dbgdir="$debug_folder" -v dbg="$_dbg" -v adcdbg="$_adcdbg" -v ddsdbg="$_ddsdbg" \
    -v iqif="eth0" -v serial="$_ser" -v hb_ticks="$RESEND_TICKS" -v slow_ticks="$SLOW_TICKS" \
    -v refchip="$_refchip" -v refoffs="$_refoffs" -v refnom="${REFCLK_NOMINAL_HZ:-10000000}" "$SAMPLER_AWK" >&4)
  SAMPLER_PID=$!
}
trap : PIPE
start_sampler

# a pipe nothing ever writes to: "read -t 2" on it is the 2 s sleep without a fork
IDLE_FIFO=/tmp/api_controller.idle
rm -f "$IDLE_FIFO"; mkfifo "$IDLE_FIFO"; exec 9<>"$IDLE_FIFO"; rm -f "$IDLE_FIFO"

# ============================================================
#  MAIN LOOP
# ============================================================

# Subscribe to commands — reconnects automatically on broker disconnect
(
  exec 7>&- 9>&-    # not ours: the sampler must see EOF when the main loop is gone
  while true; do
    /usr/bin/mosquitto_sub -v -i "tezuka_sub" -t "cmd/#" 2>/dev/null \
      | while read -r incoming_topic incoming_payload; do
          parse_cmd "$incoming_topic" "$incoming_payload"
          : > "$FLUSH_FLAG"
        done
    sleep 2
  done
) &

# Every 2 s: tell the sampler to sample, and look at the slow values every
# SLOW_TICKS cycles. A command (flag file), or a write of the u-boot environment
# (env_dirty marker), brings that forward to the next cycle.
_n=0; _slow=0; _respawn=0
while true; do
  _full=0
  if [ ! -d "/proc/$SAMPLER_PID" ] && [ $(( _n - _respawn )) -ge 5 ]; then
    start_sampler; _respawn=$_n
  fi
  if [ -e "$FLUSH_FLAG" ]; then
    rm -f "$FLUSH_FLAG"
    echo flush >&7
    CACHE=(); _full=1
  fi
  if [ $(( _n % SLOW_TICKS )) -eq 0 ] || [ "$_full" = 1 ] || [ -e "$FWENV_DIRTY" ]; then
    [ "$_n" -eq 0 ] && _full=1
    dump_slow "$_full" $(( _slow % NET_TICKS == 0 ? 1 : 0 ))
    _slow=$(( _slow + 1 ))
  fi
  echo tick >&7
  _n=$(( _n + 1 ))
  if [ $(( _n % RESEND_TICKS )) -eq 0 ]; then
    for _k in "${!CACHE[@]}"; do mqtt_publish "$_k" "${CACHE[$_k]}"; done
  fi
  read -r -t 2 -u 9 _ || true
done
