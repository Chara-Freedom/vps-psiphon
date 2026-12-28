#!/usr/bin/env bash
# vps-psiphon — Psiphon egress for an xray/remnawave node.
#
#   bash <(curl -fsSL https://raw.githubusercontent.com/Chara-Freedom/vps-psiphon/main/psiphon_install.sh)
#
# A run installs afresh, with the flags it is given and the defaults: it keeps nothing
# from an earlier install. `vps-psiphon update [--force]` is what keeps: it runs the
# latest release with --update, which takes every setting from the last install.
#
# The tunnel runs as a container on the host's network, and an instance gives xray one
# path into it. By default that is the packet path: a tun device xray sends into by
# binding a connection to the device's address. With --socks it is a SOCKS5 on a
# host-private address instead. Psiphon's servers close a SOCKS connection after 30 s
# without a byte, and a model working on a hard task can stay silent longer; the packet
# path has no such cut. The SOCKS5 in turn can run over several tunnels at once and needs
# neither a tun device nor xray on the host's network. systemd owns the lifecycle, and a watchdog rotates the tunnel
# when the exit stops being usable.
#
# Installs, for the first instance (--instance N adds -N to every name below: each
# instance is a separate tunnel with its own files, units and CLI):
#   /etc/default/vps-psiphon                    parameters
#   /usr/local/sbin/vps-psiphon-run             container launcher (systemd ExecStart);
#                                               without --socks brings up the tun device
#                                               vps-psiphon, 10.9.N.2 and fd00:10:9:N::2,
#                                               and its rules
#   /usr/local/sbin/vps-psiphon-watchdog        liveness + burned-exit detector
#   /usr/local/sbin/vps-psiphon-gemini-check    asks Gemini itself whether it serves the exit
#   /usr/local/sbin/vps-psiphon-youtube-check   with --impersonate-youtube: asks YouTube
#                                               whether a browser is sent to its captcha
#   /usr/local/sbin/vps-psiphon-advance-region  walks REGION_POOL on each rotation
#   /usr/local/sbin/vps-psiphon                 management CLI
#   /etc/systemd/system/vps-psiphon.service, vps-psiphon-watchdog.{service,timer}
#   /opt/vps-psiphon/config                     psiphon's own config and server list
#   /opt/vps-psiphon/curl-impersonate           with --impersonate-youtube or
#                                               --impersonate-gemini: a browser build of curl
#   /var/log/vps-psiphon-watchdog.log           watchdog journal
#   /var/lib/vps-psiphon-watchdog.state         watchdog counters
#   /var/lib/vps-psiphon-watchdog.seen          the last tunnel the watchdog logged
#
# `vps-psiphon uninstall` removes all of those, the tun device and its rules, the
# container, the image and itself.
set -euo pipefail

VERSION=2.7
IMAGE="${IMAGE:-swarupsengupta2007/psiphon:latest}"
INSTANCE=1
# The one path of this instance, packet or socks. Empty until it is settled below: from
# a flag, from the last install, or packet for a new one.
MODE=""
# Chosen after preflight: the default address exists only once docker is running.
BIND="${BIND:-}"

EGRESS_REGION="${EGRESS_REGION:-}"
REGION_POOL=""; REGION_POOL_SET=0
DEVICE_REGION="${DEVICE_REGION:-}"
WATCHDOG=1
PUBLISH_HTTP=1
# Where Google withholds service, plus CN, which blocks Google itself. Checked first
# and in every mode; a false positive costs one rotation.
DENY_REGIONS_DEFAULT="RU BY IR SY CU KP CN VE"
DENY_REGIONS=""; DENY_REGIONS_SET=0
BULK_TEST_MB=""; BULK_TEST_SET=0
TUNNEL_POOL=""; TUNNEL_POOL_SET=0
IMPERSONATE_YOUTUBE=0; IMPERSONATE_YOUTUBE_SET=0
IMPERSONATE_GEMINI=0; IMPERSONATE_GEMINI_SET=0
SEEK_GL_RU=0; SEEK_GL_RU_SET=0
IGNORE_GOOGLE=0; IGNORE_GOOGLE_SET=0
# Slow checks in a row that rotate a tunnel; --turbo makes it 1.
FAIL_THRESHOLD=2
WATCHDOG_SET=0
MIN_THROUGHPUT=""
UPDATE=0

# Ports asked for explicitly are honoured or refused, never silently moved.
SOCKS_PORT_SET=0
HTTP_PORT_SET=0
PUBLISH_HTTP_SET=0

usage() {
  cat <<U
psiphon_install.sh $VERSION [options]
A run installs afresh, with these flags and the defaults; it keeps nothing from an
earlier install. To update and keep the settings: vps-psiphon update [--force].
  --packet             xray reaches the tunnel by the packet path: a tun device it
                       binds its connections to. The default. A connection may stay
                       silent as long as a model thinks. Always one tunnel. Needs
                       xray on the host's network and Linux 5.7+.
  --socks              xray reaches the tunnel through a SOCKS5 instead. Can run over
                       several tunnels (--tunnel-pool) and needs neither of those
                       two. Psiphon's servers close a connection silent for 30 s,
                       which breaks off a long answer of a model.
  --region CC[,CC…]    egress country (ISO 3166-1 alpha-2). Empty = auto, the
                       fastest server in any country. Several, comma-separated,
                       form a POOL: every rotation advances to the next country,
                       widening the server choice while keeping the exit inside a
                       set you chose — unlike auto, which may land on another
                       continent. Available at the time of writing: AT AU BE BR
                       CA CH CZ DE DK ES FR GB ID IE IN IT JP NL NO PL RS SE SG US
  --device-region CC   region the client reports. Cosmetic — the server decides
                       by GeoIP. Default: autodetected from this host.
  --instance N         which tunnel on this host, 1-99, default 1. Each instance is
                       a separate tunnel with its own exit, watchdog and CLI; N > 1
                       adds -N to every name (vps-psiphon-2, its units and files),
                       and its ports default to 1080+N-1 and 8080+N-1. Each has its
                       own exit: one for Gemini, another for YouTube.
  --socks-port N       with --socks: SOCKS5 port for xray, default 1080. Refused if
                       taken — xray's outbound names this port, so it is never moved.
  --http-port N        with --socks: HTTP proxy port, default 8080. Nothing here
                       consumes it, so a taken default moves to the next free port; a
                       port you name explicitly is refused instead.
  --no-http            with --socks: do not run the HTTP proxy
  --deny-regions 'CC…' countries the exit must never be in, space or comma
                       separated. Default: RU BY IR SY CU KP CN VE. Checked
                       before anything else, except with --seek-gl-ru and
                       --ignore-google. Empty disables it.
  --bulk-test-mb N     size of the watchdog's throughput download, MB, default 2:
                       about 18 GB a month through the tunnel. 0 turns the check
                       for a slow tunnel off, at no extra traffic — for a host with
                       metered or scarce traffic. Every other check stays.
  --tunnel-pool N      with --socks: tunnels this instance keeps open at once, 1-32,
                       default 1 (Psiphon's TunnelPoolSize), all in one country. New
                       connections spread over them, which divides a heavy load; one
                       user may then leave from several addresses at once. The watchdog
                       judges every tunnel; a rotation restarts them all.
  --impersonate-youtube
                       install curl-impersonate and let the watchdog open the page
                       of a current YouTube video with a browser's TLS handshake.
                       Google can send a browser on an exit to its captcha on
                       www.google.com/sorry; a redirect there rotates at once.
  --impersonate-gemini install curl-impersonate and let the Gemini check send its
                       page request and its message with a browser's TLS
                       handshake. Google can flag an exit for browsers alone and
                       send them to a captcha; a redirect of the page to it then
                       rotates at once. For a node whose Gemini leaves through
                       this tunnel while www.google.com does not — there that
                       captcha cannot be solved.
  --seek-gl-ru         look for an exit Google places in Russia ("GL":"RU") and
                       keep it: any other verdict rotates at once. For a tunnel
                       that carries YouTube alone — Gemini refuses such exits, so
                       it is not asked. Best with --impersonate-youtube, so that
                       an exit whose YouTube sends browsers to the captcha is
                       rotated too.
  --ignore-google      do not judge the exit by what Google thinks of it: neither
                       the country Google places it in nor Gemini's refusal rotates.
                       A dead, stalled or slow tunnel still does. For a tunnel that
                       is not meant for Google's services.
  --turbo              rotate a slow tunnel at its first slow check instead of the
                       second in a row, five minutes later. Every other failure
                       rotates at the first anyway. The price: about half of the
                       slow tunnels would have recovered by the second check.
  --bind ADDR          with --socks: host address the SOCKS5 and HTTP proxies
                       listen on. Default: the docker0 gateway (usually
                       172.17.0.1), which both the host and containers on the
                       default bridge reach. It must be
                       the first IPv4 address of its interface: Psiphon listens on
                       an interface's first address. Any address is accepted, a
                       public one included; its access control is then yours.
  --bind-loopback      with --socks: listen on 127.0.0.1 instead: narrower —
                       containers on the default bridge cannot reach it. Neither default is
                       reachable from outside.
  --image REF          container image, default swarupsengupta2007/psiphon:latest
  --no-watchdog        run without the watchdog: its timer is stopped and disabled,
                       on a reinstall too. The settings only the watchdog acts on
                       are refused with it: --impersonate-youtube,
                       --impersonate-gemini, --deny-regions, --bulk-test-mb,
                       --seek-gl-ru, --ignore-google, --turbo
  --update             reinstall this instance with every setting its last install
                       stored: the flags given then, the pool's current country and
                       the values edited in /etc/default/vps-psiphon. What
                       vps-psiphon update runs; takes no other flag but --instance —
                       and, over an install older than 2.0, --packet or --socks:
                       those had both paths, and which one to keep is your choice
U
}

SEEN_FLAGS=""
while [ $# -gt 0 ]; do
  SEEN_FLAGS="$SEEN_FLAGS $1 "
  case "$1" in
    --region)
      REGION_POOL="$(printf '%s' "${2:-}" | tr ',' ' ' | tr -s ' ' | sed 's/^ //; s/ $//')"
      EGRESS_REGION="${REGION_POOL%% *}"
      [ "$REGION_POOL" = "$EGRESS_REGION" ] && REGION_POOL=""
      REGION_POOL_SET=1; shift 2 ;;
    --packet)        MODE=packet; shift ;;
    --socks)         MODE=socks;  shift ;;
    --device-region) DEVICE_REGION="${2:-}"; shift 2 ;;
    --instance)      INSTANCE="${2:-}"; shift 2 ;;
    --socks-port)    SOCKS_PORT="${2:?}"; SOCKS_PORT_SET=1; shift 2 ;;
    --http-port)     HTTP_PORT="${2:?}";  HTTP_PORT_SET=1;  shift 2 ;;
    --no-http)       PUBLISH_HTTP=0; PUBLISH_HTTP_SET=1; shift ;;
    --deny-regions)
      DENY_REGIONS="$(printf '%s' "${2:-}" | tr ',' ' ' | tr -s ' ' | sed 's/^ //; s/ $//')"
      DENY_REGIONS_SET=1; shift 2 ;;
    --bulk-test-mb)
      case "${2:-}" in ''|*[!0-9]*) echo "--bulk-test-mb takes a whole number of MB" >&2; exit 1 ;; esac
      BULK_TEST_MB="$2"; BULK_TEST_SET=1; shift 2 ;;
    --tunnel-pool)
      case "${2:-}" in [1-9]|[12][0-9]|3[0-2]) ;; *) echo "--tunnel-pool takes a number from 1 to 32" >&2; exit 1 ;; esac
      TUNNEL_POOL="$2"; TUNNEL_POOL_SET=1; shift 2 ;;
    --impersonate-youtube)    IMPERSONATE_YOUTUBE=1; IMPERSONATE_YOUTUBE_SET=1; shift ;;
    --impersonate-gemini)     IMPERSONATE_GEMINI=1;  IMPERSONATE_GEMINI_SET=1;  shift ;;
    --seek-gl-ru)             SEEK_GL_RU=1;          SEEK_GL_RU_SET=1;          shift ;;
    --ignore-google)          IGNORE_GOOGLE=1;       IGNORE_GOOGLE_SET=1;       shift ;;
    --turbo)         FAIL_THRESHOLD=1;       shift   ;;
    --http|--no-impersonate-youtube|--no-impersonate-gemini|--no-seek-gl-ru)
      echo "$1 is gone in 1.6: a run installs afresh and keeps nothing, so leave out what" >&2
      echo "you do not want. To keep the settings of the last install: vps-psiphon update" >&2
      exit 1 ;;
    --impersonate|--no-impersonate)
      echo "$1 was split in 1.5: --impersonate-gemini does what --impersonate did," >&2
      echo "--impersonate-youtube watches YouTube's captcha; --no-… turns each off" >&2
      exit 1 ;;
    --bind)          BIND="${2:?}";          shift 2 ;;
    --bind-loopback) BIND=127.0.0.1;         shift   ;;
    --image)         IMAGE="${2:?}";         shift 2 ;;
    --no-watchdog)   WATCHDOG=0; WATCHDOG_SET=1; shift ;;
    --update)        UPDATE=1;               shift   ;;
    -h|--help)       usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

say() { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- instance --
# Every name derives from the prefix, so two instances share nothing but the image.
# Numbers only: a word could collide with a suffix of the first instance's own files —
# an instance "watchdog" would own vps-psiphon-watchdog.service.
case "$INSTANCE" in
  [1-9]|[1-9][0-9]) ;;
  *) die "--instance takes a number from 1 to 99" ;;
esac
if [ "$INSTANCE" = 1 ]; then P=vps-psiphon; else P="vps-psiphon-$INSTANCE"; fi
NAME="${NAME:-$P}"
CONF_DIR="/opt/$P/config"
ENVF="/etc/default/$P"
# A second instance must not reach for the first one's ports; a port given with a flag
# or kept from a previous install of this instance still wins.
SOCKS_PORT="${SOCKS_PORT:-$((1079 + INSTANCE))}"
HTTP_PORT="${HTTP_PORT:-$((8079 + INSTANCE))}"
if [ "$INSTANCE" = 1 ]; then OUT_TAG=psiphon-out; else OUT_TAG="psiphon-out-$INSTANCE"; fi
# The packet path (not with --socks): a tun device named after the instance, an IPv4 and an
# IPv6 address on it, and rules that send into it whatever xray binds to the device, and
# over IPv4 whatever leaves from its address; over IPv6 that is refused, see the launcher.
# The route's source is the device's address, so bound traffic leaves from it. Nothing else
# is routed into the device: Psiphon's server takes the client's address from the first
# packet of a session and sends every reply there, so one packet with another source
# address arriving first (the client's own dials, once a default route pointed into the
# device in a test) killed the path for the whole session. The two families do not disturb
# each other (measured 2026-12-19: either first).
TUN_DEV="$P"
TUN_ADDR="10.9.$INSTANCE.2"
TUN_ADDR6="fd00:10:9:$INSTANCE::2"
TUN_TABLE=$((5100 + INSTANCE))
if [ "$INSTANCE" = 1 ]; then TUN_TAG=psiphon-tun; else TUN_TAG="psiphon-tun-$INSTANCE"; fi

stored() { sed -n "s/^$1=//p" "$ENVF" | head -1 | tr -d "'"; }

# --------------------------------------------------------------------- path --
# One path per instance. Through 1.3 an instance had a SOCKS5, from 1.4 to 1.9 a packet
# path beside it, and which of them xray uses is written nowhere this installer can
# read. Taking one away unasked would cut xray off without a word, so over such an
# install the owner names the path, and until then nothing is changed.
OLD_INSTALL=0; OLD_MODE=""
if [ -r "$ENVF" ]; then OLD_INSTALL=1; OLD_MODE="$(stored MODE)"; fi
choose_path() {
  local run port open
  run="bash <(curl -fsSL https://raw.githubusercontent.com/Chara-Freedom/vps-psiphon/main/psiphon_install.sh) --update --instance $INSTANCE"
  port="$(stored SOCKS_PORT)"
  open="$(ss -tnH state established "( sport = :${port:-1080} )" 2>/dev/null | wc -l | tr -d ' ' || true)"
  cat >&2 <<T

vps-psiphon $VERSION needs one choice from you. Nothing was changed: $P runs as before.

Through 1.3 an instance gave xray a SOCKS5, from 1.4 on a packet path beside it. From 2.0
on it has one of the two, and only you know which one your xray uses.

  The packet path — what a new install gets. For Gemini, AI Studio, Antigravity.
      Psiphon's servers close a SOCKS5 connection on which nothing has moved for 30
      seconds, and no setting on this side changes that. A model can stay silent longer
      while it works on a hard task; the connection is then cut, and the answer with it.
      Measured with an idle connection to Antigravity's API host: closed after 28-30 s
      through the SOCKS5 of seven tunnels, still open at the end of every test, 120-200 s,
      on the packet path. This project is first of all a way to Google's AI, so the packet
      path is the default.

  The SOCKS5 — what there was from the first version on. It can divide a heavy load between
      several tunnels (--tunnel-pool), and works with an xray that is not on the host's
      network and on a kernel older than 5.7.

To keep the SOCKS5, with nothing to change in xray:

$run --socks

To move to the packet path:

$run --packet

It prints a new outbound. Put it in place of the one with "protocol": "socks": until you
do, xray carries nothing through this tunnel. If your outbound already has
"sendThrough": "$TUN_ADDR", you are on the packet path and it keeps working, over IPv4
alone; the outbound printed, with "interface": "$TUN_DEV", carries IPv6 as well.

Both keep every other setting. Connections open through the SOCKS5 right now: ${open:-?}
T
  exit 1
}
if [ "$OLD_INSTALL" = 1 ] && [ -z "$OLD_MODE" ] && [ -z "$MODE" ]; then choose_path; fi

# ------------------------------------------------------------------- update --
# --update reinstalls with every setting the last install of this instance stored: the
# flags given then, the pool's current country, and the values edited in the env file
# by hand. Anything else on the command line would be a second source of settings, so
# nothing but --instance goes with it — and the path, where the last install stored none.
if [ "$UPDATE" = 1 ]; then
  ALLOWED='--update|--instance|[0-9]+'
  [ -n "$OLD_MODE" ] || ALLOWED="$ALLOWED|--packet|--socks"
  OTHER="$(printf '%s\n' $SEEN_FLAGS | grep -vxE -- "$ALLOWED" | tr '\n' ' ' || true)"
  [ -z "$OTHER" ] || die "--update keeps the stored settings and takes no other flag but --instance (given: $OTHER).
       To change a setting, install afresh with the full set of flags."
  [ -r "$ENVF" ] || die "--update: $ENVF is missing — instance $INSTANCE is not installed, so there is nothing to keep."
  [ -n "$OLD_MODE" ] && MODE="$OLD_MODE"
  V="$(stored IMAGE)";         [ -n "$V" ] && IMAGE="$V"
  V="$(stored BIND)";          [ -n "$V" ] && BIND="$V"
  V="$(stored SOCKS_PORT)";    [ -n "$V" ] && SOCKS_PORT="$V"
  V="$(stored HTTP_PORT)";     [ -n "$V" ] && HTTP_PORT="$V"
  V="$(stored PUBLISH_HTTP)";  [ -n "$V" ] && PUBLISH_HTTP="$V"
  EGRESS_REGION="$(stored EGRESS_REGION)"
  REGION_POOL="$(stored REGION_POOL)"
  V="$(stored DEVICE_REGION)"; [ -n "$V" ] && DEVICE_REGION="$V"
  # Set-or-not, not by value: a deliberately emptied deny-list stays empty.
  if grep -q '^DENY_REGIONS=' "$ENVF"; then DENY_REGIONS="$(stored DENY_REGIONS)"; DENY_STORED=1; fi
  BULK_TEST_MB="$(stored BULK_TEST_MB)"
  # 8 and then 4 were the default before 2; only a value set by hand is kept.
  case "$BULK_TEST_MB" in 4|8) BULK_TEST_MB="" ;; esac
  [ "$MODE" = socks ] && TUNNEL_POOL="$(stored TUNNEL_POOL_SIZE)"
  MIN_THROUGHPUT="$(stored MIN_THROUGHPUT_KBPS)"
  V="$(stored IMPERSONATE_YOUTUBE)"; [ -n "$V" ] && IMPERSONATE_YOUTUBE="$V"
  V="$(stored IMPERSONATE_GEMINI)"
  # Before 1.5 one switch, IMPERSONATE, did what IMPERSONATE_GEMINI does now.
  [ -n "$V" ] || V="$(stored IMPERSONATE)"
  [ -n "$V" ] && IMPERSONATE_GEMINI="$V"
  V="$(stored SEEK_GL_RU)";    [ -n "$V" ] && SEEK_GL_RU="$V"
  V="$(stored IGNORE_GOOGLE)"; [ -n "$V" ] && IGNORE_GOOGLE="$V"
  V="$(stored FAIL_THRESHOLD)"; [ -n "$V" ] && FAIL_THRESHOLD="$V"
  # Before 1.6 the watchdog's switch was not stored; the timer's own state tells it.
  V="$(stored WATCHDOG)"
  if [ -z "$V" ]; then
    if systemctl is-enabled --quiet "$P-watchdog.timer" 2>/dev/null; then V=1; else V=0; fi
  fi
  WATCHDOG="$V"
fi
MODE="${MODE:-packet}"
case "$MODE" in packet|socks) ;; *) die "MODE=$MODE in $ENVF: it is packet or socks" ;; esac

# Writes stdin to $1 with @P@ replaced by the prefix. The scripts below stay in quoted
# heredocs — nothing in them expands at install time — and only the prefix is filled in.
put() { sed "s/@P@/$P/g" > "$1"; }

# ---------------------------------------------------------------- preflight --
[ "$(id -u)" = 0 ] || die "run as root"
[ -d /run/systemd/system ] || die "systemd is not running this host, and the tunnel is a systemd service"
command -v curl >/dev/null || die "curl is not installed"
command -v ip >/dev/null || die "ip (iproute2) is not installed"
if [ "$MODE" = packet ]; then
  [ -c /dev/net/tun ] || modprobe tun 2>/dev/null || true
  [ -c /dev/net/tun ] || die "/dev/net/tun is missing: the packet path needs a tun device.
       A host that cannot have one can still run the SOCKS5: --socks"
  # The client runs unprivileged and binds its own dials to the public interface; an
  # unprivileged SO_BINDTODEVICE needs Linux 5.7.
  KV="$(uname -r)"; KMAJ="${KV%%.*}"; KMIN="${KV#*.}"; KMIN="${KMIN%%[!0-9]*}"
  if [ "${KMAJ:-0}" -lt 5 ] || { [ "${KMAJ:-0}" = 5 ] && [ "${KMIN:-0}" -lt 7 ]; }; then
    die "kernel $KV: the packet path needs Linux 5.7 or newer — the client, running unprivileged, binds its dials to the public interface.
       On this kernel the SOCKS5 still works: --socks"
  fi
  # The packet path's addresses must be free on this host, or the rules route someone
  # else's traffic into the tunnel.
  TUN_CLASH="$(ip -o -4 addr show 2>/dev/null \
               | awk -v a="10.9.$INSTANCE." -v d="$TUN_DEV" 'index($4, a) == 1 && $2 != d {print $2; exit}')"
  [ -z "$TUN_CLASH" ] || die "10.9.$INSTANCE.0/24 is already in use on $TUN_CLASH; the packet path of instance $INSTANCE needs $TUN_ADDR"
  TUN_CLASH="$(ip -o -6 addr show 2>/dev/null \
               | awk -v a="fd00:10:9:$INSTANCE::" -v d="$TUN_DEV" 'index($4, a) == 1 && $2 != d {print $2; exit}')"
  [ -z "$TUN_CLASH" ] || die "fd00:10:9:$INSTANCE::/64 is already in use on $TUN_CLASH; the packet path of instance $INSTANCE needs $TUN_ADDR6"
fi

# Docker, where the host has none: after every check that does not need it, so a host that
# cannot run this gets nothing installed. Docker's own script knows Debian, Ubuntu, Fedora
# and the RHEL family; a package manager alone would not do, since RHEL and its rebuilds
# ship no docker package. It does not know Arch and openSUSE, which do ship one. A docker
# that is there but stopped is left as it is: someone may have stopped it on purpose.
install_docker() {
  if command -v pacman >/dev/null; then
    pacman -Sy --needed --noconfirm docker
  elif command -v zypper >/dev/null; then
    zypper --non-interactive install docker
  else
    local f rc=0
    f="$(mktemp)"
    curl -fsSL --max-time 60 https://get.docker.com -o "$f" && sh "$f" || rc=1
    rm -f "$f"
    return "$rc"
  fi
}
if ! command -v docker >/dev/null; then
  say "docker is not installed: installing it"
  install_docker && systemctl enable --now docker || true
  command -v docker >/dev/null || die "docker could not be installed, the reason is above. Install it yourself and run this again:
       https://docs.docker.com/engine/install/"
fi
docker info >/dev/null 2>&1 || die "docker daemon is not running, see: systemctl status docker"

# ------------------------------------------------------------- bind address --
# With --socks only; on the packet path the client listens on nothing.
# The container runs on the host's network, so the client itself listens on the host:
# on the docker0 gateway by default, which the host and containers on the default bridge
# both reach, or on 127.0.0.1. Nothing is published through docker. Both lookups end in
# `|| true`: under `set -e` a failed one would kill the install before the fallback.
docker_gateway() {
  local g=""
  g="$(ip -4 -o addr show docker0 2>/dev/null \
       | awk '{print $4}' | cut -d/ -f1 | head -1 || true)"
  [ -n "$g" ] || g="$(docker network inspect bridge \
                      -f '{{range .IPAM.Config}}{{.Gateway}}{{end}}' 2>/dev/null || true)"
  printf '%s' "$g"
}
if [ "$MODE" = socks ] && [ -z "$BIND" ]; then
  BIND="$(docker_gateway)"
  [ -n "$BIND" ] || BIND=127.0.0.1   # no docker0: loopback still works
fi
# Psiphon takes an interface, not an address, and listens on its first IPv4 address; no
# interface means 127.0.0.1. The launcher repeats this on every start.
if [ "$MODE" = socks ] && [ "$BIND" != 127.0.0.1 ]; then
  BIND_IF="$(ip -o -4 addr show 2>/dev/null | awk -v a="$BIND" '{split($4, x, "/"); if (x[1] == a) {print $2; exit}}' || true)"
  [ -n "$BIND_IF" ] || die "no interface on this host has the address $BIND"
  BIND_FIRST="$(ip -o -4 addr show dev "$BIND_IF" 2>/dev/null | awk '{split($4, x, "/"); print x[1]; exit}' || true)"
  [ "$BIND_FIRST" = "$BIND" ] || die "$BIND is not the first IPv4 address of $BIND_IF ($BIND_FIRST is), and Psiphon listens on an interface's first address — choose --bind $BIND_FIRST or another interface"
fi

# --------------------------------------------------------- port arbitration --
# The client binds its ports only when the container starts, so an unchecked collision
# does not fail the install — the service loops on a bind error while the run ends with
# exit 0. Both ports are cleared up front.
#
# Collision is the kernel's rule, not string equality: a listener on 0.0.0.0 blocks
# every bind of that port, one on a specific address blocks only that address.
#
# Prints who holds $1 when a bind on $2 would collide; exit 0 = taken, 1 = free.
port_conflict() {
  local port="$1" bind="$2" line field addr label ct pid
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    addr=""
    for field in $line; do
      case "$field" in *:"$port") addr="${field%:"$port"}"; break ;; esac
    done
    [ -n "$addr" ] || continue
    case "$addr" in
      '0.0.0.0'|'*'|'[::]'|'::') : ;;   # wildcard: blocks any bind of this port
      "$bind")                   : ;;   # same address
      *) continue ;;                    # some other specific address: no clash
    esac
    label="$(printf '%s\n' "$line" \
             | sed -n 's/.*users:((\"\([^\"]*\)\",pid=\([0-9]\{1,\}\).*/\1 (pid \2)/p')"
    [ -n "$label" ] || label="an unidentified listener"
    # Since 1.4 the client listens itself, on the host's network: a process of our own
    # container is ours.
    pid="$(printf '%s\n' "$line" | grep -oE 'pid=[0-9]+' | head -1 | cut -d= -f2)"
    if [ -n "$pid" ] && docker top "$NAME" -eo pid 2>/dev/null | tail -n +2 | tr -d ' ' | grep -qx "$pid"; then
      label="container '$NAME'"
    fi
    # Before 1.4 docker-proxy held every published port, so ask docker which container it is.
    case "$label" in
      docker-proxy*)
        ct="$(docker ps --format '{{.Names}} {{.Ports}}' 2>/dev/null \
              | awk -v pat=":$port->" 'index($0, pat) { print $1; exit }')"
        [ -n "$ct" ] && label="container '$ct'"
        ;;
    esac
    printf '%s\n' "$label"
    return 0
  done <<EOF
$(ss -tlnpH "sport = :$port" 2>/dev/null)
EOF
  return 1
}

# First port at or above $1 that is free for a bind on $2.
free_port() {
  local port="$1" bind="$2" tries=0
  while [ "$tries" -lt 100 ]; do
    # The SOCKS port is taken by this install even before the client listens on it.
    [ "$port" != "${SOCKS_PORT:-}" ] && ! port_conflict "$port" "$bind" >/dev/null && { printf '%s\n' "$port"; return 0; }
    port=$((port + 1)); tries=$((tries + 1))
  done
  return 1
}

# ------------------------------------------------------------ contradictions --
# Settings that plainly contradict each other are refused before anything is written —
# never settled silently by whichever came last. Every conflict is listed at once, each
# with where its value came from: this run's flags, the default, or — with --update —
# the last install.
from() { if [ "$UPDATE" = 1 ]; then echo "stored"; elif [ "$1" = 1 ]; then echo "given now"; else echo "the default"; fi; }
CONFLICTS=""
conflict() { CONFLICTS="$CONFLICTS
   - $*"; }
for pair in "--packet --socks" "--bind --bind-loopback"; do
  read -r a b <<<"$pair"
  case "$SEEN_FLAGS" in *" $a "*) case "$SEEN_FLAGS" in *" $b "*)
    conflict "$a and $b in one run: give only the one you mean." ;; esac ;; esac
done
# The packet path has no proxy to set up and runs over one tunnel: Psiphon's client refuses
# a config with a tun device and a pool of more than one.
if [ "$MODE" = packet ]; then
  SOCKS_ONLY=""
  for f in --socks-port --http-port --no-http --bind --bind-loopback --tunnel-pool; do
    case "$SEEN_FLAGS" in *" $f "*) SOCKS_ONLY="$SOCKS_ONLY $f" ;; esac
  done
  case "$SEEN_FLAGS" in *" --packet "*) MFROM="given now" ;; *) MFROM="the default" ;; esac
  [ -n "$SOCKS_ONLY" ] && conflict "the packet path ($MFROM) with$SOCKS_ONLY: these set up the SOCKS5, and this
     instance would have none. Add --socks to run the SOCKS5, or leave them out."
fi
# A port for a proxy that is off would be ignored without a word.
[ "$MODE" = socks ] && [ "$HTTP_PORT_SET" = 1 ] && [ "$PUBLISH_HTTP" = 0 ] && conflict "--http-port $HTTP_PORT while the HTTP proxy is off (--no-http, $(from "$PUBLISH_HTTP_SET")):
     the port would be ignored. Leave out one of the two."
# The client listens on both ports itself, and cannot take one port twice; the check for
# taken ports below sees only other listeners.
if [ "$MODE" = socks ] && [ "$PUBLISH_HTTP" = 1 ] && [ "$SOCKS_PORT" = "$HTTP_PORT" ]; then
  if [ "$UPDATE" = 1 ]; then PFROM="stored"; elif [ "$SOCKS_PORT_SET" = 1 ] || [ "$HTTP_PORT_SET" = 1 ]; then PFROM="given now"; else PFROM="the default"; fi
  conflict "SOCKS and HTTP on one port, $SOCKS_PORT ($PFROM): the client cannot listen on both.
     Choose another with --http-port or --socks-port, or drop HTTP with --no-http."
fi
# Settings that only the watchdog acts on contradict --no-watchdog: stored, and nothing
# acts on them. `status` reads some of them too, but that is not what they are for. The
# search of --seek-gl-ru is one of them.
if [ "$WATCHDOG" = 0 ]; then
  WD_ONLY=""
  [ "$IMPERSONATE_YOUTUBE" = 1 ] && WD_ONLY="$WD_ONLY --impersonate-youtube"
  [ "$IMPERSONATE_GEMINI" = 1 ] && WD_ONLY="$WD_ONLY --impersonate-gemini"
  [ "$DENY_REGIONS_SET" = 1 ] && WD_ONLY="$WD_ONLY --deny-regions"
  [ "$BULK_TEST_SET" = 1 ] && WD_ONLY="$WD_ONLY --bulk-test-mb"
  [ "$SEEK_GL_RU" = 1 ] && WD_ONLY="$WD_ONLY --seek-gl-ru"
  [ "$IGNORE_GOOGLE" = 1 ] && WD_ONLY="$WD_ONLY --ignore-google"
  [ "$FAIL_THRESHOLD" = 1 ] && WD_ONLY="$WD_ONLY --turbo"
  [ -n "$WD_ONLY" ] && conflict "--no-watchdog ($(from "$WATCHDOG_SET")) with$WD_ONLY ($(from 1)): these are the
     watchdog's settings, and without it nothing acts on them. Leave out one side."
fi
# Turbo is about a slow tunnel only, and without the download no tunnel is judged slow.
if [ -n "$BULK_TEST_MB" ] && [ "$BULK_TEST_MB" -eq 0 ] && [ "$FAIL_THRESHOLD" = 1 ]; then
  conflict "--turbo with --bulk-test-mb 0 ($(from 1)): turbo rotates a slow tunnel sooner, and at 0 no tunnel
     is judged slow. Leave out one of the two."
fi
# --seek-gl-ru keeps nothing but an exit Google places in Russia. Gemini refuses every
# such exit, so impersonating it is pointless; and a deny-list naming RU denies the very
# verdict searched for.
if [ "$SEEK_GL_RU" = 1 ]; then
  SEEK_FROM="$(from "$SEEK_GL_RU_SET")"
  [ "$IMPERSONATE_GEMINI" = 1 ] && conflict "--seek-gl-ru ($SEEK_FROM) with --impersonate-gemini ($(from "$IMPERSONATE_GEMINI_SET")): Gemini
     refuses every exit Google places in Russia, so this tunnel does not ask Gemini at all.
     Leave out one of the two."
  if [ "$DENY_REGIONS_SET" = 1 ]; then
    case " $DENY_REGIONS " in
      *" RU "*) conflict "--seek-gl-ru ($SEEK_FROM) with --deny-regions '$DENY_REGIONS', which denies RU — the very
     verdict searched for. Leave RU out of it, or leave --deny-regions out: while searching
     it is not consulted." ;;
    esac
  fi
fi
# --ignore-google judges nothing by Google, and each of these is a judgement by Google. An
# empty deny-list denies nothing, so it goes along with it.
if [ "$IGNORE_GOOGLE" = 1 ]; then
  BY_GOOGLE=""
  [ "$SEEK_GL_RU" = 1 ] && BY_GOOGLE="$BY_GOOGLE --seek-gl-ru"
  [ "$IMPERSONATE_YOUTUBE" = 1 ] && BY_GOOGLE="$BY_GOOGLE --impersonate-youtube"
  [ "$IMPERSONATE_GEMINI" = 1 ] && BY_GOOGLE="$BY_GOOGLE --impersonate-gemini"
  [ "$DENY_REGIONS_SET" = 1 ] && [ -n "$DENY_REGIONS" ] && BY_GOOGLE="$BY_GOOGLE --deny-regions"
  [ -n "$BY_GOOGLE" ] && conflict "--ignore-google ($(from "$IGNORE_GOOGLE_SET")) with$BY_GOOGLE ($(from 1)): these rotate an exit for what
     Google thinks of it, and --ignore-google rotates none for that. Leave out one side."
fi
if [ -n "$CONFLICTS" ]; then
  [ "$UPDATE" = 1 ] && CONFLICTS="$CONFLICTS
   They are stored in $ENVF — by an older install or by hand: install afresh with
   the flags you mean."
  die "these settings contradict each other:$CONFLICTS
   Nothing was changed."
fi

# On a reinstall our own container holds the port — that is not a conflict.
SOCKS_HOLDER=""
[ "$MODE" = socks ] && SOCKS_HOLDER="$(port_conflict "$SOCKS_PORT" "$BIND" || true)"
if [ -n "$SOCKS_HOLDER" ]; then
  if [ "$SOCKS_HOLDER" = "container '$NAME'" ]; then
    say "port $SOCKS_PORT held by the existing '$NAME' container — reinstalling over it"
  else
    ALT="$(free_port $((SOCKS_PORT + 1)) "$BIND" || true)"
    die "SOCKS port $SOCKS_PORT is taken by ${SOCKS_HOLDER}.
       This port is the one xray's outbound dials, so it is never moved for you:
       a tunnel on a port nothing routes to looks healthy and carries no traffic.
       Re-run with --socks-port ${ALT:-<a free port>} and set the same port in the
       outbound, or free $SOCKS_PORT first."
  fi
fi

if [ "$MODE" = socks ] && [ "$PUBLISH_HTTP" = 1 ]; then
  HTTP_HOLDER="$(port_conflict "$HTTP_PORT" "$BIND" || true)"
  if [ -n "$HTTP_HOLDER" ] && [ "$HTTP_HOLDER" != "container '$NAME'" ]; then
    if [ "$HTTP_PORT_SET" = 1 ]; then
      die "HTTP port $HTTP_PORT is taken by ${HTTP_HOLDER}.
       Choose another with --http-port N, or drop it entirely with --no-http."
    fi
    ALT="$(free_port $((HTTP_PORT + 1)) "$BIND" || true)"
    if [ -n "$ALT" ]; then
      say "HTTP proxy port $HTTP_PORT is taken by ${HTTP_HOLDER} — running it on $ALT instead"
      HTTP_PORT="$ALT"
    else
      say "HTTP proxy port $HTTP_PORT is taken by ${HTTP_HOLDER} and no free port found — running SOCKS only"
      PUBLISH_HTTP=0
    fi
  fi
fi

# The packet path needs xray on host networking: it binds its connections to the tun
# device, which exists only in the host's namespace. With --socks, 127.0.0.1 in
# the outbound means "this container" unless xray runs on host networking.
XRAY_UNREACHED=0
XRAY_CT="$(docker ps --format '{{.Names}}' | grep -iE 'remnanode|xray' | head -1 || true)"
if [ -n "$XRAY_CT" ]; then
  NETMODE="$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$XRAY_CT" 2>/dev/null || echo '?')"
  if [ "$NETMODE" != "host" ]; then
    if [ "$MODE" = packet ]; then
      XRAY_UNREACHED=1
      echo
      echo "  !! container '$XRAY_CT' runs with NetworkMode=$NETMODE, not host."
      echo "     The packet path ($TUN_DEV) will NOT work from it: that device exists"
      echo "     only on the host. Put that container on the host's network, or install"
      echo "     with --socks: the SOCKS5 is reachable from it."
      echo
    elif [ "$BIND" = "127.0.0.1" ]; then
      echo
      echo "  !! container '$XRAY_CT' runs with NetworkMode=$NETMODE, not host."
      echo "     127.0.0.1:$SOCKS_PORT will NOT be reachable from xray."
      echo "     Drop --bind-loopback: the default gateway address is reachable"
      echo "     from both, and needs no change to that container."
      echo
    fi
  fi
fi

if [ -z "$DEVICE_REGION" ]; then
  # Several probes, because ifconfig.co challenges datacenter IPs. -4: unflagged, curl
  # prefers AAAA and reports an address the traffic does not leave from.
  for probe in https://ipinfo.io/country \
               https://api.country.is \
               https://ifconfig.co/country-iso ; do
    DEVICE_REGION="$(curl -4 -fsS --max-time 8 "$probe" 2>/dev/null \
                     | grep -oE '\b[A-Z]{2}\b' | head -1 || true)"
    [ -n "$DEVICE_REGION" ] && break
  done
  [ -n "$DEVICE_REGION" ] || DEVICE_REGION="US"
fi

if [ "$MODE" = packet ]; then
  PATH_DESC="packet=$TUN_DEV $TUN_ADDR $TUN_ADDR6"
else
  if [ "$PUBLISH_HTTP" = 1 ]; then HTTP_DESC="$BIND:$HTTP_PORT"; else HTTP_DESC="off"; fi
  PATH_DESC="socks=$BIND:$SOCKS_PORT  http=$HTTP_DESC"
fi
say "vps-psiphon $VERSION  image=$IMAGE  egress=${EGRESS_REGION:-auto}  device=$DEVICE_REGION  $PATH_DESC"
[ "$UPDATE" = 1 ] && say "--update: every setting is the one the last install stored"
[ "$SEEK_GL_RU" = 1 ] && say "seeking an exit Google places in Russia (--seek-gl-ru): any other verdict rotates, Gemini is not asked"
[ "$IGNORE_GOOGLE" = 1 ] && say "Google's opinion of the exit is ignored (--ignore-google): only a dead, stalled or slow tunnel rotates"

# --------------------------------------------------------- curl-impersonate --
# With --impersonate-gemini the Gemini check sends its page request and its message with a
# browser's TLS handshake; with --impersonate-youtube the YouTube check opens its pages so.
# The build is the latest release of lexiforest/curl-impersonate, checked against the
# sha256 digest GitHub publishes for the asset. Both are read from github.com, not from
# the API: the API's anonymous limit is 60 requests an hour per address, and an exit
# shares its address with everything its users run, so others can spend it. Fetched
# before anything is written, so a failure leaves the host as it was.
CI_DIR="/opt/$P/curl-impersonate"
CI_REPO=lexiforest/curl-impersonate
# A known-good release, taken when the latest cannot be read, fetched, verified or run.
# Its digests are written here, so neither a change to GitHub's release page nor a newer
# release that is renamed or broken stops the install. Google's flag answers any
# browser's handshake, so an older Chrome serves as well as the newest.
CI_PIN=v2.3.2
ci_pin_sum() {
  case "$1" in
    aarch64-linux-gnu)   echo 35a351db883f5ce82945bd8280c727b08e27aa48594d4eb9e091d8c80e936d52 ;;
    aarch64-linux-musl)  echo 1519bcee11f9c93a7ed95026bd951d53e8c7cd093f3ac53651b143e5a1e2098f ;;
    arm-linux-gnueabihf) echo a5bc29ea22c15286d8cecfed601cd222f569cd734a8d17232aece7bea0e6fe42 ;;
    i386-linux-gnu)      echo c15fd50d8f1e3811c9a048942505ec476aad0aa432d5f2aebcd63ccb1ebcac16 ;;
    riscv64-linux-gnu)   echo 23089329bdd51fb29d5d2ae730fbe5933b117b4f6e9734569a931b2b1813106f ;;
    x86_64-linux-gnu)    echo bc9bd2522fe1850dd54c0fff189c8dd606df3f222ab2a905f2dd255123c3f495 ;;
    x86_64-linux-musl)   echo ce79849f3be2e15d06364f89aeebb901b6be7b48947e2af8dae0616bbc87731f ;;
  esac
}

# Downloads release $1's asset $2, checks it against sha256 $3 and puts it in place;
# on failure prints why and returns 1, leaving the installed build untouched.
ci_fetch() {
  local tag="$1" asset="$2" sum="$3" tmp
  tmp="$(mktemp -d)" || { echo "no temp dir"; return 1; }
  if ! curl -fsSL --max-time 300 -o "$tmp/$asset" \
       "https://github.com/$CI_REPO/releases/download/$tag/$asset"; then
    rm -rf "$tmp"; echo "could not download $asset"; return 1
  fi
  if [ "$(sha256sum "$tmp/$asset" | cut -d' ' -f1)" != "$sum" ]; then
    rm -rf "$tmp"; echo "$asset does not match its sha256"; return 1
  fi
  mkdir "$tmp/x"
  # The checks need the binary and one curl_chromeN wrapper, the newest of which they run.
  if ! tar -xzf "$tmp/$asset" -C "$tmp/x" || ! "$tmp/x/curl-impersonate" --version >/dev/null 2>&1 ||
     [ -z "$(ls "$tmp/x" | grep -E '^curl_chrome[0-9]+$' | head -1)" ]; then
    rm -rf "$tmp"; echo "$asset holds no working curl-impersonate with a Chrome profile"; return 1
  fi
  printf '%s\n' "$tag" > "$tmp/x/VERSION"
  mkdir -p "${CI_DIR%/*}"
  rm -rf "${CI_DIR:?}.new"
  mv "$tmp/x" "$CI_DIR.new"
  rm -rf "${CI_DIR:?}"
  mv "$CI_DIR.new" "$CI_DIR"
  rm -rf "$tmp"
  echo "$tag ($asset, sha256 ${sum:0:12}…)"
}

impersonate_install() {
  local arch libc tag="" sum="" why pin out
  case "$(uname -m)" in
    x86_64|amd64)  arch=x86_64 ;;
    aarch64|arm64) arch=aarch64 ;;
    armv7l)        arch=arm ;;
    i?86)          arch=i386 ;;
    riscv64)       arch=riscv64 ;;
    *) echo "no build is published for $(uname -m)"; return 1 ;;
  esac
  # Not a pipe into grep -q: musl's ldd exits 1, and under pipefail that hides the match.
  case "$(ldd --version 2>&1 || true)" in
    *musl*) libc=linux-musl ;;
    *)      libc=linux-gnu ;;
  esac
  [ "$arch" = arm ] && libc=linux-gnueabihf

  # The latest release redirects to its tag; the tag's asset list names each asset's
  # digest in the label of its copy button. Page markup, not an API contract: if GitHub
  # changes it, the digest is not found and the pinned release is taken.
  tag="$(curl -fsSI --max-time 20 "https://github.com/$CI_REPO/releases/latest" 2>/dev/null \
         | tr -d '\r' | sed -n 's#^[Ll]ocation: .*/releases/tag/##p' | head -1 || true)"
  if [ -n "$tag" ]; then
    sum="$(curl -fsS --max-time 20 "https://github.com/$CI_REPO/releases/expanded_assets/$tag" \
           2>/dev/null | grep -oE "sha256:[0-9a-f]{64}\" aria-label=\"Copy to clipboard digest for curl-impersonate-$tag.$arch-$libc.tar.gz\"" \
           | head -1 | cut -c8-71 || true)"
  fi
  if [ -n "$tag" ] && [ -n "$sum" ]; then
    why="$(ci_fetch "$tag" "curl-impersonate-$tag.$arch-$libc.tar.gz" "$sum")" && { echo "$why"; return 0; }
  else
    why="could not read the latest release${tag:+ ($tag)} or its digest for $arch-$libc"
  fi

  pin="$(ci_pin_sum "$arch-$libc")"
  [ -n "$pin" ] || { echo "$why; no pinned build for $arch-$libc either"; return 1; }
  if out="$(ci_fetch "$CI_PIN" "curl-impersonate-$CI_PIN.$arch-$libc.tar.gz" "$pin")"; then
    echo "$out — the pinned release, as the latest failed: $why"; return 0
  fi
  echo "$why; the pinned $CI_PIN failed too: $out"; return 1
}
if [ "$IMPERSONATE_YOUTUBE" = 1 ] || [ "$IMPERSONATE_GEMINI" = 1 ]; then
  say "fetching curl-impersonate"
  if CI_MSG="$(impersonate_install)"; then
    say "curl-impersonate $CI_MSG"
  elif [ -x "$CI_DIR/curl-impersonate" ]; then
    say "!! curl-impersonate: $CI_MSG — keeping the installed $(cat "$CI_DIR/VERSION" 2>/dev/null || echo build)"
  else
    die "curl-impersonate: $CI_MSG.
       --impersonate-youtube and --impersonate-gemini need it, so nothing was
       installed. Re-run later, or run without them."
  fi
elif [ -e "$CI_DIR" ]; then
  rm -rf "${CI_DIR:?}"
  say "curl-impersonate removed: neither --impersonate-youtube nor --impersonate-gemini is on"
fi

# ------------------------------------------------------------------ install --
mkdir -p "$CONF_DIR"
# A changed region also drops the client's cached servers, as `vps-psiphon region` does.
OLD_REGION="__none__"
[ -r "$ENVF" ] && OLD_REGION="$(sed -n 's/^EGRESS_REGION=//p' "$ENVF")"
if [ "$OLD_REGION" != "__none__" ] && [ "$OLD_REGION" != "$EGRESS_REGION" ]; then
  say "egress region ${OLD_REGION:-auto} -> ${EGRESS_REGION:-auto}: clearing cached config"
  rm -rf "${CONF_DIR:?}"/*
fi
chown -R 1000:1000 "$CONF_DIR"

# What was not given — or, with --update, not stored — takes its default.
[ "$DENY_REGIONS_SET" = 1 ] || [ "${DENY_STORED:-0}" = 1 ] || DENY_REGIONS="$DENY_REGIONS_DEFAULT"
[ -n "$BULK_TEST_MB" ] || BULK_TEST_MB=2
[ -n "$TUNNEL_POOL" ] || TUNNEL_POOL=1
[ -n "$MIN_THROUGHPUT" ] || MIN_THROUGHPUT=800

# A country both requested and denied rotates forever. Not while searching, nor when Google
# is ignored: there the deny-list is not consulted.
[ "$SEEK_GL_RU" = 1 ] || [ "$IGNORE_GOOGLE" = 1 ] || for r in ${EGRESS_REGION:-} ${REGION_POOL:-}; do
  case " $DENY_REGIONS " in
    *" $r "*) say "!! '$r' is both requested and denied — every exit there will be rejected" ;;
  esac
done

# A moved address leaves the panel's outbound dialing one nobody listens on — a tunnel
# that reads healthy and carries nothing. Warned here and again beside the outbound.
#
# A path that goes away does the same. An install before 2.0 had both, and the owner has
# named the one to keep; a later one without --socks goes back to the default.
PATH_GONE=""
if [ "$OLD_INSTALL" = 1 ] && [ "$OLD_MODE" != "$MODE" ]; then
  if [ "$MODE" = packet ]; then PATH_GONE="the SOCKS5"; PATH_OLD="$(stored BIND):$(stored SOCKS_PORT)"
  elif [ -n "$(stored TUN_ADDR)" ]; then PATH_GONE="the packet path"; PATH_OLD="$(stored TUN_ADDR)"; fi
fi
if [ -n "$PATH_GONE" ]; then
  echo
  printf '\033[1;33m  !! %s of this instance (%s) goes away\033[0m\n' "$PATH_GONE" "$PATH_OLD"
  echo "     An xray outbound that uses it will carry nothing until you replace it with"
  echo "     the one printed at the end of this run."
  echo
fi
OLD_BIND=""
[ "$MODE" = socks ] && [ -r "$ENVF" ] && OLD_BIND="$(sed -n 's/^BIND=//p' "$ENVF")"
BIND_CHANGED=0
if [ -n "$OLD_BIND" ] && [ "$OLD_BIND" != "$BIND" ]; then
  BIND_CHANGED=1
  echo
  printf '\033[1;33m  !! listening address changes: %s -> %s\033[0m\n' "$OLD_BIND" "$BIND"
  echo "     xray still dials $OLD_BIND, and will carry nothing until you change it."
  echo "     Update the outbound printed at the end of this run."
  echo "     To stay where you are instead: re-run with --bind $OLD_BIND"
  echo
fi
OLD_SOCKS=""
[ "$MODE" = socks ] && [ -r "$ENVF" ] && OLD_SOCKS="$(sed -n 's/^SOCKS_PORT=//p' "$ENVF")"
SOCKS_CHANGED=0
if [ -n "$OLD_SOCKS" ] && [ "$OLD_SOCKS" != "$SOCKS_PORT" ]; then
  SOCKS_CHANGED=1
  echo
  printf '\033[1;33m  !! SOCKS port changes: %s -> %s\033[0m\n' "$OLD_SOCKS" "$SOCKS_PORT"
  echo "     xray still dials port $OLD_SOCKS, and will carry nothing until you change it."
  echo "     Update the outbound printed at the end of this run."
  echo "     To stay where you are instead: re-run with --socks-port $OLD_SOCKS"
  echo
fi

# The settings of the one path this instance has: nothing is written that nothing reads.
if [ "$MODE" = packet ]; then
  PATH_ENV="# The packet path: whatever xray binds to the tun device TUN_DEV, and whatever leaves from
# TUN_ADDR, goes into that device, by rules that point at the routing table TUN_TABLE.
# Derived from the instance number.
MODE=packet
TUN_DEV=$TUN_DEV
TUN_ADDR=$TUN_ADDR
TUN_ADDR6=$TUN_ADDR6
TUN_TABLE=$TUN_TABLE"
else
  PATH_ENV="# The SOCKS5, and an HTTP proxy beside it unless PUBLISH_HTTP is 0.
MODE=socks
BIND=$BIND
SOCKS_PORT=$SOCKS_PORT
HTTP_PORT=$HTTP_PORT
PUBLISH_HTTP=$PUBLISH_HTTP
# Tunnels the client keeps open at once (Psiphon's TunnelPoolSize), 1-32, all in one
# country. New connections spread over them, which divides a heavy load. The watchdog
# judges the country and the rate of every tunnel by its exit address; a rotation restarts
# them all. The price: one user leaves from several addresses at once.
TUNNEL_POOL_SIZE=$TUNNEL_POOL"
fi

# Unquoted heredoc, for the values — so nothing below may contain a backtick or a
# dollar sign that is not meant to expand.
cat > "$ENVF" <<EOF
# $P — written by psiphon_install.sh $VERSION
#
# A fresh install writes this file anew from its flags; \`$P update\` keeps it, edits
# by hand included.
# NOTE: this file is sourced by the shell, so any value containing spaces MUST be
# quoted. Unquoted, everything after the first space is run as a command.
VERSION=$VERSION
INSTANCE=$INSTANCE
IMAGE=$IMAGE
NAME=$NAME
$PATH_ENV
EGRESS_REGION=$EGRESS_REGION
DEVICE_REGION=$DEVICE_REGION
CONF_DIR=$CONF_DIR
# FAIL_THRESHOLD slow checks in a row rotate a slow tunnel; a dead or stalled tunnel,
# a country failure and a Gemini refusal rotate at once. In a row, not within a window:
# at the floor a degraded tunnel fails every check, while a passing check between two
# slow ones is mostly load swinging in the evening — and a good exit, once rotated away,
# is hard to win back. 1 is the turbo mode, set by --turbo: the first slow check rotates,
# the first check of a new tunnel included. There is no cooldown: the count starts at
# zero after a rotation. A cooldown could only delay a rotation, never prevent one, and
# the exit it held was a known-bad one.
FAIL_THRESHOLD=$FAIL_THRESHOLD
# Countries to rotate through, space separated; empty keeps rotations inside
# EGRESS_REGION. A retry then draws on another country's servers.
REGION_POOL='$REGION_POOL'
# Countries the exit must never be in, per Google's verdict. Checked first, except with
# SEEK_GL_RU=1, where nothing but RU passes, and IGNORE_GOOGLE=1. Empty disables it.
DENY_REGIONS='$DENY_REGIONS'
# Minimum throughput, KB/s; 0 disables. It judges the download below, counted from its
# first byte on; at BULK_TEST_MB=0 there is no download, and no rate is judged. One floor
# for every node: on the YouTube page, judged before the download existed, 800 came from
# replaying three nodes' logged history through the window rule — none would have rotated
# at 800, the slowest twice at 1000 — while a real collapse trips it on the second check
# at 600 and at 1000 alike. Lower it only for a node whose own history shows it cannot
# reach it. 800 KB/s is 6.6 Mbit/s, a steady 1080p. Raise it only for YouTube in 1440p,
# to 2000, 16 Mbit/s, for example: more tunnels are rotated then. Through far exits,
# like JP and SG from Europe, a much higher floor wants a larger BULK_TEST_MB, see the README.
MIN_THROUGHPUT_KBPS=$MIN_THROUGHPUT
# Size, MB, of the watchdog's throughput download — Cloudflare's speed test, which sends
# exactly that many bytes and names the exit in a header. The rate counts from the first
# byte: a busy tunnel queues, and every first byte waits, seconds at times, while a
# download that is already flowing still runs fast. The wait is logged, not judged. The
# size has to outlast the start: through a far exit a new tunnel gains speed for a second
# or two, and a small download sees little else. Of 21 new tunnels to JP and SG, all
# sound, 1 MB read 17 below the floor of 800, and 2 MB none; at a floor of 2000, 2 MB read
# all of them below it, 4 MB 3, and 8 MB none. Tunnels slow under a load 2 MB caught as
# often as 4 did. About 18 GB a month at 2 MB every 5 minutes; 0 turns the check for a
# slow tunnel off, at no extra traffic — for a host whose traffic is metered or scarce.
# The page is no substitute: in 146591 checks that measured both, it read below the floor
# 17023 times, and in 78% of those the download of the same check was above it.
BULK_TEST_MB=$BULK_TEST_MB
# 1: the watchdog opens the page of a current YouTube video with curl-impersonate,
# installed in /opt/$P/curl-impersonate, so it carries a browser's TLS handshake, and
# rotates at once if Google sends it to its captcha on www.google.com/sorry. 0: YouTube's
# captcha is not watched. Set by --impersonate-youtube.
IMPERSONATE_YOUTUBE=$IMPERSONATE_YOUTUBE
# 1: the Gemini check sends its page request and its message with curl-impersonate, so
# both carry a browser's TLS handshake. Google can flag an exit for browsers alone:
# Gemini then sends them to a captcha on www.google.com, and where that host does not
# leave through this tunnel the captcha cannot be solved. A redirect of the page to it
# rotates at once; of the anonymous message alone, it is only logged. 0: plain curl,
# which that flag lets through. Set by --impersonate-gemini. curl-impersonate is
# installed while either of the two is on.
IMPERSONATE_GEMINI=$IMPERSONATE_GEMINI
# 1: the watchdog looks for an exit Google places in Russia ("GL":"RU" in YouTube's page
# source) and keeps it; any other verdict rotates at once, and neither DENY_REGIONS nor
# the mismatch with the server's country is asked. Gemini refuses every such exit, so it
# is not asked either: a tunnel in this mode is for YouTube alone. Best with
# IMPERSONATE_YOUTUBE=1. Set by --seek-gl-ru.
SEEK_GL_RU=$SEEK_GL_RU
# 1: the exit is not judged by what Google thinks of it: neither DENY_REGIONS nor the
# mismatch with the server's country is asked, nor is Gemini. A dead, stalled or slow tunnel
# still rotates. YouTube's page is fetched all the same: it tells a stalled tunnel, and
# names the exits of a pool. Set by --ignore-google.
IGNORE_GOOGLE=$IGNORE_GOOGLE
# 0: no watchdog (--no-watchdog). Kept here so that \`$P update\` keeps it.
WATCHDOG=$WATCHDOG
EOF
chmod 600 "$ENVF"

# Before 1.4 a docker-proxy could outlive the container and hold a published port, and a
# pre-start sweeper cleared it. Nothing is published now; the sweeper goes.
rm -f "/usr/local/sbin/$P-prestart"

say "pulling image"
docker pull -q "$IMAGE" >/dev/null
docker image inspect -f '{{index .RepoDigests 0}}' "$IMAGE" 2>/dev/null \
  | sed 's/^/    deployed digest: /' || true

# ---- launcher ---------------------------------------------------------------
put "/usr/local/sbin/$P-run" <<'RUN'
#!/usr/bin/env bash
# Foreground container launcher; systemd owns the lifecycle.
set -euo pipefail
. /etc/default/@P@
docker rm -f "$NAME" >/dev/null 2>&1 || true

LISTEN=""
if [ "$MODE" = packet ]; then
  # The packet path. The device is persistent and owned by the client's user, so the client
  # opens it unprivileged and it outlives a restart: a rotation changes the tunnel behind
  # it, not the device xray binds its connections to. xray binds them to the device itself
  # (sockopt.interface), so they can leave through nothing else: without the device they
  # fail (No such device), and an IPv6 connection without a route here fails too (Network
  # is unreachable) — never through the host's own route. A mark or a source address
  # would fall through to the main table and leave from the host's address whenever the
  # rule is missing: after a reboot until this runs, after an uninstall (measured
  # 2026-12-19). Only traffic bound to the device or leaving from its IPv4 address is
  # routed into it — never a default route, see TUN_DEV in the installer. The rule by
  # source address serves an outbound from 2.1 that binds to TUN_ADDR, and the replies pass
  # the reverse-path check by it. Idempotent: after a reboot it is built again, on every
  # other start it is already there.
  ip link show "$TUN_DEV" >/dev/null 2>&1 || ip tuntap add dev "$TUN_DEV" mode tun user 1000 group 1000
  ip addr replace "$TUN_ADDR/30" dev "$TUN_DEV"
  ip link set "$TUN_DEV" up
  # rule <-4|-6> <selector> <value> [unreachable]: adds the rule unless the table's
  # preference has it; without the last word it leads to the table. Read whole first: a
  # rule added twice is not an error to ip.
  rule() {
    local fam="$1" sel="$2" val="$3" have
    shift 3
    [ $# -gt 0 ] || set -- lookup "$TUN_TABLE"
    have="$(ip "$fam" rule show pref "$TUN_TABLE")"
    case "$have" in *"$sel $val "*) ;; *) ip "$fam" rule add "$sel" "$val" "$@" pref "$TUN_TABLE" ;; esac
  }
  rule -4 from "$TUN_ADDR"
  rule -4 oif "$TUN_DEV"
  ip route replace default dev "$TUN_DEV" src "$TUN_ADDR" table "$TUN_TABLE"
  # IPv6 rides the same tunnel: whether it gets out is up to the Psiphon server, as on the
  # SOCKS5. nodad, so the address is usable at once rather than tentative for a second. On a
  # host with IPv6 turned off on the device the path carries IPv4 only, and an IPv6
  # connection bound to the device fails rather than leaving any other way.
  if [ -n "${TUN_ADDR6:-}" ] && [ "$(cat "/proc/sys/net/ipv6/conf/$TUN_DEV/disable_ipv6" 2>/dev/null)" = 0 ]; then
    # preferred_lft 0: Linux takes this address for a connection by itself only where the
    # host has no other. Without it, a host whose own address is deprecated (its provider is
    # changing it) sent its IPv6 out through the public interface from this private address,
    # and no answer came back (measured 2026-12-28). The route below names it as its source,
    # so traffic bound to the device leaves from it all the same.
    ip -6 addr replace "$TUN_ADDR6/64" dev "$TUN_DEV" nodad valid_lft forever preferred_lft 0
    # Bound to the device: into the tunnel. From its address but not bound to it: refused.
    # From 2.2 to 2.5 the address led into the tunnel too, and on a host without IPv6 of
    # its own every program's IPv6 went out through Psiphon: with no route, Linux picks a
    # source address itself — this one — and looks the route up again with it. IPv4 has no
    # such second lookup. Refused rather than left without a rule: on a host with IPv6 the
    # kernel's resets for connections already gone would leave through the public interface
    # from this private address (both measured 2026-12-28). The order matters: rules of one
    # preference are read in the order they were added, and bound traffic has this source.
    rule -6 oif "$TUN_DEV"
    rule -6 from "$TUN_ADDR6" unreachable
    ip -6 route replace default dev "$TUN_DEV" src "$TUN_ADDR6" table "$TUN_TABLE"
  elif [ -n "${TUN_ADDR6:-}" ]; then
    echo "@P@-run: IPv6 is off on $TUN_DEV, so the packet path carries IPv4 only" >&2
  fi
  # The client's own dials leave through the public interface, bound to it.
  WAN="$(ip -4 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')"
  [ -n "$WAN" ] || { echo "@P@-run: no default IPv4 route, so no public interface to bind the client's dials to" >&2; exit 1; }
# Psiphon listens on an interface's first IPv4 address; no interface means 127.0.0.1.
elif [ "$BIND" != 127.0.0.1 ]; then
  LISTEN="$(ip -o -4 addr show 2>/dev/null | awk -v a="$BIND" '{split($4, x, "/"); if (x[1] == a) {print $2; exit}}')"
  first="$(ip -o -4 addr show dev "${LISTEN:-none}" 2>/dev/null | awk '{split($4, x, "/"); print x[1]; exit}')"
  if [ -z "$LISTEN" ] || [ "$first" != "$BIND" ]; then
    echo "@P@-run: $BIND is not the first IPv4 address of any interface; refusing to start" >&2
    exit 1
  fi
fi

# Psiphon's window per SOCKS5 connection, in 32 KB blocks. Its default, 4 (128 KB), caps one
# connection at about a window per round trip — ~20 Mbit/s over a 30 ms tunnel, however
# idle the tunnel is. Until 2.3 it was 32 (1 MB): behind eight downloads that never pause,
# a small request began to wait from 2 MB on. YouTube does pause: a player takes a piece
# at full speed and rests, and a few of the open connections move at once. Under such a
# load, up to 230 Mbit/s in one tunnel, 128 (4 MB, the most Psiphon accepts) kept a small
# request where it was and made one connection 2-3x faster, most of all through a far exit.
# The price is memory: a connection whose reader stalls holds up to a window here.
WINDOW=128
# The same window for the packet path — but there it is one for all its traffic together,
# since everything goes through a single SSH channel. Psiphon's default, 16 (512 KB), held
# a whole instance to 2.7-3.2 MB/s over a 120 ms tunnel, with one download or with four;
# 128 (4 MB, the most Psiphon accepts) carried 16-17 through the same exit, and a small
# request beside the four downloads waited no longer: 0.4-0.55 s against 0.6-0.65.
PACKET_WINDOW=128
cfg="${CONF_DIR}/psiphon.config"
# Seeded from the image's own template when absent — after an install, a rotation or
# `region`; everything this launcher owns is written below, on every start. The client
# is started directly, not through the image's start script, so without a config there
# is nothing to start.
if [ ! -f "$cfg" ] &&
   docker run --rm --entrypoint cat "$IMAGE" /etc/psiphon/psiphon.config > "$cfg.new" 2>/dev/null &&
   [ -s "$cfg.new" ]; then
  mv "$cfg.new" "$cfg"
fi
rm -f "$cfg.new"
[ -f "$cfg" ] || { echo "@P@-run: could not read the config template from $IMAGE" >&2; exit 1; }
# A numeric top-level key: replaced where present, inserted after the opening brace if not.
setkey() {
  if grep -q "\"$1\"" "$cfg"; then
    sed -i -E "s/\"$1\"[[:space:]]*:[[:space:]]*[0-9]+/\"$1\": $2/" "$cfg"
  else
    sed -i "0,/{/s/{/{\n \"$1\": $2,/" "$cfg"
  fi
}
# A top-level key this launcher owns, kept on one line: its earlier line is dropped and
# the current value inserted after the opening brace.
setline() {
  sed -i "/^ *\"$1\": .*,\$/d" "$cfg"
  sed -i "0,/{/s/{/{\n \"$1\": $2,/" "$cfg"
}
if [ -f "$cfg" ]; then
  # The proxies, on every start: a reinstall that moves a port or changes the path applies
  # it without clearing the server list. On the packet path the client runs neither.
  if [ "$MODE" = packet ]; then
    setline DisableLocalSocksProxy true
    setline DisableLocalHTTPProxy true
    setkey SSHPacketTunnelChannelWindowSize "$PACKET_WINDOW"
  else
    setkey LocalSocksProxyPort "$SOCKS_PORT"
    setkey LocalHttpProxyPort "$HTTP_PORT"
    setkey SSHChannelWindowSize "$WINDOW"
    setline DisableLocalSocksProxy false
    setline DisableLocalHTTPProxy "$([ "${PUBLISH_HTTP:-1}" = 1 ] && echo false || echo true)"
  fi
  # Where the proxies listen. The image's template says "any", and on the host's network
  # that is an open proxy on every address the host has.
  setline ListenInterface "\"$LISTEN\""
  # How many tunnels the client keeps at once; written every start, so a changed
  # TUNNEL_POOL_SIZE applies from the next restart without clearing the server list. The
  # packet path runs over exactly one: with a tun device the client refuses any other.
  if [ "$MODE" = packet ]; then setkey TunnelPoolSize 1; else setkey TunnelPoolSize "${TUNNEL_POOL_SIZE:-1}"; fi
  # The regions, from the env file on every start. The image's template carries "SG"
  # and "IN", and the image replaces them only with a value that is not empty, so an
  # empty EGRESS_REGION — auto — exited through Singapore. Psiphon reads an empty value
  # as any country.
  setline EgressRegion "\"${EGRESS_REGION:-}\""
  setline DeviceRegion "\"${DEVICE_REGION:-}\""
  # Psiphon's servers send every client tactics: settings for the client's network,
  # applied on top of this file. They put in-proxy first: the first ten dials of every
  # tunnel go through a volunteer's device over WebRTC, which is built for users whose
  # networks block Psiphon's servers. An exit carries a whole host's traffic, and through
  # a volunteer's link such a tunnel almost always died within minutes or crawled at a
  # few hundred KB/s — a lottery on the volunteer's link, with few winning tickets — while
  # a direct one carried megabytes a second for hours; each rotation drew in-proxy again. Tactics override this file, so the switch that holds is to turn them
  # off. The protocol limit then stands: what Psiphon itself offered, minus in-proxy —
  # and minus QUIC-OSSH. Under a load of video a QUIC tunnel failed its first check on
  # speed three times as often as an SSH or OSSH one (60% against 19% of tunnels on five
  # busy lanes over a month; on the busiest, 54 of 59), and the host's UDP buffer was not
  # the cause. What is left goes over TCP.
  setline DisableTactics true
  setline LimitTunnelProtocols '["SSH", "OSSH", "TLS-OSSH", "SHADOWSOCKS-OSSH", "UNFRONTED-MEEK-OSSH", "UNFRONTED-MEEK-HTTPS-OSSH", "UNFRONTED-MEEK-SESSION-TICKET-OSSH", "FRONTED-MEEK-OSSH", "FRONTED-MEEK-HTTP-OSSH"]'
  # Diagnostic notices are left at Psiphon's default, off. They are the only notices that
  # name a tunnel's protocol, but on a busy exit they ran to some 25 MB a day, nearly all
  # of it one line per failed user connection; the watchdog reads the protocol from the
  # client's own store instead.
fi

# Load-bearing: one ListenInterface, ours. A second one left behind, or "any", would
# open the proxies to the internet, so the client does not start unless the file says
# exactly what this launcher wrote.
if [ "$(grep -c '"ListenInterface"' "$cfg")" != 1 ] || ! grep -q "^ *\"ListenInterface\": \"$LISTEN\",\$" "$cfg"; then
  echo "@P@-run: psiphon.config does not carry ListenInterface \"$LISTEN\" alone; refusing to start" >&2
  exit 1
fi
chown -R 1000:1000 "$CONF_DIR"

# On the host's network, unprivileged. The health check watches the path xray uses: the
# SOCKS port, or the tun device, whose carrier is up while the client holds it open. The
# image's own watches the HTTP port, which may be off.
if [ "$MODE" = packet ]; then
  HOST=(--device /dev/net/tun --health-cmd "grep -qx 1 /sys/class/net/$TUN_DEV/carrier")
  CLIENT=(-tunDevice "$TUN_DEV" -tunBindInterface "$WAN")
else
  HOST=(--health-cmd "netstat -ltn | grep -q ':${SOCKS_PORT} '")
  CLIENT=()
fi
exec docker run --rm --name "$NAME" \
  --network host --user 1000:1000 "${HOST[@]}" \
  -v "${CONF_DIR}:/config" \
  --entrypoint psiphon "$IMAGE" \
  -config /config/psiphon.config ${CLIENT[@]+"${CLIENT[@]}"}
RUN
chmod 755 "/usr/local/sbin/$P-run"

# ---- region pool ------------------------------------------------------------
put "/usr/local/sbin/$P-advance-region" <<'ADV'
#!/usr/bin/env bash
# Advance EGRESS_REGION to the next country in REGION_POOL. Prints "old -> new" when
# it changes anything, silent when there is no pool.
#
# Only the env file is edited: the launcher writes the region from it into
# psiphon.config on every start.
set -uo pipefail
ENVF=/etc/default/@P@
[ -r "$ENVF" ] && . "$ENVF"
[ -n "${REGION_POOL:-}" ] || exit 0

cur="${EGRESS_REGION:-}"; first=""; nxt=""; take=0
for r in $REGION_POOL; do
  [ -z "$first" ] && first="$r"
  if [ "$take" = 1 ]; then nxt="$r"; break; fi
  [ "$r" = "$cur" ] && take=1
done
# Outside the pool falls to the first entry, which also makes the last one wrap around.
[ -n "$nxt" ] || nxt="$first"
[ "$nxt" = "$cur" ] && exit 0

sed -i "s/^EGRESS_REGION=.*/EGRESS_REGION=$nxt/" "$ENVF"
printf '%s -> %s\n' "${cur:-auto}" "$nxt"
ADV
chmod 0755 "/usr/local/sbin/$P-advance-region"

# ---- gemini check -----------------------------------------------------------
put "/usr/local/sbin/$P-gemini-check" <<'GEM'
#!/usr/bin/env bash
# Asks Gemini itself whether it serves this exit, and prints one line:
#   exit 0  ok            Gemini replied; the line names the place it puts us in
#   exit 1  REFUSED       error 1060: Gemini declines this address
#   exit 2  inconclusive  anything else — never grounds for a rotation
#   exit 3  CAPTCHA       with IMPERSONATE_GEMINI=1 only: Google sends a browser opening
#                         Gemini's page on this exit to its captcha on www.google.com/sorry
#   exit 4  DENIED        the message went to the captcha, so Gemini's verdict is out of
#                         sight, and Google Search places this exit in DENY_REGIONS
#   exit 5  ERROR         IMPERSONATE_GEMINI=1, but curl-impersonate is missing — a broken
#                         install, not a verdict; nothing is asked
# Logged out: the page is fetched for its session fields and cookies, then one message
# is sent and its answer awaited (two minutes at most), both by the path xray uses. Gemini
# can take a minute or more to answer: the packet path bears that silence, while through
# the SOCKS5 the connection has to be kept busy, see below.
#
# With IMPERSONATE_GEMINI=1 the page and the message both go by curl-impersonate as the
# newest Chrome it knows. Google can flag an exit for browsers alone: on one such exit, measured
# within a few minutes, every browser handshake (Chrome, Firefox, Safari) was redirected
# to the captcha, with or without a browser's headers, while plain curl got the page,
# with or without them — the handshake decides. A redirect of the page is a CAPTCHA; a
# redirect of the message only is logged, see below.
#
#   --direct  probe from this host's own address instead of through the tunnel, to
#             tell a burned exit apart from a refusal that follows the whole host.
set -uo pipefail
[ -r /etc/default/@P@ ] && . /etc/default/@P@
# The path xray uses. The packet path: bound to its address, which the routing rule sends
# into the tunnel; -4, as it carries IPv4 only.
hold=0
if [ "${1:-}" = --direct ]; then P=(-4)
elif [ "$MODE" = socks ]; then P=(--socks5-hostname "$BIND:$SOCKS_PORT"); hold=1
else P=(-4 --interface "$TUN_ADDR"); fi
UA='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36'
d="$(mktemp -d)" || { echo "inconclusive (no temp dir)"; exit 2; }
trap 'rm -rf "$d"' EXIT
C=(-s "${P[@]}" -A "$UA" -H 'Accept-Language: en-US,en;q=0.9' -b "$d/jar" -c "$d/jar")

# The browser build sends its own coherent headers, so it gets no -A or -H of ours.
G=(curl "${C[@]}"); imp=0
# The same once more for a second request of one curl run: --next forgets every option.
N=("${C[@]}")
# The installer puts the build in place before it writes the flag, and stops if it
# cannot. Without it a check would only look like one, so it is an error, not a fallback.
if [ "${IMPERSONATE_GEMINI:-0}" = 1 ]; then
  ci=/opt/@P@/curl-impersonate
  n="$(ls "$ci" 2>/dev/null | sed -n 's/^curl_chrome\([0-9][0-9]*\)$/\1/p' | sort -n | tail -1)"
  if [ -z "$n" ] || [ ! -x "$ci/curl-impersonate" ]; then
    echo "ERROR — impersonate-gemini is on, but no curl-impersonate build is in $ci: re-run the installer"; exit 5
  fi
  G=("$ci/curl_chrome$n" -s "${P[@]}" -b "$d/jar" -c "$d/jar"); imp=1
  N=(--compressed --impersonate "chrome$n" -s "${P[@]}" -b "$d/jar" -c "$d/jar")
fi

code="$("${G[@]}" --max-time 30 -o "$d/app" -D "$d/head" -w '%{http_code}' https://gemini.google.com/app 2>/dev/null || true)"
if [ "$imp" = 1 ] && [ "$code" = 302 ] &&
   grep -qiE '^location: *https://[^/]*google\.[a-z.]+/sorry/' "$d/head" 2>/dev/null; then
  echo "CAPTCHA — Google sends a browser on this exit to /sorry, Gemini not asked"; exit 3
fi
bl="$(grep -oE '"cfb2h":"[^"]+"' "$d/app" 2>/dev/null | head -1 | cut -d'"' -f4)"
sid="$(grep -oE '"FdrFJe":"[^"]+"' "$d/app" 2>/dev/null | head -1 | cut -d'"' -f4)"
if [ -z "$bl" ] || [ -z "$sid" ]; then
  echo "inconclusive (page answered ${code:-nothing}, without the session fields)"; exit 2
fi

U='https://gemini.google.com/_/BardChatUi/data/assistant.lamda.BardFrontendService/StreamGenerate'
H=(-H 'Content-Type: application/x-www-form-urlencoded;charset=utf-8'
   -H 'Origin: https://gemini.google.com' -H 'Referer: https://gemini.google.com/' -H 'X-Same-Domain: 1')

# The message went to the captcha, so Gemini's own verdict — a reply or 1060 — is out of
# sight. That is a blind spot: behind it can sit an exit Google places in a denied
# country, where Gemini tells a user signed in "this country isn't supported" while
# this check reads inconclusive. Google Search names the country it places the exit in,
# in the lang attribute of its page ("en-IR"), so it is asked here, and only here.
# Reported by zeroo011 (PR #6): on two exits whose message went to /sorry, Search read
# en-IR and en-RU, and Gemini refused a signed-in user there; on exits where Search read
# the expected country, Gemini served. A bare "en", as on US exits, names no country and
# judges nothing.
sorry_verdict() {
  local sc
  sc="$("${G[@]}" --max-time 25 'https://www.google.com/?hl=en' 2>/dev/null \
        | grep -oE '<html[^>]* lang="[a-z]{2,3}-[A-Z]{2}"' | head -1 | grep -oE '[A-Z]{2}"$' | tr -d '"')"
  case " ${DENY_REGIONS:-} " in
    *" ${sc:-none} "*) echo "DENIED — $1, and Google Search places this exit in $sc"; exit 4 ;;
  esac
  echo "inconclusive ($1; Google Search: ${sc:-no country})"; exit 2
}

M=("${H[@]}" -o "$d/out" -D "$d/mhead" --data-urlencode 'f.req=[null,"[[\"hi\"],null,null]"]'
   "$U?bl=${bl}&f.sid=${sid}&hl=en&_reqid=$(( RANDOM * 10 + 100000 ))&rt=c")
if [ "$hold" = 0 ]; then
  mcode="$("${G[@]}" --max-time 120 -w '%{http_code}' "${M[@]}" 2>/dev/null || true)"
else
  # Through the SOCKS5 Psiphon's servers close a connection on which no byte has moved for
  # 30 s, and Gemini can take a minute or more to answer. So a second request rides the
  # same HTTP/2 connection and keeps it busy: its body trickles one byte every 2 s until
  # the message's transfer is over (its -w line goes to stderr, unbuffered, into $d/w).
  # Google answers that request 400 once its body ends, and the answer is discarded.
  i=0
  while ! grep -q message-done "$d/w" 2>/dev/null && [ "$i" -lt 60 ]; do sleep 2; printf x; i=$((i + 1)); done |
    "${G[@]}" --parallel --max-time 130 -w '%{stderr}message-done %{http_code}\n' "${M[@]}" \
      --next "${N[@]}" "${H[@]}" -X POST -T - --max-time 130 -o /dev/null "$U?rt=c" \
      >/dev/null 2>"$d/w"
  mcode="$(sed -n 's/.*message-done \([0-9]*\).*/\1/p' "$d/w" | head -1)"
fi
# A browser's message sent to the captcha does not rotate by itself; only the Search
# country in sorry_verdict above can decide it. --impersonate-gemini exists
# for the captcha on the page: there Gemini sends a browser to /sorry before anything
# else, and in a split route, where www.google.com leaves from another address, that
# captcha cannot be solved — it locked users out of Gemini. The
# message is another matter. This check sends it anonymously, without an account, and
# on an exit where the anonymous message went to /sorry for hours on end, Gemini kept
# serving its users. So the message goes by the same browser handshake as
# the page, which is only consistent, but its /sorry decides nothing until it is shown to
# reach users. Pointed out by zeroo011 (PR #6): the message used to go by plain curl.
if [ "$imp" = 1 ] && [ "$mcode" = 302 ] &&
   grep -qiE '^location: *https://[^/]*google\.[a-z.]+/sorry/' "$d/mhead" 2>/dev/null; then
  sorry_verdict "the page passed; a browser's anonymous message was sent to /sorry"
fi

# 1060 decides first: a long answer can open with a frame that is not a reply. Served
# means a reply that names the place; 1096 trails every logged-out reply and says
# nothing. The code opens the error's array: once a bare [1060], now [1060,null,"…"].
errs="$(grep -oE 'BardErrorInfo",\[[0-9]+' "$d/out" 2>/dev/null | grep -oE '[0-9]+' | sort -u | tr '\n' ' ')"
case " $errs " in
  *" 1060 "*) echo "REFUSED — Gemini declines this exit (error 1060, no reply)"; exit 1 ;;
esac
where="$(grep -oE '\\"[^"\\]+\\",\\"SWML_DESCRIPTION' "$d/out" 2>/dev/null | head -1 | cut -d'"' -f2 | tr -d '\\')"
[ -n "$where" ] && { echo "ok — Gemini replies, and places this exit in $where"; exit 0; }
if grep -q '"wrb.fr",null,"\[' "$d/out" 2>/dev/null; then
  echo "inconclusive (an answer without a place${errs:+, error ${errs% }})"; exit 2
fi
# A message Google sends to its captcha gets a 302 page in place of an answer. Without
# IMPERSONATE_GEMINI it went by plain curl, and a captcha for curl's handshake says nothing about
# what a browser gets on this exit: told apart from silence in the journal, and decided
# only by the Search country in sorry_verdict above.
if grep -qiE 'https://[^/"]*google\.[a-z.]+/sorry/' "$d/out" 2>/dev/null; then
  sorry_verdict "StreamGenerate sent to /sorry"
fi
echo "inconclusive (no reply${errs:+, error ${errs% }})"; exit 2
GEM
chmod 755 "/usr/local/sbin/$P-gemini-check"

# ---- youtube check ----------------------------------------------------------
put "/usr/local/sbin/$P-youtube-check" <<'YTC'
#!/usr/bin/env bash
# Asks YouTube whether a browser on this exit is sent to Google's captcha, and prints one
# line:
#   exit 0  ok            a browser gets the page of a current video
#   exit 2  inconclusive  anything else — never grounds for a rotation
#   exit 3  CAPTCHA       a browser opening a current video on this exit is sent to the
#                         captcha on www.google.com/sorry
#   exit 5  ERROR         curl-impersonate is missing — a broken install, not a verdict;
#                         nothing is asked
# The watchdog runs it with IMPERSONATE_YOUTUBE=1 only. Both requests go by curl-impersonate
# as the newest Chrome it knows, by the path xray uses, like the watchdog's YouTube page.
#
# The video is the first one YouTube's search gives for "news" with its filters "last hour"
# and "video", read at every run (about 105 KB); the filter leaves Shorts out. It has to be
# a recent one: on one exit, asked five times over seven minutes, the page of a current
# video went to the captcha every time — for plain curl too — while the page of the oldest
# video on YouTube, asked four times in between, kept loading. Of 60 tunnels, 11 sent the
# page of a video less than an hour old to the captcha, and the same 11 that of one ten days
# old, while search itself opened on all 60 (2026-12-28). Up to 2.6 the video came from the
# feed of YouTube's own channel. YouTube's feed server often answers 503, to anyone and for
# any channel — once to 100 requests of 100, 60 of them with no Psiphon in between — and
# with no video the captcha went unwatched.
# Only the response head of the video's page decides. A page that says "Sign in to confirm
# you're not a bot" is not the captcha and judges nothing: for a visitor without an
# account it showed on nearly every exit measured.
set -uo pipefail
[ -r /etc/default/@P@ ] && . /etc/default/@P@
# By the path xray uses, so the verdict is about what users get.
if [ "$MODE" = socks ]; then S=(--socks5-hostname "$BIND:$SOCKS_PORT"); else S=(-4 --interface "$TUN_ADDR"); fi
ci=/opt/@P@/curl-impersonate
n="$(ls "$ci" 2>/dev/null | sed -n 's/^curl_chrome\([0-9][0-9]*\)$/\1/p' | sort -n | tail -1)"
if [ -z "$n" ] || [ ! -x "$ci/curl-impersonate" ]; then
  echo "ERROR — no curl-impersonate build is in $ci: re-run the installer"; exit 5
fi
G=("$ci/curl_chrome$n" -s "${S[@]}")
d="$(mktemp -d)" || { echo "inconclusive (no temp dir)"; exit 2; }
trap 'rm -rf "$d"' EXIT
SORRY='^location: *https://[^/]*(google\.[a-z.]+|youtube\.com)/sorry/'

"${G[@]}" --max-time 20 -D "$d/shead" -o "$d/search" \
  'https://www.youtube.com/results?search_query=news&sp=EgQIARAB' 2>/dev/null
if grep -qiE "$SORRY" "$d/shead" 2>/dev/null; then
  echo "CAPTCHA — Google sends a browser on this exit to /sorry (YouTube's search)"; exit 3
fi
id="$(grep -oE '"url":"/watch\?v=[A-Za-z0-9_-]{11}' "$d/search" 2>/dev/null | head -1 | cut -c17-27)"
if [ -z "$id" ]; then
  sc="$(sed -n '1s/^HTTP[^ ]* \([0-9]*\).*/\1/p' "$d/shead" 2>/dev/null)"
  echo "inconclusive (YouTube's search answered ${sc:-nothing}, without a video)"; exit 2
fi

"${G[@]}" --max-time 20 -D "$d/whead" -o /dev/null "https://www.youtube.com/watch?v=$id" 2>/dev/null
if grep -qiE "$SORRY" "$d/whead" 2>/dev/null; then
  echo "CAPTCHA — Google sends a browser opening a current video on this exit to /sorry"; exit 3
fi
vc="$(sed -n '1s/^HTTP[^ ]* \([0-9]*\).*/\1/p' "$d/whead" 2>/dev/null)"
[ "$vc" = 200 ] && { echo "ok — a browser gets the page of a current video"; exit 0; }
echo "inconclusive (the video page answered ${vc:-nothing})"; exit 2
YTC
chmod 755 "/usr/local/sbin/$P-youtube-check"

# ---- watchdog ---------------------------------------------------------------
put "/usr/local/sbin/$P-watchdog" <<'WD'
#!/usr/bin/env bash
# Rotation triggers. Each rotates at the first failure except a slow tunnel (5), which
# waits for FAIL_THRESHOLD failures in a row — two, or one with --turbo:
#   1. tunnel dead       — nothing answers through it: packet-dead or socks-dead, by the
#      path the instance has.
#   2. denied country    — Google places the exit in DENY_REGIONS. Checked first. Not
#      asked with SEEK_GL_RU=1, nor is 3: there only trigger 10 judges the verdict. With
#      IGNORE_GOOGLE=1 nothing here that is Google's opinion of the exit is asked: 2, 3
#      and 6 to 10. What is left is 1, 4 and 5.
#   3. country mismatch  — Google's verdict ("GL":"XX" in YouTube's page source) is not
#      the country Psiphon reports for the server. Such an address is one Google has
#      reclassified, and it breaks Google's AI services: of 59 exits measured in one
#      night, all 12 mismatched ones broke Gemini or AI Studio, while genuine US exits,
#      where both sides say US, all worked. The fault is the disagreement, not any
#      country — so there is no allow-list of verdicts.
#   4. stalled tunnel    — a small request is answered, yet YouTube's page does not
#      come at all. Judged by the absence of a response, so a captcha is not a stall.
#   5. slow tunnel       — the exit carries almost nothing. Psiphon picks its server
#      per tunnel, so a bad pick stays until something forces a reconnect. Judged
#      from the first check, which after a rotation comes as soon as the new tunnel
#      answers: on a test box, 123 fresh tunnels downloaded as fast in their first
#      second as 30 s later (median ratio 1.0), 15 of them 4 minutes later too (0.94).
#      Measured on a download of BULK_TEST_MB after its first byte, so a queue in a
#      busy tunnel is logged but not read as slowness. At 0 it is not judged at all: the
#      only rate left is the YouTube page's, and when that reads slow, it is wrong in 78%
#      of cases.
#   6. Gemini refuses    — asked at every check, like everything above, except with
#      SEEK_GL_RU=1, where every exit kept is one Gemini refuses; Gemini keeps a
#      geo-check of its own, and its answer about an exit can change while the tunnel
#      lasts. Error 1060 rotates at once, without waiting for a second failure.
#   7. Gemini captcha    — with IMPERSONATE_GEMINI=1 only: the Gemini check's page,
#      fetched with a browser's handshake, is redirected to www.google.com/sorry. Where
#      that host leaves from another address, the captcha cannot be solved, so it rotates
#      at once. No request is added: it is the page the Gemini check fetches anyway. Its
#      message goes with the same handshake, but a redirect of the message alone is only
#      logged.
#   8. denied behind the captcha — the Gemini check's message is sent to /sorry, which
#      hides Gemini's own verdict, and Google Search places the exit in DENY_REGIONS.
#      Search is asked only then. Rotates at once.
#   9. YouTube captcha   — with IMPERSONATE_YOUTUBE=1 only: the page of a current YouTube
#      video, opened with a browser's handshake, is redirected to www.google.com/sorry.
#      Rotates at once. Asked before Gemini: an exit it rotates is not asked further.
#  10. not RU            — with SEEK_GL_RU=1 only: Google's verdict about the exit is
#      readable and is not RU. Rotates at once. An unreadable verdict judges nothing.
# After a rotation the run waits for the new tunnel to answer — up to 45 s — and checks
# it at once, in the same run; a decisive failure rotates again. Only a tunnel that
# passes, or reads slow for the first time, ends the run, and the timer counts its five
# minutes from there: a slow tunnel gets its second check five minutes after its first.
# With --turbo a slow reading rotates again too, so only a tunnel that passes ends the run.
# A new tunnel that did not name its exit is asked once, not twice — see the end.
# With a pool (TUNNEL_POOL_SIZE > 1) the country and the rate are judged for every tunnel,
# known by its exit: see pool_check. SOCKS is dead only when every tunnel is, the captcha
# and Gemini checks ride whichever tunnel takes their connection, and a rotation restarts
# the whole pool.
set -uo pipefail
. /etc/default/@P@
LOG=/var/log/@P@-watchdog.log
STATE=/var/lib/@P@-watchdog.state
# By the path xray uses, so the verdict is about what users get.
if [ "$MODE" = socks ]; then S=(--socks5-hostname "$BIND:$SOCKS_PORT"); else S=(-4 --interface "$TUN_ADDR"); fi
touch "$LOG" 2>/dev/null
log() { printf '%s %s\n' "$(date -Is)" "$*" >> "$LOG"; }

# A switched-on impersonation without its build is a broken install. The installer never
# leaves one, so nothing here works around it: the watchdog stops, judges and rotates
# nothing, and its unit fails until the installer is run again.
if [ "${IMPERSONATE_YOUTUBE:-0}" = 1 ] || [ "${IMPERSONATE_GEMINI:-0}" = 1 ]; then
  ci=/opt/@P@/curl-impersonate
  if [ ! -x "$ci/curl-impersonate" ] || ! ls "$ci" 2>/dev/null | grep -qE '^curl_chrome[0-9]+$'; then
    log "ERROR: impersonation is on, but no curl-impersonate build is in $ci — the watchdog does nothing until the installer is run again"
    echo "ERROR: no curl-impersonate build in $ci — re-run the installer" >&2
    exit 1
  fi
fi

# Every tunnel the client brings up, with its protocol: after a rotation, after the
# client's own reconnect inside a running container, after any restart. The client
# stores the parameters of each tunnel that connected, one record per server, with the
# time it connected and its protocol; the record outlives the container. Each tunnel is
# logged once. The first run after an install starts from the container's own start.
SEEN=/var/lib/@P@-watchdog.seen
DB="${CONF_DIR:-/opt/@P@/config}/ca.psiphon.PsiphonTunnel.tunnel-core/datastore/psiphon.boltdb"
log_tunnels() {
  local last="" max ts proto ns
  [ -r "$SEEN" ] && last="$(cat "$SEEN" 2>/dev/null)"
  if ! [[ "$last" =~ ^[0-9]+$ ]]; then
    last="$(date -d "$(docker inspect -f '{{.State.StartedAt}}' "${NAME:-@P@}" 2>/dev/null)" +%s%N 2>/dev/null)"
    [[ "$last" =~ ^[0-9]+$ ]] || return 0
    last=$(( last - 60000000000 ))
  fi
  [ -r "$DB" ] || return 0
  max="$last"
  # Times carry nanoseconds of varying length, so they are compared as numbers.
  while read -r ns proto ts; do
    [ "$ns" -gt "$last" ] || continue
    log "tunnel up: $proto (connected at $ts)"
    [ "$ns" -gt "$max" ] && max="$ns"
  done < <(grep -aoE '"LastUsedTimestamp":"[^"]+"[^{}]{0,600}"TunnelProtocol":"[A-Z0-9-]+"' "$DB" 2>/dev/null \
             | sed -E 's/"LastUsedTimestamp":"([^"]+)".*"TunnelProtocol":"([^"]+)"/\1 \2/' | sort -u \
             | while read -r ts proto; do
                 printf '%s %s %s\n' "$(date -d "$ts" +%s%N 2>/dev/null || echo 0)" "$proto" "$ts"
               done | sort -n)
  printf '%s\n' "$max" > "$SEEN"
}

fails=0; tunnel=""
[ -r "$STATE" ] && . "$STATE"
log_tunnels

# The tunnel this check is about. A restart during the check — the installer, `rotate`,
# `region` — leaves readings that belong to neither tunnel, and a decisive failure among
# them would rotate the fresh one for nothing, so such a check is not judged.
started="$(docker inspect -f '{{.State.StartedAt}}' "${NAME:-@P@}" 2>/dev/null)"
# Failures belong to the tunnel they were counted on. Whatever restarted it — this
# watchdog's own rotation, the installer, `rotate`, `region`, systemctl — the fresh tunnel
# starts from zero instead of inheriting a slow reading that was never its own.
[ "$tunnel" = "$started" ] || fails=0

alive=0; t204=""
# Retry once, so a check racing a (re)start does not log a failure that never was. Not for
# a new tunnel of this watchdog's own rotation that has not answered already: "once".
tries=2; [ "${1:-}" = once ] && tries=1
for attempt in $(seq "$tries"); do
  r204="$(curl -s -o /dev/null --max-time 20 "${S[@]}" -w '%{http_code} %{time_total}' \
          https://www.gstatic.com/generate_204 2>/dev/null || true)"
  [ "${r204%% *}" = "204" ] && { alive=1; t204="${r204##* }"; break; }
  [ "$attempt" -lt "$tries" ] && sleep 15
done

# A pool (TUNNEL_POOL_SIZE > 1, the SOCKS5 only): every tunnel is judged on its own. New
# connections are dealt out across the tunnels, so repeated requests reach each of them,
# and two answers name the exit they came through: YouTube's page carries the address it
# saw ("remoteHost") beside its verdict ("GL"), and Cloudflare's test download names it in
# a header (cf-meta-ip). A Psiphon server's address is often not its exit's, so a tunnel is
# known by its exit only. One bad tunnel fails the check; the rotation renews them all.
# Returns 1, and the check goes on as for one tunnel, when the pages come without the
# address or no download names its exit: a change on YouTube's or Cloudflare's side must
# not read as a dead pool and rotate it again and again.
declare -A PGL=() PKB=()
pool_check() {
  local want i page g h code size first total ip k n hf bad="" slow="" r anygl=0
  declare -gA PGL=() PKB=()
  want="$(docker logs "${NAME:-@P@}" 2>&1 | grep -oE '"count":[0-9]+\},"noticeType":"Tunnels"' \
          | tail -1 | grep -oE '[0-9]+' | head -1)"
  [[ "$want" =~ ^[0-9]+$ ]] && [ "$want" -ge 1 ] || want="$TUNNEL_POOL_SIZE"
  sr="$(docker logs "${NAME:-@P@}" 2>&1 | grep -oE '"serverRegion":"[A-Z]{2}"' | tail -1 | cut -d'"' -f4)"
  for i in $(seq $(( 4 * TUNNEL_POOL_SIZE ))); do
    page="$(LC_ALL=C curl -s --max-time 25 "${S[@]}" -H 'Accept-Language: en-US' \
            https://www.youtube.com/ 2>/dev/null | tr -d '\0')"
    g="$(grep -aoE '"GL":"[A-Z]{2}"' <<<"$page" | head -1 | cut -d'"' -f4)"
    h="$(grep -aoE '"remoteHost":"[^"]+"' <<<"$page" | head -1 | cut -d'"' -f4)"
    [ -n "$g" ] && anygl=1
    [ -n "$g" ] && [ -n "$h" ] && PGL[$h]="$g"
    [ "${#PGL[@]}" -ge "$want" ] && break
  done
  if [ "${#PGL[@]}" = 0 ]; then
    if [ "$anygl" = 1 ]; then
      log "pool: YouTube's page named no exit; this check judges the pool as one tunnel"
      return 1
    fi
    reason="stalled-tunnel (no YouTube page in $(( 4 * TUNNEL_POOL_SIZE )) tries while generate_204 answered)"
    return 0
  fi
  [ "${#PGL[@]}" -lt "$want" ] && log "pool: ${#PGL[@]} of $want tunnels reached in $(( 4 * TUNNEL_POOL_SIZE )) tries; the rest wait for the next check"
  # What decides at once comes first. A country that fails rotates the whole pool, so no
  # rate is needed then, as for one tunnel.
  for k in "${!PGL[@]}"; do
    g="${PGL[$k]}"; r=""
    if [ "${SEEK_GL_RU:-0}" = 1 ]; then
      [ "$g" = RU ] || r="not-gl-ru (Google sees $g at exit $k; this tunnel looks for RU)"
    elif [ "${IGNORE_GOOGLE:-0}" != 1 ]; then
      case " ${DENY_REGIONS:-} " in
        *" $g "*) r="denied-country (Google sees $g at exit $k — sanctioned or Google-blocked)" ;;
      esac
      [ -z "$r" ] && [ -n "$sr" ] && [ "$g" != "$sr" ] && r="country-mismatch (Google sees $g at exit $k, the server is in $sr)"
    fi
    [ -n "$r" ] && [ -z "$bad" ] && bad="$r"
  done
  # The rate of each exit: BULK_TEST_MB from Cloudflare, counted from the first byte on,
  # as the single tunnel's download is. One that comes through an exit measured already is
  # read to its end like the rest. Cut at its headers, as in 2.1-2.3, it cost anything from
  # 0.4 to 3.7 MB at this window, no limit to count on; BULK_TEST_MB is the setting for that.
  if [ -z "$bad" ] && [ "${BULK_TEST_MB:-0}" -gt 0 ]; then
    hf="$(mktemp)"
    for i in $(seq $(( 4 * TUNNEL_POOL_SIZE ))); do
      read -r code size first total <<<"$(curl -s -o /dev/null -D "$hf" --max-time 25 "${S[@]}" \
        -w '%{http_code} %{size_download} %{time_starttransfer} %{time_total}' \
        "https://speed.cloudflare.com/__down?bytes=$(( BULK_TEST_MB * 1048576 ))" 2>/dev/null)"
      ip="$(tr -d '\r' < "$hf" | sed -n 's/^[Cc][Ff]-[Mm][Ee][Tt][Aa]-[Ii][Pp]: *//p' | head -1)"
      if [ "${code:-000}" = 200 ] && [ -n "$ip" ] && [ -z "${PKB[$ip]:-}" ]; then
        PKB[$ip]="$(awk -v s="${size:-0}" -v f="${first:-0}" -v t="${total:-0}" \
                    'BEGIN { d = t - f; print ((d > 0 && s > 0) ? int(s / d / 1024) : 0) }')"
      fi
      n=0; for k in "${!PGL[@]}"; do [ -n "${PKB[$k]:-}" ] && n=$((n + 1)); done
      [ "$n" -ge "${#PGL[@]}" ] && break
    done
    rm -f "$hf"
    if [ "${#PKB[@]}" = 0 ]; then
      log "pool: no download named its exit; this check judges the pool as one tunnel"
      declare -gA PGL=(); return 1
    fi
  fi
  # Each exit on its own: its rate against the floor, and a line in the journal.
  for k in "${!PGL[@]}"; do
    g="${PGL[$k]}"
    if [ -n "${PKB[$k]:-}" ] && [ "${MIN_THROUGHPUT_KBPS:-0}" -gt 0 ] &&
       [ "${PKB[$k]}" -lt "$MIN_THROUGHPUT_KBPS" ]; then
      slow="slow-tunnel (${PKB[$k]} KB/s < ${MIN_THROUGHPUT_KBPS} KB/s floor at exit $k)"
    fi
    if [ -n "${PKB[$k]:-}" ]; then
      log "throughput ${PKB[$k]} KB/s (country $g, server ${sr:-?}, exit $k; ${#PGL[@]} of $want tunnels seen)"
    elif [ -n "$bad" ]; then
      log "country $g, server ${sr:-?}, exit $k; ${#PGL[@]} of $want tunnels seen (no download: the pool rotates for its country)"
    elif [ "${BULK_TEST_MB:-0}" -gt 0 ]; then
      log "country $g, server ${sr:-?}, exit $k; ${#PGL[@]} of $want tunnels seen; its download did not come"
    else
      log "country $g, server ${sr:-?}, exit $k; ${#PGL[@]} of $want tunnels seen (no download: BULK_TEST_MB=0)"
    fi
  done
  reason="${bad:-$slow}"
  gl="$(printf '%s\n' "${PGL[@]}" | sort -u | paste -sd/)"
  return 0
}

reason=""; gl=""; sr=""; kbps=""; bulk=""; tn=""; pooltag=""
if [ "$alive" = 0 ]; then
  reason="$MODE-dead"
elif [ "${MODE:-}" = socks ] && [ "${TUNNEL_POOL_SIZE:-1}" -gt 1 ] && pool_check; then
  :
else
  # One fetch serves the country verdict and the throughput.
  ytf="$(mktemp)"
  probe="$(LC_ALL=C curl -s --max-time 25 "${S[@]}" -H 'Accept-Language: en-US' \
           -o "$ytf" -w '%{speed_download} %{http_code}' https://www.youtube.com/ 2>/dev/null || echo '0 000')"
  spd="${probe%% *}"; ytcode="${probe##* }"
  gl="$(grep -oE '"GL":"[A-Z]{2}"' "$ytf" 2>/dev/null | head -1 | cut -d'"' -f4)"
  got="$(stat -c %s "$ytf" 2>/dev/null || echo 0)"
  rm -f "$ytf"
  kbps=$(( ${spd%%.*} / 1024 ))
  # The server's own country, as Psiphon announced it for the current tunnel.
  sr="$(docker logs "${NAME:-@P@}" 2>&1 | grep -oE '"serverRegion":"[A-Z]{2}"' | tail -1 | cut -d'"' -f4)"
  if [ -n "$gl" ] && [ "${SEEK_GL_RU:-0}" = 1 ]; then
    # The one verdict wanted; the server's own country is never RU, so no mismatch rule.
    [ "$gl" = RU ] || reason="not-gl-ru (Google sees $gl; this tunnel looks for RU)"
  elif [ -n "$gl" ] && [ "${IGNORE_GOOGLE:-0}" != 1 ]; then
    case " ${DENY_REGIONS:-} " in
      *" $gl "*) reason="denied-country (Google sees $gl — sanctioned or Google-blocked)" ;;
    esac
    # Either side unread is not a mismatch: judging on a missing value rotates for nothing.
    if [ -z "$reason" ] && [ -n "$sr" ] && [ "$gl" != "$sr" ]; then
      reason="country-mismatch (Google sees $gl, the server is in $sr)"
    fi
  fi
  if [ -z "$reason" ] && [ "$ytcode" = "000" ]; then
    reason="stalled-tunnel (no HTTP response in 25s while generate_204 answered)"
  fi
  # The rate the floor judges: part of a large download, counted from its first byte.
  # A busy tunnel queues — every first byte may wait seconds — while a download already
  # flowing still runs fast; the page is timed with that wait and would read it as
  # slowness. If the download itself is unavailable, the page is judged, so an outage on
  # Cloudflare's side cannot rotate forever — and there the page is mostly right: of 60
  # such tunnels it called slow, 51 were slow, dead or without a download again at the
  # next check. Until 2.0 the download was part of Chrome's installer from dl.google.com;
  # through the same tunnels Cloudflare's test read about a quarter higher, at every speed
  # alike.
  if [ -z "$reason" ] && [ "${BULK_TEST_MB:-0}" -gt 0 ]; then
    read -r bcode bgot bfirst btotal <<<"$(curl -s -o /dev/null --max-time 25 "${S[@]}" \
      -w '%{http_code} %{size_download} %{time_starttransfer} %{time_total}' \
      "https://speed.cloudflare.com/__down?bytes=$(( BULK_TEST_MB * 1048576 ))" 2>/dev/null)"
    case "${bcode:-000}" in
      200)
        bkbps="$(awk -v s="${bgot:-0}" -v f="${bfirst:-0}" -v t="${btotal:-0}" \
                 'BEGIN { d = t - f; print ((d > 0 && s > 0) ? int(s / d / 1024) : 0) }')"
        bulk="download $(( ${bgot:-0} / 1024 )) KB at ${bkbps} KB/s after the first byte (${bfirst}s), page ${kbps} KB/s"
        kbps="$bkbps" ;;
      *) bulk="download unavailable (HTTP ${bcode:-000}), the page judged" ;;
    esac
  fi
  [ "${BULK_TEST_MB:-0}" -gt 0 ] || bulk="the page's rate, not judged (BULK_TEST_MB=0)"
  # A partial download still counts once it carries enough bytes for a rate to mean
  # anything — a truncated fetch is itself a symptom. At BULK_TEST_MB=0 the page's rate
  # would be the only one, and it reads a queue as slowness (trigger 5): not judged.
  if [ -z "$reason" ] && [ "${BULK_TEST_MB:-0}" -gt 0 ] && [ "${MIN_THROUGHPUT_KBPS:-0}" -gt 0 ] &&
     [ "$got" -ge 50000 ]; then
    if [ "$kbps" -lt "${MIN_THROUGHPUT_KBPS}" ]; then
      reason="slow-tunnel (${kbps} KB/s < ${MIN_THROUGHPUT_KBPS} KB/s floor)"
    fi
  fi
fi

# Only a slow reading can be a passing dip, so only it waits for a second one in a row
# (unless FAIL_THRESHOLD is 1, the turbo mode).
# A dead or stalled tunnel and a country failure rotate at once: in four nodes' logs the next
# check found Google's verdict unchanged 173 times out of 173 and a dead or stalled
# tunnel still failing 98 times out of 113 — carrying nothing meanwhile — while a slow
# one had recovered 387 times out of 755.
decisive=0
case "$reason" in
  packet-dead*|socks-dead*|stalled-tunnel*|denied-country*|country-mismatch*|not-gl-ru*) decisive=1 ;;
esac

# YouTube's captcha, with IMPERSONATE_YOUTUBE=1, is asked at every check, before Gemini.
# A tunnel already failing decisively is rotated anyway, so it is not asked.
if [ "${IMPERSONATE_YOUTUBE:-0}" = 1 ] && [ "$alive" = 1 ] && [ "$decisive" = 0 ]; then
  yt="$(/usr/local/sbin/@P@-youtube-check)"; yrc=$?
  log "youtube: $yt"
  if [ "$yrc" = 3 ]; then
    decisive=1
    reason="youtube-captcha (a browser opening a YouTube video on this exit is sent to /sorry — decisive)${reason:+; also $reason}"
  fi
fi

# Gemini is asked at every check: its answer about an exit can change while the tunnel
# lasts. A tunnel already failing decisively is rotated anyway, so it is not asked; nor
# is one that SEEK_GL_RU keeps, since Gemini refuses every exit Google places in Russia;
# nor any with IGNORE_GOOGLE=1.
if [ "$alive" = 1 ] && [ "$decisive" = 0 ] && [ "${SEEK_GL_RU:-0}" != 1 ] && [ "${IGNORE_GOOGLE:-0}" != 1 ]; then
  gem="$(/usr/local/sbin/@P@-gemini-check)"; grc=$?
  log "gemini: $gem"
  if [ "$grc" = 1 ]; then
    decisive=1
    reason="gemini-refused (error 1060 — one refusal is decisive)${reason:+; also $reason}"
  elif [ "$grc" = 3 ]; then
    decisive=1
    reason="gemini-captcha (a browser opening Gemini on this exit is sent to /sorry — decisive)${reason:+; also $reason}"
  elif [ "$grc" = 4 ]; then
    decisive=1
    reason="gemini-denied (its message is sent to /sorry and Google Search places the exit in a denied country — decisive)${reason:+; also $reason}"
  fi
fi

if [ "$started" != "$(docker inspect -f '{{.State.StartedAt}}' "${NAME:-@P@}" 2>/dev/null)" ]; then
  log "check not judged: the tunnel restarted during it${reason:+ (it read: $reason)}"
  exit 0
fi

if [ -z "$reason" ]; then
  [ "$fails" -gt 0 ] && log "recovered (exit $(curl -s --max-time 15 "${S[@]}" https://api.ipify.org 2>/dev/null), country ${gl:-?})"
  fails=0
else
  fails=$(( fails + 1 ))
fi
[ -n "$reason" ] && log "check failed ($reason), $fails in a row"
[ -n "$kbps" ] && log "throughput ${kbps} KB/s (country ${gl:-?}, server ${sr:-?}${pooltag})${bulk:+; $bulk}${t204:+; generate_204 in ${t204}s}"

if [ "$fails" -ge "${FAIL_THRESHOLD:-2}" ] || [ "$decisive" = 1 ]; then
  # The exits being left: in a pool every exit the check reached, one request reaches one.
  # A dead tunnel names none, and asking it would only add to the time without one.
  if [ "${#PGL[@]}" -gt 0 ]; then old="$(printf '%s\n' "${!PGL[@]}" | sort | paste -sd' ')"
  elif [ "$alive" = 0 ]; then old="?"
  else old="$(curl -s --max-time 15 "${S[@]}" https://api.ipify.org 2>/dev/null || echo '?')"; fi
  if [ "${#PGL[@]}" -gt 0 ]; then log "rotating away from exits $old"; else log "rotating away from exit $old"; fi
  moved="$(/usr/local/sbin/@P@-advance-region 2>/dev/null)"
  [ -n "$moved" ] && log "region $moved"
  # The client keeps the servers it knows in its config directory, and a plain restart
  # kept bringing it back to the same server in the country: rotations through a pool of
  # four countries kept landing on the same four exits — in one journal, 13 rotations
  # into one country over two days all came back to one server — and a pool with no good
  # exit among them never left it. Emptied, the directory is seeded again by the
  # launcher, and the client draws a server afresh.
  systemctl stop @P@.service
  c="${CONF_DIR:-/opt/@P@/config}"
  rm -rf "${c:?}"/*; mkdir -p "$c"; chown -R 1000:1000 "$c"
  systemctl start @P@.service
  # The new exit is judged as soon as its tunnel answers — in its first seconds it reads
  # as it will later (trigger 5) — so a failure that rotates costs seconds, not five minutes.
  # It used to wait 45 s for the tunnel; that is the most it waits now.
  answered=0; deadline=$(( $(date +%s) + 45 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    [ "$(curl -s -o /dev/null --max-time 3 "${S[@]}" -w '%{http_code}' \
          https://www.gstatic.com/generate_204 2>/dev/null)" = 204 ] && { answered=1; break; }
    sleep 1
  done
  # The client stores a tunnel's record — the one log_tunnels reads its protocol from —
  # about a second after the tunnel answers; checked sooner, a tunnel rejected within
  # seconds would leave no "tunnel up" line at all. Five seconds change no verdict: on the
  # test box the first second read like 30 s later.
  sleep 5
  if [ "$answered" = 0 ]; then new="?"
  elif [ "${MODE:-}" = socks ] && [ "${TUNNEL_POOL_SIZE:-1}" -gt 1 ]; then
    new="$(for i in $(seq $(( 3 * TUNNEL_POOL_SIZE ))); do curl -s --max-time 10 "${S[@]}" https://api.ipify.org 2>/dev/null; echo; done \
           | grep . | sort -u | paste -sd' ')"; new="${new:-?}"
  else new="$(curl -s --max-time 20 "${S[@]}" https://api.ipify.org 2>/dev/null || echo '?')"; fi
  log "rotated: $old -> $new"
  log_tunnels
  # Recorded against the old tunnel, so the check of the new one starts from zero.
  printf "fails=%s\ntunnel=%s\n" "$fails" "$started" > "$STATE"
  # A new tunnel that did not name its exit is almost always dead: of 62 such in one host's
  # journals 52 were, and the other 10 failed their check. It still gets a check — the
  # address service itself can be down — but one request, without the pause and the repeat.
  [ "$new" = "?" ] && exec "$0" once
  exec "$0"
fi

# Recorded against the tunnel this check judged.
printf "fails=%s\ntunnel=%s\n" "$fails" "$started" > "$STATE"
WD
chmod 755 "/usr/local/sbin/$P-watchdog"
touch "/var/log/$P-watchdog.log"

# ---- management CLI ---------------------------------------------------------
put "/usr/local/sbin/$P" <<'CLI'
#!/usr/bin/env bash
set -uo pipefail
# Sourced defensively, so a half-finished uninstall can still be finished.
[ -r /etc/default/@P@ ] && . /etc/default/@P@
IMAGE="${IMAGE:-swarupsengupta2007/psiphon:latest}"
NAME="${NAME:-@P@}"
CONF_DIR="${CONF_DIR:-/opt/@P@/config}"
MODE="${MODE:-packet}"
TUN_DEV="${TUN_DEV:-@P@}"
TUN_ADDR="${TUN_ADDR:-}"
TUN_ADDR6="${TUN_ADDR6:-}"
TUN_TABLE="${TUN_TABLE:-}"
# The path xray uses.
if [ "$MODE" = socks ]; then S=(--socks5-hostname "${BIND:-}:${SOCKS_PORT:-}"); else S=(-4 --interface "$TUN_ADDR"); fi

# The next rotation leaves a region that is not in the pool for the pool's first country.
note_outside_pool() {
  [ -n "${REGION_POOL:-}" ] || return 0
  case " $REGION_POOL " in
    *" ${EGRESS_REGION:-} "*) : ;;
    *) echo "note      : current region ${EGRESS_REGION:-auto} is outside the pool;"
       echo "            the next rotation moves to ${REGION_POOL%% *}" ;;
  esac
}

# Starts the client on an empty config directory. The client keeps the servers it knows
# there, and a plain restart kept bringing it back to the same server in the country;
# emptied, the directory is seeded again by the launcher from /etc/default/@P@ — the
# new region too.
fresh_start() {
  systemctl stop @P@.service
  rm -rf "${CONF_DIR:?}"/*; mkdir -p "$CONF_DIR"; chown -R 1000:1000 "$CONF_DIR"
  systemctl start @P@.service
}

status() {
  echo "container : $(docker ps --filter "name=^${NAME}$" --format '{{.Status}}' || echo 'DOWN')"
  echo "service   : $(systemctl is-active @P@.service) / $(systemctl is-enabled @P@.service 2>/dev/null)"
  echo "watchdog  : $(systemctl is-active @P@-watchdog.timer) / $(systemctl is-enabled @P@-watchdog.timer 2>/dev/null)"
  [ "${FAIL_THRESHOLD:-2}" = 1 ] && echo "turbo     : on   (--turbo: a slow tunnel is rotated at its first slow check)"
  if [ "$MODE" = socks ]; then
    echo "path      : SOCKS5, ${BIND}:${SOCKS_PORT}"
  else
    # The IPv6 address only if the device has it: on a host with IPv6 off it has not.
    a6=""
    [ -n "$TUN_ADDR6" ] && case "$(ip -6 addr show dev "$TUN_DEV" 2>/dev/null)" in
      *"inet6 $TUN_ADDR6/"*) a6=" and $TUN_ADDR6" ;;
    esac
    echo "path      : packet, ${TUN_ADDR}${a6} on ${TUN_DEV}"
  fi
  echo "region    : ${EGRESS_REGION:-auto}   (requested)"
  [ -n "${REGION_POOL:-}" ] && echo "pool      : ${REGION_POOL}   (each rotation advances one step)"
  if [ "${SEEK_GL_RU:-0}" = 1 ]; then
    echo "seek      : RU   (--seek-gl-ru: only an exit Google places in Russia is kept)"
  elif [ "${IGNORE_GOOGLE:-0}" = 1 ]; then
    echo "google    : ignored   (--ignore-google: only a dead, stalled or slow tunnel rotates)"
  elif [ -n "${DENY_REGIONS:-}" ]; then
    echo "deny      : ${DENY_REGIONS}   (an exit Google places there is rejected, checked first)"
  fi
  if [ "$MODE" = socks ]; then
    if [ "${PUBLISH_HTTP:-1}" = 1 ]; then
      echo "http      : ${BIND}:${HTTP_PORT}   (unused by xray; handy for curl -x)"
    else
      echo "http      : off"
    fi
  fi
  local sr gl tn
  sr="$(docker logs "$NAME" 2>&1 | grep -oE '"serverRegion":"[A-Z]{2}"' | tail -1 | cut -d'"' -f4)"
  echo "server    : ${sr:-?}   (the country Psiphon reports for this exit)"
  tn="$(docker logs "$NAME" 2>&1 | grep -oE '"count":[0-9]+\},"noticeType":"Tunnels"' \
        | tail -1 | grep -oE '[0-9]+' | head -1)"
  if [ "$MODE" = socks ]; then
    echo "tunnels   : ${tn:-0} up, pool of ${TUNNEL_POOL_SIZE:-1}   (the client's last count)"
  else
    echo "tunnels   : ${tn:-0} up   (the client's last count; the packet path runs over one)"
  fi
  echo -n "limits    : "; docker logs "$NAME" 2>&1 | grep -o '"downstreamBytesPerSecond":[0-9]*' | tail -1 || echo 'n/a'
  echo -n "exit IP   : "; curl -s --max-time 20 "${S[@]}" https://api.ipify.org 2>/dev/null || echo 'UNREACHABLE'; echo
  gl="$(curl -s --max-time 25 "${S[@]}" -H 'Accept-Language: en-US' https://www.youtube.com/ 2>/dev/null \
        | grep -oE '"GL":"[A-Z]{2}"' | head -1 | cut -d'"' -f4)"
  # The same judgement the watchdog makes, so the two never disagree.
  gl_verdict=""
  if [ "${SEEK_GL_RU:-0}" = 1 ]; then
    if [ "$gl" = RU ]; then gl_verdict="the verdict this tunnel looks for"
    elif [ -n "$gl" ]; then gl_verdict="not RU — the watchdog will rotate"; fi
  elif [ "${IGNORE_GOOGLE:-0}" = 1 ]; then
    gl_verdict="Google's own verdict about this exit, ignored"
  else
    case " ${DENY_REGIONS:-} " in *" ${gl:-none} "*) gl_verdict="DENIED — the watchdog will rotate" ;; esac
  fi
  if [ "${SEEK_GL_RU:-0}" != 1 ] && [ -z "$gl_verdict" ] && [ -n "$gl" ] && [ -n "$sr" ] && [ "$gl" != "$sr" ]; then
    gl_verdict="does NOT match the server's $sr — the watchdog will rotate"
  fi
  # Not folded into a default expansion: an apostrophe inside it opens a quote.
  [ -n "$gl_verdict" ] || gl_verdict="Google's own verdict about this exit"
  echo "country   : ${gl:-?}   ($gl_verdict)"
  local w=""
  [ "${IMPERSONATE_YOUTUBE:-0}" = 1 ] && w="YouTube"
  [ "${IMPERSONATE_GEMINI:-0}" = 1 ] && w="${w:+$w and }Gemini"
  if [ -n "$w" ]; then
    echo "captcha   : watched on $w — pages go as a browser's (curl-impersonate $(cat /opt/@P@/curl-impersonate/VERSION 2>/dev/null || echo 'MISSING'))"
  fi
  # Their exit status is a verdict, not a failure of status: the installer runs status
  # under set -e, and an inconclusive check (2) ended it before the outbounds.
  if [ "${IMPERSONATE_YOUTUBE:-0}" = 1 ]; then
    echo -n "youtube   : "; /usr/local/sbin/@P@-youtube-check || true
  fi
  if [ "${SEEK_GL_RU:-0}" = 1 ]; then
    echo "gemini    : not asked (--seek-gl-ru: Gemini refuses every exit Google places in Russia)"
  elif [ "${IGNORE_GOOGLE:-0}" = 1 ]; then
    echo "gemini    : not asked (--ignore-google)"
  else
    echo -n "gemini    : "; /usr/local/sbin/@P@-gemini-check || true
  fi
}

case "${1:-status}" in
  status) status ;;
  rotate)
    echo "rotating (fresh tunnel, new exit)…"
    moved="$(/usr/local/sbin/@P@-advance-region 2>/dev/null)"
    [ -n "$moved" ] && echo "region    : $moved"
    fresh_start; sleep 45
    # advance-region rewrote the env file; re-read it so status shows the new region.
    [ -r /etc/default/@P@ ] && . /etc/default/@P@
    status ;;
  pool)
    # An empty string is valid — it clears the pool — so test for a MISSING argument.
    [ $# -ge 2 ] || { echo "usage: @P@ pool '<CC CC …>'   (empty string clears it)"; exit 1; }
    np="$(printf '%s' "$2" | tr ',' ' ' | tr -s ' ' | sed 's/^ //; s/ $//')"
    sed -i "s/^REGION_POOL=.*/REGION_POOL='$np'/" /etc/default/@P@
    if [ -n "$np" ]; then
      echo "pool      : $np"
      REGION_POOL="$np"; note_outside_pool
    else
      echo "pool cleared — rotations stay in ${EGRESS_REGION:-auto}"
    fi ;;
  region)
    [ -n "${2:-}" ] || { echo "usage: @P@ region <CC|auto>"; exit 1; }
    r="$2"; [ "$r" = auto ] && r=""
    sed -i "s/^EGRESS_REGION=.*/EGRESS_REGION=$r/" /etc/default/@P@
    EGRESS_REGION="$r"
    note_outside_pool
    # Like a rotation, it starts the client on an empty config directory.
    fresh_start; sleep 45; status ;;
  speed)
    U="https://speed.cloudflare.com/__down?bytes=50000000"
    echo -n "single 50MB : "
    curl -s -o /dev/null --max-time 300 "${S[@]}" -w '%{speed_download}\n' "$U" | awk '{printf "%.1f Mbit/s\n", $1*8/1e6}'
    echo -n "4x parallel : "
    rm -f /tmp/@P@.speed; t0=$(date +%s.%N)
    for i in 1 2 3 4; do curl -s -o /dev/null --max-time 300 "${S[@]}" -w '%{size_download}\n' "$U" >> /tmp/@P@.speed & done
    wait; t1=$(date +%s.%N)
    awk -v a="$t0" -v b="$t1" '{s+=$1} END{printf "%.1f Mbit/s aggregate\n", s*8/(b-a)/1e6}' /tmp/@P@.speed ;;
  logs)     docker logs --tail "${2:-50}" "$NAME" ;;
  watchdog) tail -n "${2:-30}" /var/log/@P@-watchdog.log ;;
  update)
    # The latest release from main, run with --update: every setting of this install is
    # kept. Without --force, the same version as installed changes nothing.
    case "${2:-}" in ''|--force) ;; *) echo "usage: @P@ update [--force]"; exit 1 ;; esac
    U=https://raw.githubusercontent.com/Chara-Freedom/vps-psiphon/main/psiphon_install.sh
    tmp="$(mktemp)" || { echo "ERROR: no temp file"; exit 1; }
    # -f: an error page is never run as a script.
    curl -fsSL --max-time 30 -o "$tmp" "$U" || { rm -f "$tmp"; echo "ERROR: could not download $U"; exit 1; }
    remote="$(sed -n 's/^VERSION=//p' "$tmp" | head -1)"
    [ -n "$remote" ] || { rm -f "$tmp"; echo "ERROR: no version in the downloaded installer"; exit 1; }
    echo "installed : ${VERSION:-?}"
    echo "main      : $remote   (md5 $(md5sum "$tmp" | cut -d' ' -f1))"
    if [ "$remote" = "${VERSION:-}" ] && [ "${2:-}" != --force ]; then
      rm -f "$tmp"; echo "already up to date"; exit 0
    fi
    # The installer rewrites this very file, and bash reads a script as it runs it: exec
    # leaves nothing of this one running.
    exec bash -c 'bash "$1" --update --instance "$2"; rc=$?; rm -f "$1"; exit $rc' _ "$tmp" "${INSTANCE:-1}" ;;
  uninstall)
    systemctl disable --now @P@-watchdog.timer @P@-watchdog.service \
                            @P@.service >/dev/null 2>&1
    docker rm -f "$NAME" >/dev/null 2>&1
    # The packet path: its rules in both families, its table, its device. Each rule
    # is deleted by its own selector, never by the preference alone: another tool's
    # rule may sit on the same preference (ip gives a rule added without one the
    # preference just below the lowest, which can be ours).
    if [ -n "$TUN_TABLE" ]; then
      while ip rule del from "$TUN_ADDR" lookup "$TUN_TABLE" pref "$TUN_TABLE" 2>/dev/null; do :; done
      while ip rule del oif "$TUN_DEV" lookup "$TUN_TABLE" pref "$TUN_TABLE" 2>/dev/null; do :; done
      if [ -n "$TUN_ADDR6" ]; then
        while ip -6 rule del from "$TUN_ADDR6" pref "$TUN_TABLE" 2>/dev/null; do :; done
      fi
      while ip -6 rule del oif "$TUN_DEV" lookup "$TUN_TABLE" pref "$TUN_TABLE" 2>/dev/null; do :; done
      ip route flush table "$TUN_TABLE" 2>/dev/null
      ip -6 route flush table "$TUN_TABLE" 2>/dev/null
    fi
    ip link show "$TUN_DEV" >/dev/null 2>&1 && ip tuntap del dev "$TUN_DEV" mode tun 2>/dev/null
    rm -f /etc/systemd/system/@P@.service \
          /etc/systemd/system/@P@-watchdog.service \
          /etc/systemd/system/@P@-watchdog.timer
    systemctl daemon-reload
    systemctl reset-failed @P@.service @P@-watchdog.service >/dev/null 2>&1
    # Docker refuses while anything else references the image, which is fine.
    docker image rm "$IMAGE" >/dev/null 2>&1
    rm -f /usr/local/sbin/@P@-run /usr/local/sbin/@P@-watchdog \
          /usr/local/sbin/@P@-prestart \
          /usr/local/sbin/@P@-advance-region /usr/local/sbin/@P@-gemini-check \
          /usr/local/sbin/@P@-youtube-check \
          /etc/default/@P@ /var/lib/@P@-watchdog.state /var/lib/@P@-watchdog.seen \
          /var/log/@P@-watchdog.log /tmp/@P@.speed
    rm -rf /opt/@P@
    # Safe while running: bash holds the inode open.
    rm -f /usr/local/sbin/@P@
    # "Removed" is claimed only after looking at the disk.
    left=""
    for p in /usr/local/sbin/@P@ /usr/local/sbin/@P@-run \
             /usr/local/sbin/@P@-prestart \
             /usr/local/sbin/@P@-watchdog /usr/local/sbin/@P@-gemini-check \
             /usr/local/sbin/@P@-youtube-check \
             /usr/local/sbin/@P@-advance-region /etc/default/@P@ \
             /etc/systemd/system/@P@.service \
             /etc/systemd/system/@P@-watchdog.service \
             /etc/systemd/system/@P@-watchdog.timer \
             /var/lib/@P@-watchdog.state /var/lib/@P@-watchdog.seen \
             /var/log/@P@-watchdog.log /opt/@P@ ; do
      [ -e "$p" ] && left="$left $p"
    done
    docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$NAME" && left="$left container:$NAME"
    ip link show "$TUN_DEV" >/dev/null 2>&1 && left="$left device:$TUN_DEV"
    # Only this instance's rules count: another tool's rule on the same preference
    # is not ours to report.
    if [ -n "$TUN_TABLE" ]; then
      case "$(ip rule show pref "$TUN_TABLE" 2>/dev/null)" in
        *"from $TUN_ADDR "*|*"oif $TUN_DEV "*) left="$left rule:$TUN_TABLE" ;;
      esac
      case "$(ip -6 rule show pref "$TUN_TABLE" 2>/dev/null)" in
        *"from ${TUN_ADDR6:-none} "*|*"oif $TUN_DEV "*) left="$left ipv6-rule:$TUN_TABLE" ;;
      esac
    fi
    docker image inspect "$IMAGE" >/dev/null 2>&1 \
      && echo "note: image $IMAGE kept, something else on this host references it"
    [ -n "$left" ] && { echo "removed, but these remain:$left" >&2; exit 1; }
    echo "removed: units, container, image, packet path, config, state, log — and this CLI itself" ;;
  *) echo "usage: @P@ {status|rotate|region <CC>|pool '<CC CC …>'|speed|logs [n]|watchdog [n]|update [--force]|uninstall}" ;;
esac
CLI
chmod 755 "/usr/local/sbin/$P"

# ---- units ------------------------------------------------------------------
put "/etc/systemd/system/$P.service" <<'U1'
[Unit]
Description=@P@ egress tunnel for xray
After=docker.service network-online.target
Requires=docker.service

[Service]
ExecStart=/usr/local/sbin/@P@-run
ExecStop=/usr/bin/docker stop -t 10 @P@
Restart=always
RestartSec=10
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
U1

put "/etc/systemd/system/$P-watchdog.service" <<'U2'
[Unit]
Description=@P@ liveness and burned-exit watchdog
After=@P@.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/@P@-watchdog
U2

# Five minutes from the END of a run: a run that rotates goes on to check the new tunnel,
# and the next check of a tunnel that passed or read slow comes five minutes after that.
put "/etc/systemd/system/$P-watchdog.timer" <<'U3'
[Unit]
Description=Run the @P@ watchdog 5 minutes after its last run ended

[Timer]
OnBootSec=5min
OnUnitInactiveSec=5min
AccuracySec=30s

[Install]
WantedBy=timers.target
U3

systemctl daemon-reload
systemctl enable $P.service >/dev/null 2>&1
# restart, not "enable --now": on a reinstall the service is already active and would
# keep running with the previous parameters. The restart brings a fresh tunnel, and the
# watchdog does not carry the old one's failures over to it.
#
# The IPv6 rule of 2.2-2.5 that led the device's address into the tunnel goes first: the
# launcher adds the one that refuses it only where no rule for that address stands.
while ip -6 rule del from "$TUN_ADDR6" lookup "$TUN_TABLE" pref "$TUN_TABLE" 2>/dev/null; do :; done
# An install that had the packet path and goes to --socks leaves the device, its rules and
# its table behind; they go once the client that holds the device is stopped.
if [ "$MODE" = socks ] && ip link show "$TUN_DEV" >/dev/null 2>&1; then
  systemctl stop $P.service >/dev/null 2>&1 || true
  # By selector, not by preference alone: see the uninstall in the CLI.
  while ip rule del from "$TUN_ADDR" lookup "$TUN_TABLE" pref "$TUN_TABLE" 2>/dev/null; do :; done
  while ip rule del oif "$TUN_DEV" lookup "$TUN_TABLE" pref "$TUN_TABLE" 2>/dev/null; do :; done
  while ip -6 rule del from "$TUN_ADDR6" pref "$TUN_TABLE" 2>/dev/null; do :; done
  while ip -6 rule del oif "$TUN_DEV" lookup "$TUN_TABLE" pref "$TUN_TABLE" 2>/dev/null; do :; done
  ip route flush table "$TUN_TABLE" 2>/dev/null || true
  ip -6 route flush table "$TUN_TABLE" 2>/dev/null || true
  ip tuntap del dev "$TUN_DEV" mode tun 2>/dev/null || true
fi
systemctl restart $P.service
if [ "$WATCHDOG" = 1 ]; then
  systemctl enable --now $P-watchdog.timer
else
  # Off on a reinstall too, not merely left unstarted: a timer enabled before keeps
  # firing otherwise. A run in progress is stopped with it.
  systemctl disable --now $P-watchdog.timer >/dev/null 2>&1 || true
  systemctl stop $P-watchdog.service >/dev/null 2>&1 || true
fi

# ------------------------------------------------------------------- verify --
say "waiting for the tunnel"
# Watch the unit, not just the log: with Restart=always a container that cannot start
# loops as "activating", and waiting on the log alone ends in a silent exit 0.
TUNNEL_UP=0
for i in $(seq 1 60); do
  systemctl is-active --quiet $P.service || break
  docker logs "$NAME" 2>&1 | grep -q '"noticeType":"Tunnels"' && { TUNNEL_UP=1; break; }
  sleep 2
done

if [ "$TUNNEL_UP" = 0 ] && ! systemctl is-active --quiet $P.service; then
  echo >&2
  printf '\033[1;31mERROR:\033[0m the tunnel never started.\n' >&2
  journalctl -u $P.service -n 40 --no-pager 2>/dev/null \
    | grep -iE 'error|failed|cannot|denied' | tail -5 | sed 's/^/    /' >&2
  # Stopped rather than left hammering docker every 10s while you read this.
  systemctl stop $P.service >/dev/null 2>&1 || true
  echo >&2
  echo "    The service is stopped, not looping. Fix the cause and re-run this" >&2
  echo "    installer, or '$P uninstall' to remove what was written." >&2
  exit 1
fi

if [ "$TUNNEL_UP" = 0 ]; then
  say "no tunnel after 120s, but the service is alive — leaving it to keep trying"
  say "watch it with:  $P logs"
fi
sleep 3

# Load-bearing: the client listens on its proxies' addresses and nowhere else — on the
# packet path, nowhere at all. On the host's network a wildcard is an open proxy, so the
# service is stopped rather than left running.
OPEN=""; MAY=" "
if [ "$MODE" = socks ]; then
  MAY=" $BIND:$SOCKS_PORT "; [ "$PUBLISH_HTTP" = 1 ] && MAY="$MAY$BIND:$HTTP_PORT "
fi
OURS="$(docker top "$NAME" -eo pid 2>/dev/null | tail -n +2 | tr -d ' ' || true)"
while read -r addr pid; do
  [ -n "$pid" ] && printf '%s\n' "$OURS" | grep -qx "$pid" || continue
  case "$MAY" in *" $addr "*) ;; *) OPEN="$OPEN $addr" ;; esac
done < <(ss -tlnpH 2>/dev/null \
         | awk '{p = ""; if (match($0, /pid=[0-9]+/)) p = substr($0, RSTART + 4, RLENGTH - 4); print $4, p}')
if [ -n "$OPEN" ]; then
  systemctl stop $P.service >/dev/null 2>&1 || true
  if [ "$MODE" = socks ]; then WHERE="not only on $BIND"; else WHERE="where the packet path needs no listener at all"; fi
  die "the client listens on$OPEN — $WHERE. That may be an open proxy, so the service
       is stopped. Check ListenInterface and DisableLocalSocksProxy in $CONF_DIR/psiphon.config."
fi

echo
/usr/local/sbin/$P status
echo
if [ "$MODE" = packet ]; then
  # interface: bound to the device, a connection carries either family and fails rather
  # than leaving from the host's address. ForceIPv4v6: a name with an A record goes over
  # IPv4, one without over IPv6, and an address the client sent goes as it came. Without a
  # strategy, on a host with an IPv6 default route, every new connection by name tried IPv6
  # first and on an exit without IPv6 waited 0.3 s for the fallback (measured 2026-12-19).
  say "xray outbound — the packet path:"
  cat <<OUT
    {
      "tag": "$TUN_TAG",
      "protocol": "freedom",
      "streamSettings": {
        "sockopt": {
          "interface": "$TUN_DEV",
          "domainStrategy": "ForceIPv4v6"
        }
      }
    }
OUT
  printf '    An outbound from 2.1 or older, with "sendThrough": "%s", still works, over IPv4\n' "$TUN_ADDR"
  printf '    alone: it cannot reach an IPv6 address at all. This one carries both.\n'
else
  say "xray outbound — the SOCKS5:"
  cat <<OUT
    {
      "tag": "$OUT_TAG",
      "protocol": "socks",
      "settings": {
        "address": "$BIND",
        "port": $SOCKS_PORT
      }
    }
OUT
fi
if [ -n "$PATH_GONE" ]; then
  printf '\033[1;33m    !! %s (%s) is gone. Replace an outbound that uses it with the one\n' "$PATH_GONE" "$PATH_OLD"
  printf '       above, or it carries nothing.\033[0m\n'
fi
if [ "$XRAY_UNREACHED" = 1 ]; then
  printf '\033[1;33m    !! container %s is not on the host network, so this outbound will not work\n' "'$XRAY_CT'"
  printf '       from it. Put it on the host network, or install with --socks.\033[0m\n'
fi
if [ "${BIND_CHANGED:-0}" = 1 ]; then
  printf '\033[1;33m    !! this run MOVED the address (%s -> %s), so the outbound above is\n' "$OLD_BIND" "$BIND"
  printf '       NOT what your panel has. Update it now, or the tunnel carries nothing.\033[0m\n'
fi
if [ "${SOCKS_CHANGED:-0}" = 1 ]; then
  printf '\033[1;33m    !! this run MOVED the SOCKS port (%s -> %s), so the outbound above is\n' "$OLD_SOCKS" "$SOCKS_PORT"
  printf '       NOT what your panel has. Update it now, or the tunnel carries nothing.\033[0m\n'
fi
if [ "$SEEK_GL_RU" = 1 ]; then
  printf '\033[1;33m    !! --seek-gl-ru: route nothing but YouTube to this outbound. Google places\n'
  printf '       the exit in Russia: Gemini and AI Studio refuse it.\033[0m\n'
fi
say "manage with:  $P {status|rotate|region <CC>|pool '<CC CC …>'|speed|logs|update|uninstall}"
