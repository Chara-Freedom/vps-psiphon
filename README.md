[РУССКОЕ ЧИТАЙМЕНЯ](README-RU.md)

# vps-psiphon

Psiphon as an egress point for an xray/remnawave node.

The script runs the Psiphon client in a container on the host's network, under systemd
supervision, and gives xray a way into the tunnel: the packet path, a tun device xray sends
into by binding a connection to the device's address. With `--socks` it is a SOCKS5 on a
host-private address instead. An instance has one of the two; how they differ, and why the
packet path is the default, is under
[SOCKS and the packet path](#socks-and-the-packet-path). A separate
watchdog tracks not just whether the tunnel is alive, but whether the exit address is
still usable — and reconnects to a different one when it stops being usable.

The xray outbound is a few lines. The node does everything else.

**What it is for.** First of all, steady access to Google's AI from a node whose own address
Google refuses: Gemini, AI Studio, Antigravity. Then YouTube: exits where music videos are
not blocked by country, or, the other way round, [exits without ads](#looking-for-a-russian-verdict).

Companion project: **[vps-warp](https://github.com/Chara-Freedom/vps-warp)** — the
same idea over Cloudflare WARP. The two coexist without conflict: WARP works at
kernel level through `fwmark`, vps-psiphon through the address of its own tun device or a
local SOCKS, so xray can hold all their outbounds at once and split traffic by rules.

> ⚠️ **Do not install this on a server inside the country you are circumventing.**
> The Psiphon client generates recognisable outbound circumvention traffic: under
> DPI it is both blockable itself and a fingerprint that exposes the server. This
> belongs on a foreign node you already reach through your own transport.

> ⚠️ **If you run the image by hand, publish its ports with an address.** Psiphon
> listens on `0.0.0.0` inside the container, so a `docker run -p 1080:1080` with no
> address in front publishes SOCKS5, and the HTTP proxy with it, on *every* address
> the host has, with no authentication. Port 1080 is scanned continuously; an exposed
> one is found within hours and lands on public open-proxy lists, from where
> reputation blocklists pick it up — being an open proxy is a listable condition on
> its own, independent of anything you send. After that, strangers' traffic leaves
> through your tunnel, on your bandwidth, and any egress filtering you run by port
> number does not see it: whatever they do is encapsulated inside the tunnel's own
> connection. The image's own instructions no longer do this: since
> [psiphon-docker#8](https://github.com/swarupsengupta2007/psiphon-docker/pull/8)
> (2026-10-31) both its compose snippet and its `docker run` line publish on
> `127.0.0.1`. The danger is a port line without that prefix — typed from memory or
> copied from an older guide. This script never listens on a wildcard of its own
> accord: on the packet path the client listens on nothing at all, and with `--socks` on
> the docker0 gateway or on `127.0.0.1` — both host-private, and neither routable from outside.
> Which of the two, and why it matters, is under
> [Where the proxies listen](#where-the-proxies-listen).
> `--bind` takes any other address you hand it, a public one included — that is your
> call to make, and the access control such an address then needs is yours to add.
>
> The address prefix is the entire protection: `SOCKS_PORT` and `HTTP_PORT` decide
> where psiphon listens inside the container, not who may reach it from outside.
> Leave the 8080 line out if you have no use for the HTTP proxy — an unpublished
> port cannot be exposed by mistake. Then verify rather than assume: `ss -tlnp |
> grep -E '1080|8080'` must show `127.0.0.1` (or the address you chose), never
> `0.0.0.0` or `[::]`.

## Links

- [Psiphon-Labs/psiphon-tunnel-core](https://github.com/Psiphon-Labs/psiphon-tunnel-core) — the client itself
- [swarupsengupta2007/psiphon-docker](https://github.com/swarupsengupta2007/psiphon-docker) — the image, built from source in CI
- [vps-warp](https://github.com/Chara-Freedom/vps-warp) — the same thing for Cloudflare WARP

## Install

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Chara-Freedom/vps-psiphon/main/psiphon_install.sh)
```

With an explicit exit country:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Chara-Freedom/vps-psiphon/main/psiphon_install.sh) --region DE
```

Requires root, systemd, curl, iproute2 (`ip`), a tun device (`/dev/net/tun`) and Linux
5.7 or newer: the client runs unprivileged and binds its own dials to the public
interface. xray has to run on the host's network, as a remnawave node does. Where one of the
last three is missing, `--socks` does without them.

Docker is installed if the host has none: with Docker's own script (`get.docker.com`) on Debian,
Ubuntu, Fedora and the RHEL family, from the distribution's packages on Arch and openSUSE. On any
other system install it first. `uninstall` leaves docker in place.

**Updating from a version older than 2.0?** The installer will stop and ask which path to
keep — see [Updating to 2.0](#updating-to-20).

### Flags

| Flag | Default | Purpose |
|---|---|---|
| `--packet` | the default | xray reaches the tunnel by the packet path — see SOCKS and the packet path |
| `--socks` | off | xray reaches the tunnel through a SOCKS5 instead |
| `--region CC[,CC…]` | auto | exit country, ISO 3166-1 alpha-2. Several form a rotation pool |
| `--device-region CC` | autodetected | region the client reports (cosmetic — the server decides by GeoIP) |
| `--instance N` | 1 | which tunnel on this host, 1-99; N > 1 adds `-N` to every name — see Several tunnels on one host |
| `--socks-port N` | 1080+N-1 | with `--socks`: SOCKS5 port for xray |
| `--http-port N` | 8080+N-1 | with `--socks`: HTTP proxy port |
| `--no-http` | — | with `--socks`: do not run the HTTP proxy at all |
| `--deny-regions 'CC…'` | `RU BY IR SY CU KP CN VE` | countries the exit must never be in; checked first. Not consulted with `--seek-gl-ru` and `--ignore-google`. Empty disables it |
| `--bulk-test-mb N` | 2 | size of the watchdog's throughput download, MB — about 18 GB a month at 2, see [The floor and the size of the download](#the-floor-and-the-size-of-the-download). `0` turns the check for a slow tunnel off, at no extra traffic, for a host whose traffic is metered or scarce; every other check stays |
| `--tunnel-pool N` | 1 | with `--socks`: tunnels this instance keeps at once, 1-32 (Psiphon's `TunnelPoolSize`) — see A pool of tunnels in one instance |
| `--impersonate-youtube` | off | install curl-impersonate and let the watchdog open the page of a current YouTube video with a browser's TLS handshake, so that Google's captcha on YouTube is seen and rotates at once; see The captcha on YouTube |
| `--impersonate-gemini` | off | install curl-impersonate and send the Gemini check's page request and message with a browser's TLS handshake, so that a captcha Google shows browsers opening Gemini's page on the exit is seen and rotates at once — for a node whose Gemini leaves through the tunnel while `www.google.com` does not; see A captcha that cannot be solved. Until 1.5 this was `--impersonate`, and `--update` keeps a stored one as this |
| `--seek-gl-ru` | off | keep only an exit Google places in Russia (`"GL":"RU"`) and rotate every other one at once — for a tunnel that carries YouTube alone; see Looking for a Russian verdict |
| `--ignore-google` | off | do not judge the exit by what Google thinks of it: only a dead, stalled or slow tunnel rotates — for a tunnel not meant for Google's services; see When Google does not matter |
| `--turbo` | off | rotate a slow tunnel at its first slow check instead of the second in a row; see Turbo mode |
| `--bind ADDR` | docker0 gateway | with `--socks`: host address the proxies listen on; the first IPv4 address of its interface |
| `--bind-loopback` | — | with `--socks`: listen on `127.0.0.1` instead of the gateway |
| `--image REF` | `swarupsengupta2007/psiphon:latest` | container image |
| `--no-watchdog` | — | run without the watchdog: its timer is stopped and disabled, on a reinstall too. The settings only the watchdog acts on are refused with it |
| `--update` | — | reinstall this instance with every setting its last install stored — what `vps-psiphon update` runs, see Updating. Takes no other flag but `--instance`, and over an install older than 2.0 `--packet` or `--socks` |

A run installs afresh: the flags it is given and the defaults, nothing from an earlier
install — to turn something off, leave its flag out. The one thing that keeps settings is
`vps-psiphon update`, see [Updating](#updating). A fresh install that moves the SOCKS port
or the listening address, or changes the path, says so twice, at the start and beside the
outbound: the panel still uses the old ones.

Settings that contradict each other are refused before anything is written — all of them
at once, each with where its value came from: this run's flags, the default, or with
`--update` the stored settings. They are `--packet` together with `--socks`; on the packet
path, any setting of the SOCKS5 — `--socks-port`, `--http-port`, `--no-http`, `--bind`,
`--bind-loopback`, `--tunnel-pool`; `--bind` together with `--bind-loopback`,
`--http-port` with `--no-http`, the SOCKS5 and the HTTP proxy on one port,
`--no-watchdog` together with any setting only the watchdog acts on —
`--impersonate-youtube`, `--impersonate-gemini`, `--deny-regions`, `--bulk-test-mb`,
`--seek-gl-ru`, `--ignore-google`, `--turbo`: stored, nothing would act on them —
`--turbo` together with `--bulk-test-mb 0`, where no tunnel is judged slow, `--seek-gl-ru`
together with `--impersonate-gemini` or a `--deny-regions` that names RU, and
`--ignore-google` together with any setting that judges by Google.

### What it uses

This is a full tool, not one made for a host with a tight traffic limit. Measured on
2026-12-25, the watchdog, averaged over the time from one check to the next:

| | One tunnel | Pool of two |
|---|---|---|
| Of a 1 Gbit/s port | 0.01% | 0.02%, about 0.03% on a busy node |
| Of a 300 Mbit/s port | 0.04% | 0.07%, about 0.1% on a busy node |
| Of the 100 Mbit/s guaranteed on a shared 1 Gbit/s port | 0.1% | 0.2%, about 0.3% on a busy node |
| Of one processor core | 0.25% | 0.4% |
| Traffic in a month | about 35 GB | about 65 GB, about 95 GB on a busy node |

A check of one tunnel brought in 4.3 MB and took 0.7 s of processor time, one of a pool
7.2–7.7 MB and 1.0–1.2 s; on a busy node a pool takes more downloads, see "What a pool costs
in checks". The download itself is a short burst: at 4 MB, twice the default, it came at about
820 Mbit/s on a test node and lasted 0.04 s. It disturbed nothing there: with 12 of them in ten seconds instead of one
in five minutes, pings sent 50 times a second kept their median and 95th percentile, and none
of 2000 was lost.

The Psiphon client, carrying users' traffic through `--socks` on a test node with 4 virtual
cores:

| | 110 Mbit/s | 223 Mbit/s |
|---|---|---|
| Of one processor core | 30% | 58% |
| Memory | 32 MB | 37 MB |

That is about 21 core-seconds a gigabyte. With `--socks` a connection whose reader stalls
adds up to 4 MB of memory, see [The window per connection](#the-window-per-connection).

`--bulk-test-mb` makes the watchdog's download smaller or, at `0`, turns it off, and
`--no-watchdog` removes the checks altogether.

### Updating

```bash
vps-psiphon update            # instance N: vps-psiphon-N update
vps-psiphon update --force
```

`update` downloads the installer from `main`, prints its version and md5, and runs it with
`--update`, which keeps every setting of this instance's last install: the flags given
then, the path, the pool's current country, the device region, the listening address and
ports, and the values edited by hand in `/etc/default/vps-psiphon`, such as `MIN_THROUGHPUT_KBPS`. If
`main` holds the version already installed, nothing happens — `already up to date`.
`--force` installs it all the same: to repair an install, or to pull a fresh image, with
the settings kept. Any other version in `main` is installed: `main` is the source of truth,
and there is no check of which of the two is newer. A fork that parts ways with this
repository points `update` at itself — the address is written into the CLI.

`update` is the only thing that keeps settings. The installer, run again over an existing
install, installs afresh with the flags it is given; to change one setting, give the full
set. An install older than 1.6 has no `update` command, and the 1.6 installer reads its
settings all the same:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Chara-Freedom/vps-psiphon/main/psiphon_install.sh) --update --instance N
```

### Updating to 2.6

On a VPS without IPv6 of its own, 2.2 to 2.5 sent the VPS's own IPv6 connections out through
Psiphon: any program on it, `curl -6` for one, showed the IPv6 address of the Psiphon server.
With no IPv6 route, Linux picks a source address itself, took the packet path's, and the rule
for that address led into the tunnel. Since 2.6 only connections bound to the device go in, and
the VPS's own IPv6 connections fail at once, as they did before the install. `update` replaces
the rule; the outbound stays as it is. A VPS with IPv6 of its own was not affected, nor was an
install with `--socks`.

One more case, on a VPS with IPv6: while its own address is deprecated (`ip -6 addr` says so, for
instance when the provider is changing it), Linux preferred the packet path's address, and the
VPS's own IPv6 went out from that private address and got no answers. The packet path's address
is now marked as one not to prefer.

### Updating to 2.5

`update` keeps the settings with one exception: a stored `BULK_TEST_MB=4`, the default up
to 2.4, becomes 2, see [The floor and the size of the
download](#the-floor-and-the-size-of-the-download).

### Updating to 2.2

`update` gives the packet path an IPv6 address and its rules; nothing else changes. xray keeps
working on the old outbound, over IPv4 only. To carry IPv6, put the outbound the installer
prints in place of the old one — see [Outbound](#outbound).

### Updating to 2.0

From 1.4 to 1.9 an instance ran both paths at once; before that it had the SOCKS5 alone. From
2.0 on it has one. Which of the two your xray uses is written nowhere the installer can read,
and taking that one away would cut xray off without a word. So over such an install both
`update` and the installer stop, change nothing, and print two commands to choose from:

```bash
# keep the SOCKS5: nothing to change in xray
bash <(curl -fsSL https://raw.githubusercontent.com/Chara-Freedom/vps-psiphon/main/psiphon_install.sh) --update --instance N --socks
# move to the packet path, then put the outbound it prints in place of the old one
bash <(curl -fsSL https://raw.githubusercontent.com/Chara-Freedom/vps-psiphon/main/psiphon_install.sh) --update --instance N --packet
```

Every other setting is kept. **If this tunnel carries Gemini, AI Studio or Antigravity, move
to the packet path.** Psiphon's servers close a SOCKS5 connection on which nothing has moved
for 30 seconds, and no setting on this side changes that. A model can stay silent longer
while it works on a hard task; the connection is then cut, and the answer with it. The packet
path has no such cut — measured under [SOCKS and the packet path](#socks-and-the-packet-path).

Why one path and not both: side by side in one tunnel, a busy SOCKS5 starved the packet path
until Gemini stopped loading; the watchdog judged one path while users were on the other; and
a tun device rules out a pool of tunnels — from 1.4 to 1.9 an instance with `--tunnel-pool`
above 1 did not start at all.

### Regions

An empty region means auto — the fastest server in any country.

Psiphon's own list of egress regions, the one built into its
[Android](https://github.com/Psiphon-Inc/psiphon-android/blob/master/app/src/main/java/com/psiphon3/psiphonlibrary/RegionListPreference.java)
and [Windows](https://github.com/Psiphon-Inc/psiphon-windows/blob/master/src/webui/main.html)
apps, has 49 codes: `AE AR AT AU BE BG BR CA CH CL CO CZ DE DK EE ES FI FR GB GR HK
HR HU ID IE IN IS IT JP KE KR LT LV MX MY NL NO NZ PL PT RO RS SE SG SK TW UA US ZA`.
A client can exit only in a region it holds servers for, and it holds only part of
the network, so the set that works is smaller and drifts over time. In November 2026,
clients on several hosts saw 28 between them: `AT AU BE BR CA CH CZ DE DK ES FI FR GB
ID IE IN IT JP KR LT NL NO PL RO RS SE SG US`. Your client's own list (instance N:
container `vps-psiphon-N`):

```bash
docker logs vps-psiphon 2>&1 | grep AvailableEgressRegions | tail -1
```

A region outside that list brings no tunnel up: Psiphon keeps waiting and fetching
server lists, and connects only once a fetch brings in a server there.

### Ports already in use

With `--socks` only: on the packet path the client binds no port.

The client binds its ports when the container starts, which is after the
installer has written its files and enabled its units. An unchecked collision
therefore does not fail the install. What it used to give you, in order: a service
looping on a bind error, then about two minutes of complete silence while the
installer waited for a tunnel — the container runs with `--rm`, so each crash
deleted it and there was no log left to report — and then a closing "here is your
outbound" and exit 0, over a service that had never once run. Both ports
are checked up front instead, and the two are not treated alike:

- **SOCKS** is refused, never moved. This port is the one xray's outbound dials,
  so relocating it would leave a healthy-looking tunnel that carries no traffic.
  The error names the process or container holding the port and suggests a free
  one for `--socks-port`.
- **HTTP** is moved to the next free port, because nothing in this setup consumes
  it. A port you name explicitly with `--http-port` is refused rather than
  reinterpreted; `--no-http` turns the proxy off entirely, and `vps-psiphon
  update` keeps it off.

A collision is judged the way the kernel judges it, not by comparing strings: a
listener on `0.0.0.0` blocks every bind of that port, so a neighbouring container
published on `0.0.0.0:8080` does collide with our `127.0.0.1:8080`.

Should the container fail to start anyway, the installer reports the actual docker
error, stops the unit so it is not looping while you read it, and exits non-zero —
about three seconds from launch, rather than two minutes of nothing.

## Outbound

```json
{
  "tag": "psiphon-tun",
  "protocol": "freedom",
  "streamSettings": {
    "sockopt": {
      "interface": "vps-psiphon",
      "domainStrategy": "ForceIPv4v6"
    }
  }
}
```

xray binds the connection to the tun device itself, and the device's routing table sends it
into the tunnel, IPv4 and IPv6 alike. Whether an IPv6 connection gets out is up to the
Psiphon server, as on the SOCKS5: some servers have IPv6 and some have not (on 2026-12-19,
2 of 6 US servers on the bench had it, and 4 of 8 through a lane on a production host).

`ForceIPv4v6` is about names only. xray resolves a name itself: one with an A record goes over
IPv4, one without over IPv6, and a name xray cannot resolve gets no connection rather than
being handed to the system. An address the client sent — a client that resolves names itself,
under sniffing with `"routeOnly": true` — goes as it came, IPv6 included; that is what needs
the device rather than an IPv4 source address. Why not leave the strategy out: on a host with
an IPv6 default route the system dialer then tries IPv6 first for every name that has both
records, and on an exit without IPv6 each new connection waits 0.3 s before it falls back to
IPv4. Measured on 2026-12-19 through a lane on such a host, 8 tunnels, five requests each: on
the 4 exits without IPv6, `generate_204` took 0.68–0.75 s with no strategy and 0.38–0.45 s with
IPv4 first; on the 4 with IPv6 the two were the same, and with no strategy the names left over
IPv6. IPv4 first also keeps names on the protocol the watchdog checks: it measures over IPv4,
and Google judges the two protocols separately. vps-warp settled on the same strategy for the
same reasons.

Bound to the device, a connection cannot leave any other way: without the device it fails
(`No such device`), and an IPv6 connection with no route in the device's table fails too
(`Network is unreachable`). It never falls back to the host's own address — which is what a
mark or a source address does whenever the rule behind it is missing, after a reboot until
the service has started or after an uninstall (measured on 2026-12-19: a marked connection
with no rule left from the host's address).

It needs xray on the host's network, since the device exists only there. A remnawave node
runs that way; the installer warns if the xray container does not.

An outbound from 2.0 or 2.1 — `"sendThrough": "10.9.1.2"` with `ForceIPv4` — keeps working,
over IPv4 only. That limit was this outbound's, not the packet path's: bound to an IPv4
address, xray cannot reach an IPv6 one, and `ForceIPv4` does not help, since it turns names
into IPv4 addresses and does nothing to a connection that arrives with an address already. A
client that resolves names itself and sends the IPv6 address got an instant failure. Sniffing
with `"routeOnly": true` on the inbound makes that the usual case: the sniffed name serves
routing only, and the outbound gets the address the client sent. Without `routeOnly` xray
puts the sniffed name in place of the address, and `ForceIPv4` would act on it. Psiphon's
packet tunnel carries both families (`psiphon/common/tun`: "It supports tunneling both IPv4
and IPv6"). Replace it with the block above.

With `--socks`:

```json
{
  "tag": "psiphon-out",
  "protocol": "socks",
  "settings": {
    "address": "172.17.0.1",
    "port": 1080
  }
}
```

These are the first instance's. Instance N has the tag `psiphon-tun-N` and the device
`vps-psiphon-N`, with the addresses `10.9.N.2` and `fd00:10:9:N::2`; with `--socks`, the tag `psiphon-out-N` and the port `1080+N-1`, or the one given
with `--socks-port`. The SOCKS address is the docker0 gateway, usually `172.17.0.1` —
`ip -4 addr show docker0` shows yours; with `--bind-loopback`, or on a host without docker0,
it is `127.0.0.1`, and with `--bind`, the address given. The most precise source is the
installer itself: it prints your block at the end of every install, an `update` included,
with the address and port it actually set.

Routing rules are yours to decide. Through the SOCKS5 **do not send UDP** — the Psiphon
local proxy does not support it (see Measurements).

### SOCKS and the packet path

An instance has one of the two, and the packet path is the default. Both lead into the same
kind of tunnel, and Google judges the exit alike through either. What differs is who holds the
connection to the destination.

- **SOCKS5.** Psiphon's server opens the connection to the destination itself, one per
  request, and carries each over the tunnel in an SSH channel of its own (port
  forwarding).
- **Packet path.** The client relays IP packets between the tun device and the server over
  one SSH channel, and the server passes them on to the internet. The TCP connection runs
  from the host to the destination.

Measured on 2026-12-01 through the same tunnels, when an instance still ran both:

| | SOCKS5 | Packet path |
|---|---|---|
| Idle connection | closed by Psiphon's server 30 s after its last byte | not closed: alive at the end of every test, 120–200 s |
| One connection, fast server | 64–69 MB/s | 30–31 MB/s |
| Eight connections at once | 66–80 MB/s in total | 26–34 MB/s in total |
| One connection, slow server | 1.0–1.1 MB/s | 0.4–0.5 MB/s |
| Request latency (`generate_204`) | 64–76 ms | 80–94 ms |
| UDP | not supported | carried: DNS sent straight to `8.8.8.8` answered |
| Name resolution | by Psiphon's server (`socks5-hostname`) | by xray on the host |
| IPv6 | as the Psiphon server has it | as the Psiphon server has it (since 2.2; IPv4 only before) |
| Needs | docker | also a tun device, xray on the host's network, Linux 5.7+ |

**The idle cut.** Psiphon's servers close a port-forwarded connection on which no byte has
moved in either direction for 30 seconds — `IdleTCPPortForwardTimeoutMilliseconds`, 30000 by
default in Psiphon's server code and set on their side; no client setting reaches it. A TLS
connection to `daily-cloudcode-pa.googleapis.com` left idle ended 28.4–30.1 s after its last
byte through each of seven tunnels, and stayed open 150 s from the host's own address. TCP
keepalive does not hold it: a keepalive carries no payload, and the server counts payload.
A client that sends nothing while it waits for a slow answer loses the connection after
30 s. On the packet path the server keeps no such timer — a flow idle for 60 s is only
dropped from its tracking and taken up again by the next packet — and the same idle
connection was alive at the end of every test.

**The speed.** The packet path has one window for all its traffic — every SOCKS5 connection has
one of its own — and it sets the ceiling: the whole instance moves at most a window per round
trip. Psiphon's default is 512 KB; the launcher sets the largest value
Psiphon accepts, 4 MB (`SSHPacketTunnelChannelWindowSize` 128). Through one US exit at a round
trip of 115–127 ms, four downloads at once:

| Window | In total | Small request beside them |
|---|---|---|
| 512 KB (Psiphon's default) | 2.8–3.2 MB/s | 0.59–0.65 s |
| 1 MB | 2.5–6.7 MB/s | 0.47–1.17 s |
| 2 MB | 4.6–6.0 MB/s | 0.45–0.90 s |
| 4 MB | 16.1–16.8 MB/s | 0.38–0.55 s |

Until 2.0 the launcher left the default, so a US exit gave a whole instance about 23 Mbit/s.
Near the host the round trip is short and the window does not matter: there the packet path
carried about 30 MB/s whatever the number of connections, at 512 KB and at 4 MB alike, against
66–80 MB/s through the SOCKS5. For YouTube in volume, near
countries have more to give than the US.

**The first packet.** The server takes the client's address from the first packet of a
session and sends every reply there. So nothing but traffic bound to the device or leaving
from its IPv4 address is routed into it — never a default route. The IPv4 and the IPv6 address
do not disturb each other: either may come first (measured on 2026-12-19). In a test where a default route pointed into the
device from the start, the client's own dials to other Psiphon servers leaked into it with
another source address, and 7 of 8 new tunnels carried nothing back; with only traffic from
the tun address routed in, 8 of 8 worked.

**Under a load of video.** Measured on 2026-12-18 with simulated viewers: each took a chunk of
0.3–5.5 MB at full speed and paused 3–15 s, the pattern measured on a busy lane. Five instances
ran at once, each on a server of its own in a country of its own, for seven countries; `QUIC-OSSH`
was off. A run counted as bad when a chunk usually took over a second or its slowest 5% over five
seconds:

| | ~130 Mbit/s per instance | ~290 Mbit/s |
|---|---|---|
| SOCKS5, one tunnel | 0 of 35 runs bad | 7 of 28 |
| SOCKS5, two tunnels (`--tunnel-pool 2`) | 0 of 35 | 1 of 42 |
| SOCKS5, three tunnels | 0 of 35 | 0 of 14 |
| Packet path | 5 of 70 | 13 of 56 |

On a good run a chunk took about 0.12 s by either path; the slowest 5% took 0.3 s through the
SOCKS5 and 1.2 s by the packet path at the higher load. Most bad packet-path runs went through
US servers, where its one window over a 120–130 ms round trip allows about 130 Mbit/s.

**Why not both at once.** All SSH channels of a tunnel write to its one connection under a
single lock, packet by packet, with no queue and no fairness between them
(`handshakeTransport.writePacket` in Psiphon's SSH fork). Every SOCKS5 connection is a
channel of its own; the packet path is one channel for everything sent into the tun device.
So while many SOCKS5 connections were busy in the same tunnel, the whole packet path got
about the share of one of them: on tunnels carrying 150–370 connections of real users, mostly
video, 16–21 KB/s, where new connections through it stopped completing. From 1.4 to 1.9 an
instance ran both, and that is how Gemini stopped loading beside YouTube. To carry both kinds
of traffic, run two instances.

### Where the proxies listen

With `--socks` only: on the packet path neither proxy runs, and the client listens on nothing.

The container runs on the host's network, so the client listens on the host itself — on
the interface Psiphon is given (`ListenInterface`), at its first IPv4 address. Two addresses
are supported:

| | reachable by |
|---|---|
| docker0 gateway — default, usually `172.17.0.1` | the host, and containers on the default bridge |
| `127.0.0.1` — `--bind-loopback` | processes on the host only |

Neither is reachable from the internet. What the gateway costs is that other containers on
the default bridge reach the tunnel too, which is what `--bind-loopback` is for when that
matters. `--bind ADDR` listens on any address you name instead — the first IPv4 address of
its interface — and guarding one that is reachable from outside is then yours to do.

Until 1.4 the ports were published through docker, and on loopback that cost a core:
docker writes a DNAT rule for every published port, but a loopback destination needs
`net.ipv4.conf.all.route_localnet`, which docker does not set, so `docker-proxy` copied
every byte in userspace — 0.10 of a core sustained on a node carrying ~100 new connections
per second, 0.27-0.36 at peak, against 0.00 on the gateway. With nothing published,
neither address carries that cost now.

Moving this on an existing install takes two edits and needs both: re-run the
installer with the new setting, and change the address in the outbound. The
installer cannot do the second — the outbound lives in your panel — so it warns
loudly and reprints the outbound whenever the address moves.

Older guides wrap this in a `"servers": [ … ]` array. Xray still parses that form —
`infra/conf/socks.go` keeps both — but it is V2Ray legacy, no longer in the Xray
documentation, and panels that validate against the current schema will flag it.

### Expect to keep a second outbound

Psiphon exits are shared circumvention infrastructure, which is exactly the category
aggressive bot protection refuses. Measured: Reddit answers a Psiphon exit with
"you've been blocked by network security" while serving the same client normally
through a Cloudflare WARP exit.

So route per domain rather than sending everything one way. In practice the two
egresses fail on opposite sides — Google distrusts WARP ranges, Cloudflare-fronted
sites distrust shared circumvention exits — which makes them complements rather than
alternatives. That reasoning is inference; the Reddit and Google results behind it are
measured.

### Several tunnels on one host

One instance is one Psiphon tunnel: every connection routed to it shares one server
and one exit address. When a single tunnel is no longer enough — or a bad pick should
not reach all of your traffic at once — `--instance N` installs another, fully
separate one:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Chara-Freedom/vps-psiphon/main/psiphon_install.sh) --instance 2 --region NL
```

Every name gets `-2`: the CLI is `vps-psiphon-2`, the units `vps-psiphon-2.service`
and `vps-psiphon-2-watchdog.timer`, the parameters `/etc/default/vps-psiphon-2`. Its
packet path is its own: the device `vps-psiphon-2`, the addresses `10.9.2.2` and `fd00:10:9:2::2`, routing table
5102, outbound tag `psiphon-tun-2`. With `--socks` its ports default to `1080+N-1` and
`8080+N-1` — 1081 and 8081 for the second — and a taken HTTP port moves as usual. The first instance keeps its plain names, so an
existing install is not touched. Two instances share nothing but the image: each has
its own exit, pool, watchdog and journal, and `vps-psiphon-2 uninstall` removes only
its own files. Numbers only, 1 to 99 — a word could collide with the first instance's
own file names.

**Gemini and YouTube on a busy node** are the usual reason for two. AI Studio refused 4 of 7
European exits in one check, with Google naming the right country, and none of the US ones; a
US exit is too far for a lot of video. So: one instance with `--region US` for Gemini,
`google.com` and AI Studio, another with near countries for YouTube. Then YouTube leaves from
an address `www.google.com` does not, and its captcha cannot be solved, so give that one
`--impersonate-youtube` — see [The captcha on YouTube](#the-captcha-on-youtube). A small node
can send everything through one instance: there the captcha can be solved, and one tunnel is
enough.

Which traffic goes to which instance is your routing. Split it by where the traffic
comes from, not per connection: then each user stays on one exit address, and each
watchdog judges the only tunnel its traffic uses. A pool of tunnels inside one
instance (`--tunnel-pool`, next section) splits per connection instead: one user leaves
from several addresses at once, and the watchdog's probes see whichever tunnel takes
them.

For a node that receives traffic from other nodes, Xray's `vlessRoute` makes the split
a config edit on each of them. VLESS lets a client set the 7th and 8th bytes of its
UUID — the third group — to anything: the server still authenticates the same user and
hands those two bytes to routing as a number. An upstream node whose outbound carries
`…-0002-…` in that group lands on the second instance with:

```json
{
  "vlessRoute": "2",
  "domain": [
    "domain:google.com",
    "geosite:google-gemini"
  ],
  "outboundTag": "psiphon-tun-2"
}
```

Put such rules before the general one: the first match wins. An ordinary UUID has
`4xxx` in that group — `vlessRoute` 16384-20479 — so it matches no small number and
falls through to the general rule.

### A pool of tunnels in one instance

Only with `--socks`: with a tun device Psiphon's client refuses to run more than one tunnel.
A pool divides a load between servers. It is no cure for Psiphon's in-proxy tunnels, which it
was first built against — see
[Bad tunnels: what they turned out to be](#bad-tunnels-what-they-turned-out-to-be). Separate
instances (previous section) divide a load too, by where it comes from: each user then keeps
one exit address, and each watchdog judges the one tunnel its traffic uses. Which suits a node
depends on its traffic; both are there to be tried.

`--tunnel-pool N` (1-32, default 1) sets Psiphon's own `TunnelPoolSize`: the instance
keeps up to N tunnels open at once, each to a server of its own, all in one country, and
spreads new connections over them. From 1.4 to 1.9 an instance with more than one did not
start; 2.0 fixed that.

Measured under a load of video (see [SOCKS and the packet path](#socks-and-the-packet-path)), two
tunnels made the difference at the higher load: 1 bad run of 42 against 7 of 28 with one; a
third added nothing.

The price:

- **One user leaves from several addresses at once.** Google judges a session by its
  address, and a session whose requests arrive from different addresses can get a
  captcha with no checkbox to pass. Separate instances, split by where the traffic
  comes from (previous section), never do this; a pool always does.
- **A rotation restarts the whole pool**, good tunnels included. Cutting one tunnel's
  connection would spare the others, but in 3 of 5 tries the client came straight back to
  the same server: it keeps the servers it knows, and only a restart on an empty config
  directory makes it draw new ones.

**How the watchdog judges a pool.** It judges every tunnel, each known by its exit address.
New connections are dealt out across the tunnels, so it repeats its requests until it has
reached each of them: YouTube's page names the address it saw (`"remoteHost"`) beside its
verdict (`"GL"`), and Cloudflare's test download (`speed.cloudflare.com/__down`) names it
in a header, `cf-meta-ip`. A Psiphon server's own address is usually not its exit's, so the
exit is the only name a tunnel has. One bad tunnel fails the check. A country that fails
rotates the pool before anything is downloaded. The journal gets one line per tunnel —
`exit 172.234.176.190; 2 of 2 tunnels seen` — and `status` shows the client's count.
`vps-psiphon update` keeps the setting; a fresh install without `--tunnel-pool` returns to
one tunnel.

**What a pool costs in checks.** The client hands new connections to its tunnels in turn,
and the users' own connections move that turn, so on a busy node the watchdog reaches a
tunnel at random. Measured on a test node with the turn made random, 20 checks of a pool of
two: 3.3 downloads a check on average, 2 at best and 8 at worst. Each is read whole, 2.1 MB
of tunnel traffic at the default size, so a pool of two takes about 7 MB of them a check —
about 60 GB a month — where one tunnel takes 2.1 MB, about 18 GB a month. From 2.1 to 2.3 a
download through an exit measured already was cut at its headers. At the 4 MB window of 2.4
a 4 MB download cut so still cost anything from 0.4 to 3.7 MB, depending on what was on its
way, no limit to count on. One setting governs the traffic instead: `--bulk-test-mb` makes
the download smaller or, at `0`, turns it off. YouTube's page is read whole, about 950 KB
of tunnel traffic, as many times as it takes to see every tunnel. Cut after the address, it
cost a third less on average, anywhere from a tenth to a half; over 300 reads on 20 exits
Google's verdict was the same however the page was read, and a third of a page was not
worth a second way of reading it.

### A client that sends IPv6 addresses

An advanced setting: it is needed only if sniffing on the inbound your users come in on has
`"routeOnly": true`. Without `routeOnly` xray itself puts the sniffed name in place of the
address, and the lanes reach Google by name.

A client that resolves names itself — its own DNS, a TUN mode without fake DNS — sends xray an
address rather than a name, and on a network with IPv6 that address is often IPv6. With
sniffing `"routeOnly": true` on the inbound (it keeps chains through your node to a user's own
server working) the sniffed name serves routing only, and the address stays the destination.
Whether it gets out is then up to the Psiphon server: on an exit without IPv6 such a connection
does not open on either path — the SOCKS5 refuses it at once, the packet path waits until it
times out. Everything else of that client works, so it looks like one site that does not load.
On 2026-12-19 IPv6 was missing on half the US exits behind a production lane (4 of 8) and on
part of the European ones behind its SOCKS lanes.

The cure is on the xray side, not in this script: give those connections a name again. A local
inbound whose sniffing has no `routeOnly` puts the sniffed name in place of the address, and the
lane reaches the destination by name — over IPv4 on the packet path (`ForceIPv4v6`), through the
Psiphon server's own resolution on the SOCKS5. Only connections to Google's names with an IPv6
address take the detour; everything else, the chains included, stays as it is. The script could
keep a lane on exits with IPv6 instead, but then every user of the lane would pay in rotations
for a few such clients.

Measured on a test node, 2026-12-19, exits without IPv6, the client sending the IPv6 address
with the name in the SNI:

| | Through the lane as it is | With the detour |
|---|---|---|
| `www.google.com`, packet path | timeout (12 s), 3 of 3 exits | 204 in 0.37–0.38 s |
| `gemini.google.com`, packet path | timeout (12 s), 3 of 3 exits | 200 in 1.3–1.8 s |
| `www.youtube.com`, SOCKS5 | refused in 0.015–0.021 s | 204 in 0.03–0.05 s |

On exits with IPv6 both ways work. The blocks, with `VLESS_IN` standing for the inbound your
users come in on:

```json
{
  "tag": "REENTRY",
  "listen": "127.0.0.1",
  "port": 10990,
  "protocol": "socks",
  "sniffing": {
    "enabled": true,
    "destOverride": [
      "http",
      "tls"
    ]
  }
}
```

```json
{
  "tag": "TO_REENTRY",
  "protocol": "socks",
  "settings": {
    "address": "127.0.0.1",
    "port": 10990
  }
}
```

The outbound goes anywhere in the list but first. xray sends every connection that no rule
matched to the first outbound, so with `TO_REENTRY` first such a connection goes through the
detour, comes back through `REENTRY` still unmatched and goes round again: on a test node one
request opened 12 693 connections in a second.

The rules go before the ones that send Google to the lanes:

```json
[
  {
    "inboundTag": [
      "VLESS_IN"
    ],
    "ip": [
      "::/0"
    ],
    "domain": [
      "domain:google.com",
      "geosite:google-gemini",
      "geosite:youtube"
    ],
    "outboundTag": "TO_REENTRY"
  },
  {
    "inboundTag": [
      "REENTRY"
    ],
    "domain": [
      "domain:google.com",
      "geosite:google-gemini"
    ],
    "outboundTag": "psiphon-tun"
  },
  {
    "inboundTag": [
      "REENTRY"
    ],
    "domain": [
      "geosite:youtube"
    ],
    "outboundTag": "psiphon-out"
  }
]
```

After the detour a connection no longer carries what the instance-selecting rules look at (a
`vlessRoute`, the inbound it came in on), so with several instances it goes to the ones named in
the `REENTRY` rules — the detoured connections are few — or each instance gets a detour of its
own. With `TO_REENTRY` not first there is no loop: after `REENTRY` the destination is a name,
and the first rule matches only addresses.

## Managing it

```
vps-psiphon                 state: region, server's country, exit IP, Google's verdict, Gemini's answer
vps-psiphon rotate          fresh tunnel → different exit IP
vps-psiphon region JP       change exit country
vps-psiphon pool 'DE NL FR' countries to rotate through ('' clears it)
vps-psiphon speed           50 MB single stream + 4 streams aggregate
vps-psiphon logs [n]        Psiphon client log
vps-psiphon watchdog [n]    watchdog journal
vps-psiphon update          the latest release from main, every setting kept; --force: even the same version
vps-psiphon uninstall       remove everything, including this CLI
```

A second instance answers to `vps-psiphon-2`, with the same commands.

## What gets installed

| File | Role |
|---|---|
| `/etc/default/vps-psiphon` | parameters |
| `/usr/local/sbin/vps-psiphon-run` | container launcher (`ExecStart`); at every start brings up the packet path, or with `--socks` writes the ports, the listen interface and the pool size, and writes the window, tactics off and the protocol list into Psiphon's config |
| `/usr/local/sbin/vps-psiphon-watchdog` | liveness + unusable-exit detector |
| `/usr/local/sbin/vps-psiphon-gemini-check` | asks Gemini itself whether it serves the exit |
| `/usr/local/sbin/vps-psiphon-youtube-check` | asks YouTube whether a browser on the exit is sent to its captcha; the watchdog runs it with `--impersonate-youtube` only |
| `/usr/local/sbin/vps-psiphon` | CLI |
| `vps-psiphon.service` | container under systemd, `Restart=always` |
| `vps-psiphon` device, `10.9.1.2/30` and `fd00:10:9:1::2/64` | without `--socks`, the packet path: a tun device owned by the client's user, and rules that route into it: `oif vps-psiphon` → table 5101 in IPv4 and IPv6, `from 10.9.1.2` → table 5101; `from fd00:10:9:1::2` is `unreachable`, so that no other program leaves through it |
| `vps-psiphon-watchdog.timer` | a check 5 minutes after the previous one ended |
| `/opt/vps-psiphon/config` | Psiphon config (container volume) |
| `/opt/vps-psiphon/curl-impersonate` | with `--impersonate-youtube` or `--impersonate-gemini` only: the latest curl-impersonate release, checked against its sha256 |
| `/var/log/vps-psiphon-watchdog.log` | watchdog journal |
| `/var/lib/vps-psiphon-watchdog.state` | watchdog counters |
| `/var/lib/vps-psiphon-watchdog.seen` | the last tunnel the watchdog logged |

For instance N > 1, every name above carries `-N`: `/etc/default/vps-psiphon-2`,
`vps-psiphon-2.service`, `/opt/vps-psiphon-2/config` and so on.

## The watchdog

Rotation triggers. Each rotates at the first failure except a slow tunnel, which waits for
a second failure in a row unless `--turbo` is on; the seventh applies only with
`--impersonate-gemini`, the ninth only with `--impersonate-youtube`, the tenth only with
`--seek-gl-ru`. With `--ignore-google` only the first, the fourth and the fifth apply:

1. **tunnel dead** — nothing answers through it: `packet-dead` or `socks-dead` in the
   journal. Every check goes by the path the instance has, the one its users are on.
2. **denied country** — Google places the exit in a sanctioned or Google-blocked
   region (`DENY_REGIONS`, default `RU BY IR SY CU KP CN VE`). Checked first,
   except with `--seek-gl-ru`, where only the tenth judges Google's verdict.
3. **country mismatch** — Google's verdict about the exit (`GL`) is not the country
   Psiphon reports for the server it connected to. Google has reclassified that
   address, and such exits break Google's AI services — see
   [A mismatch, not a country](#a-mismatch-not-a-country). There is no list of
   acceptable verdicts: the fault is the disagreement itself, and an exit where both
   sides say the same country works, whichever country it is. If either side cannot
   be read, nothing is judged.
4. **stalled tunnel** — the small liveness request is answered, but YouTube's page does not
   come at all. Judged by the absence of a response rather than its
   size, so Google's captcha — small, but a response — is never read as a stall.
5. **slow tunnel** — the exit answers, from the right country, and carries almost
   nothing. Psiphon picks its server once per tunnel, so a bad pick persists until
   something forces a reconnect, and both checks above stay green the whole time.
   The rate is measured on Cloudflare's speed test, `speed.cloudflare.com/__down`
   (`BULK_TEST_MB`, 2 MB by default), counted from its first byte on. Until 2.0 it was
   part of Chrome's installer from `dl.google.com`; through the same 15 tunnels, at rest
   and under load, Cloudflare's test read about a quarter higher every time, at 17 MB/s
   and at 90 alike, so the same floor is that much milder now; below
   `MIN_THROUGHPUT_KBPS` counts as a failure. The first byte is left out on purpose. A
   busy tunnel queues: a new request may wait seconds for its first byte while a
   download that is already flowing still runs fast — a page loads a little late, a
   video keeps its quality. The YouTube page, which the country check fetches anyway,
   is timed together with that wait, and at under 1 MB the wait outweighs the page
   itself: it reads a queue as slowness. The page's rate and the
   time `generate_204` took are still logged with every check, so a queue stays
   visible; it is just not judged. If the download itself cannot be fetched, the page
   is judged instead, so an outage on Google's side cannot rotate the tunnel forever.
   Why it is this large, see
   [The floor and the size of the download](#the-floor-and-the-size-of-the-download).
   At 2 MB every five minutes it costs about 18 GB a month; `--bulk-test-mb 0` turns this check off, at no extra traffic.
   Up to 2.2 it judged the page instead, and the page is mostly wrong: in 146,591 checks
   that measured both (28 September – 23 December 2026, five hosts) it read below the
   floor 17,023 times, and in 78% of those the download of the same check was above it.
   Every check logs its rate, which is what makes a gradual decline visible
   at all. A check reads, in one line of the journal:

   ```
   throughput 1353 KB/s (country DE, server DE); download 8192 KB at 1353 KB/s after
   the first byte (1.03s), page 270 KB/s; generate_204 in 1.2s
   ```

   (taken at 8 MB, the first default; the default is now 4)

   The numbers are real — one tunnel, measured the way the watchdog measures now — and
   they are why the page was replaced: the old test rotated this tunnel for a page at
   353 and 514 KB/s, while a download through it ran at 1353 KB/s — about 11 Mbit/s,
   enough for 1080p — behind a first byte that waited a second. The same evening
   another tunnel was rotated for a page at 208 and 291 KB/s while downloads through
   it read 3324 and 4045 KB/s and `generate_204` came back in 0.06–0.20 s. The
   download does not excuse a genuinely starved tunnel: on another node the same
   evening, three tunnels in a row gave a download 22–203 KB/s after its first byte,
   and those are rotated under either test.

   Two days on the download test bear this out. Over about 50 hours on 28–30
   September, on four nodes — five tunnels, one node running two — 2713 checks logged
   both readings. The page alone was slow 223 times, the download alone 7. After a
   slow page alone, the next check of the same tunnel downloaded above the floor 205
   times out of 221, while the page itself recovered only 147 times. Of the seven slow
   downloads, three sat on the edge, at 593 to 721 KB/s, and passed the next check;
   three fell on tunnels already on their way out, and the last on the final check in
   the logs. Where both failed, 115 checks, the median first byte per node was 1.8 to 7
   seconds: genuine stalls, which either test rotates.

   What matters is which rule would end a tunnel, and when. Run over all 81 tunnels,
   two failures in a row would have ended 17 on the same check under either test. The
   page would have ended 7 more one to three checks sooner — tunnels that were dying
   anyway, so there the download reacts up to fifteen minutes later. The page would have
   ended another 7 from 36 minutes to 10.3 hours sooner, while the download in between
   held medians of 2.6 to 7.7 MB/s, and 11 that the download never ended, 6 of them
   with the download above the floor on both checks; one of those went on serving for
   11.6 hours. The download ended one tunnel the page would have kept, and it was dying,
   with a first byte of 7 to 10 seconds. It never ended a tunnel before the page did.

   The slow pages came in two kinds. Most had a queue behind them: a median first byte
   of 0.6–0.8 s and `generate_204` in about a second. Two thirds of the rest came from a
   single tunnel on one node — 63 slow pages in 147 checks with a first byte in 0.16 s
   and `generate_204` in 0.12 s, the page at about 900 KB/s against a download of
   about 2000. There was no queue at all, and why the page was slow there is not known.
   The next tunnel on that node, 26 hours long, had 6 in 294. On a fast, quiet tunnel
   the page tops out near 2500 KB/s while the download reads 18 000: the page measures
   the round trip, not the channel.

   The floor is one number for every node, 800 KB/s. On the download it means that one
   connection sustains about 6.4 Mbit/s — roughly what 1080p needs. It was first
   fitted on the page: replaying three nodes' own logged history (~40 hours each,
   medians 1765 / 1987 / 3079 KB/s) through the window rule, 800 caused no rotation on
   any of them while 1000 cost the slowest two and 1200 five — and a real collapse is
   caught on the second check either way. A healthy tunnel downloads in the thousands
   of KB/s to the tens of thousands, so the floor sits no closer to health than it
   did. What made the old default of 100 useless was its distance from reality: a
   working tunnel reads in the thousands, so a fifteen-fold collapse passed for
   health. A new tunnel is judged from its first check, which after a rotation comes
   five seconds after the tunnel answers — there is nothing to wait out, see
   [The first check of a new exit](#the-first-check-of-a-new-exit). An earlier version
   excused the first reading; across four
   nodes over five weeks, with checks then ten minutes apart, of 276 tunnels with a
   slow first reading the excuse changed nothing for 28, spared 22 that went on to
   serve, and kept 226 that were rotated anyway one check longer — ten minutes each,
   45 hours in all.

   Slow and dead tunnels that pile up in every country of the pool at once, one rotation
   after another, came on these exits from Psiphon's in-proxy tunnels, which its
   servers had started to put first; the launcher now turns that off — see
   [Bad tunnels: what they turned out to be](#bad-tunnels-what-they-turned-out-to-be).
6. **Gemini refuses** — asked directly, at every check, like everything above, except
   with `--seek-gl-ru`, which keeps exits Gemini refuses by design. Gemini
   keeps a geo-check of its own that `GL` does not track, so an exit can pass
   everything above and still be refused — see
   [Gemini keeps its own geo-check](#gemini-keeps-its-own-geo-check). Its answer can
   also change while a tunnel lasts: an exit it had served for ten hours was refused,
   and an earlier version, which asked once per tunnel and then every two hours
   (`GEMINI_CHECK_SEC`, dropped from the settings by a reinstall), would have kept it
   up to two hours more. A refused exit stays refused. An answer that is neither a
   reply nor a refusal is logged as inconclusive and never rotates.
7. **Gemini captcha** — only with `--impersonate-gemini`. The page the Gemini check fetches
   anyway goes with a browser's TLS handshake, and a redirect to
   `www.google.com/sorry` rotates at once — see
   [A captcha that cannot be solved](#a-captcha-that-cannot-be-solved). No request is
   added.
8. **denied behind the captcha** — when the check's message is sent to Google's captcha,
   Gemini's own answer is out of sight; on some exits that is most checks. Then, and only
   then, the check reads the country Google Search places the exit in, and a country in
   `DENY_REGIONS` rotates at once — see
   [The captcha on the anonymous message](#the-captcha-on-the-anonymous-message).
9. **YouTube captcha** — only with `--impersonate-youtube`. The page of a current
   YouTube video, opened with a browser's TLS handshake, is redirected to
   `www.google.com/sorry`; it rotates at once — see
   [The captcha on YouTube](#the-captcha-on-youtube). Asked before Gemini, so an exit
   it rotates is not asked further.
10. **not RU** — only with `--seek-gl-ru`. Google's verdict about the exit is read and is
    anything but `RU`; it rotates at once. An unreadable verdict judges nothing — see
    [Looking for a Russian verdict](#looking-for-a-russian-verdict).

With `--impersonate-youtube` or `--impersonate-gemini` on, curl-impersonate must be in
place. The installer never leaves it missing: it puts the build in before anything else
and stops if it cannot. Should it go missing all the same, the watchdog does not work
around it: it logs an `ERROR`, judges and rotates nothing, and its unit fails until the
installer is run again; the checks, run by hand or by `status`, print `ERROR` and exit 5.

Only a slow tunnel waits for a second failure in a row, and with `--turbo` not even that
one does. Every other trigger is decisive: one failure rotates at once, because those do
not pass by themselves. Across four nodes' logs — two since mid-August, two since early
September — the check after a failure that did not rotate — ten minutes later, the
interval then — found Google's verdict about the exit unchanged 173 times out of 173,
and a dead or stalled tunnel still failing 98 times out of 113, carrying nothing in the
meantime. A slow tunnel had recovered by then about half the time, 387 times out of 755,
and that is what the second check is for.

A check during which the tunnel restarted — the installer, `rotate` or `region` — is
not judged: its readings belong to neither tunnel, and a decisive failure among them
would rotate the fresh one for nothing. The journal says so and the counters stay as
they were.

Psiphon replaces a tunnel on its own when the connection to its server drops: within
the same container and the same country, in about twenty seconds. That is why
`recovered` can name a different exit with no rotation in between. It sees only a
dropped connection, though — not a slow exit, a wrong country or a Gemini refusal —
which is what the watchdog is for. A check that coincides with such a replacement
reads the dying tunnel: its requests hang until Psiphon cuts them, the check ends that
same second, usually as a slow reading with `gemini: inconclusive (no reply)`, and
that failure is counted against the next tunnel. On one node it did not happen once in
48 hours; on a bad evening it happened twice across four nodes, and neither time was a
serving tunnel rotated, so it is left as it is.

Every tunnel that comes up is logged with its protocol — after a rotation, after such a
replacement inside the container, after any restart:

```
tunnel up: QUIC-OSSH (connected at 2026-10-29T19:24:13.851531498Z)
```

The watchdog reads it from the client's own store of dial parameters
(`psiphon.boltdb`), which holds, per server, the time a tunnel to it connected and its
protocol; the time in brackets is that record's, in UTC. The store keeps one record per
server and drops it within about a day, so this line is what keeps the protocols of past
tunnels. The client's notices name a tunnel's protocol only when diagnostic notices are
on, and those stay off — see what the launcher does under
[Bad tunnels: what they turned out to be](#bad-tunnels-what-they-turned-out-to-be).

Google's captcha wall (`302 → /sorry/index`) is not probed at all. It never justified
a rotation — a human solves a captcha in seconds — and the probe that watched for it,
the same search every ten minutes from the same address, was the most bot-like thing
the watchdog did.

For a slow tunnel the threshold is 2 failures in a row (`FAIL_THRESHOLD`; 1 in [turbo
mode](#turbo-mode)) — a run, not a window. At the 800 KB/s floor a degraded tunnel fails
every check: the one that once made a window necessary read 66, 434, 76, 100 and 89
KB/s, and it passed checks only because the floor was 100 then. A passing check between
two slow ones is more often load swinging in the evening, and a good exit, once rotated
away, is hard to win back: on one node it took ten rotations to find the next good
tunnel, and on a test box two of four European exits drawn in one night were ones Google
placed in Russia. On the first evening of the download test, 3 of 10 slow rotations on
four nodes came from a failure, a pass and a failure: two on tunnels dying at 119–160
KB/s with first bytes taking seconds, one on a tunnel whose failures read 696 and 425
KB/s with a sub-second first byte. A run spares the third and keeps the first two one
check longer. Its cost is a tunnel that alternates, which stays until two failures line
up. The window used to be five checks, then three; a reinstall drops `FAIL_WINDOW` from
the settings. Journal: `/var/log/vps-psiphon-watchdog.log`.

The count belongs to the tunnel it was taken on: the state file keeps the container's
start time next to it, and a tunnel started by anything — the watchdog's own rotation,
a reinstall, `vps-psiphon rotate`, `region`, a manual restart — begins from zero. One
rule replaces the two special cases there used to be, a reset after the watchdog's
rotation and the installer deleting the state file. Those two missed the manual
restarts: a fresh tunnel inherited the old one's slow reading, and one slow check of
its own rotated it away as "2 in a row" — that is how a good exit was lost on a live
node.

A check runs five minutes after the previous run ended, down from ten minutes between
checks once: a dead tunnel is seen about two and a half minutes after it dies on
average. A run that rotates goes on to check the new tunnel at once, so a slow tunnel is
rotated five minutes after its first failure. Each run fetches YouTube's front page through the
tunnel, about 900 KB — some 8 GB a month — Gemini's page and one message, about 900 KB
— some 8 GB — and the 2 MB download, about 18 GB a month (a pool takes more, see "What a
pool costs in checks"), which is noise next to the
users' own Google traffic leaving through the same exit; the captcha probe was a
different matter, an identical search query every time.

There is no cooldown between rotations. The count starts at zero after each rotation, so
without `--turbo` a slow tunnel always gets two checks, five minutes apart, while a
decisive failure rotates at the first, seconds after the tunnel answers. An earlier
version held rotations 30 minutes apart; across five deployments over three weeks that
cooldown held a rotation back 113 times and prevented none, because the failures that
asked for it were still counted when it expired. All it did was keep a known-bad exit —
dead, stalled, or one Google places in a denied country — for a median of ten more
minutes.

Rotation is meaningful here because Psiphon exits live on heterogeneous third-party
infrastructure — reconnecting changes both the address and the ASN.

### The first check of a new exit

Until 1.6 a rotation slept 45 seconds and left the new tunnel to the timer, which counted
its five minutes from the start of the run that rotated. In one node's journals, 566
rotations, the new tunnel's first check came at a median 305 s of its life — 10% before
246 s, 10% after 333 s. A tunnel that failed that check decisively had carried users'
traffic for those five minutes, and about one new tunnel in five did: a wrong country, a
mismatch, a dead or stalled tunnel, a captcha, a Gemini refusal. A slow one waited for its
second check, about ten minutes in.

Now the run that rotates waits for the new tunnel to answer — at most 45 s — then five
seconds more, and checks it at once. A decisive failure rotates again, and the run goes on
until a tunnel passes or reads slow for the first time. A new tunnel that comes up and does
not name its exit is asked only once more, without the 15 s pause and the repeat an ordinary
check gets: in one host's journals, 15 days and 1106 rotations, there were 62 such, 52 of
them dead and the other 10 failing their first check, and a dead one cost a median of 74 s
before the next rotation. The timer counts its five minutes
from the end of that run, so a slow tunnel gets its second check five minutes after its
first and is rotated in about five minutes instead of ten. A chain in the journal, with
DE added to the deny-list by hand for one run to force it:

```
08:22:32 check failed (denied-country (Google sees DE — sanctioned or Google-blocked)), 1 in a row
08:22:32 rotating away from exit 172.104.240.196
08:22:39 rotated: 172.104.240.196 -> 172.233.33.140
08:22:40 tunnel up: OSSH (connected at 2026-12-08T05:22:34.460690321Z)
08:22:40 youtube: ok — a browser gets the page of a current video
08:22:43 gemini: ok — Gemini replies, and places this exit in Netherlands
08:22:43 throughput 95850 KB/s (country NL, server NL); download 4096 KB at 95850 KB/s …
```

There is nothing to wait out: a new tunnel gains speed for a second or two, inside that
first download, and does not grow faster later. On a test box on 2026-12-08, 123 fresh
tunnels were read the moment they answered and again 30 s later, 15 of them also 4 minutes
later. The exit address and Google's verdict were the same every time, 123 of 123 and 15 of
15; the captcha verdict never turned from a page to the captcha or back, only to and from
inconclusive; and the download after its first byte ran at a median 1.0 of its first-second
rate at 30 s and 0.94 at 4 minutes. That hour brought no slow tunnel at all — the box
carried no load, and in-proxy tunnels, which gave most of the slow ones, have been off
since 1.0 — so whether a slow first reading recovers was not measured; it is still given a
second check. The five seconds are for the journal: the client stores a tunnel's record,
the one the `tunnel up` line takes its protocol from, about a second after the tunnel
answers, and a tunnel rejected sooner left no line at all.

A chain has no cap. Each rotation in it follows a decisive failure, as before; only the
five minutes between them are gone. On a test box a tunnel came up 2–4 s after the
rotation began and a check took about a second, and 108 rotations an hour for an hour did
no harm. Where no tunnel answers at all, each step is spent on timeouts — a couple of
minutes instead of five.

### The floor and the size of the download

Two settings in `/etc/default/vps-psiphon` decide what counts as slow:
`MIN_THROUGHPUT_KBPS`, the floor, and `BULK_TEST_MB`, the size of the download the rate is
measured on, 2 MB by default.

| Floor | Made for |
|---|---|
| 800 KB/s = 6.6 Mbit/s, the default | steady 1080p |
| 2000 KB/s = 16.4 Mbit/s, for example | steady 1440p |

The figures are YouTube's own. [For
watching](https://support.google.com/youtube/answer/78358) it asks for 5 Mbit/s at 1080p
and names nothing for 1440p; [for
uploads](https://support.google.com/youtube/answer/1722171) it recommends 16 Mbit/s at
1440p, 24 at 60 frames a second. Watching takes less than that — at 1080p 5 against 8 — so
a floor made from it has a margin. The floor may be any number: take the megabits you need
and multiply them by 122 to get KB/s, 16 Mbit/s is 1953.

Raise the floor only if YouTube in 1440p matters to you: Gemini gains nothing from it, and
more tunnels are rotated. A small raise, or exits as near as Europe from Europe, asks for
nothing else. If your exits are far away, like JP and SG from Europe, we recommend a larger
download along with a much higher floor: 6 MB at 2000, for example, about 55 GB a month
instead of 18. The next check reads the new values, no restart is needed.

**Why a far exit needs the larger size.** A new tunnel gains speed for a second or two, the
longer the farther its exit, and the watchdog judges it right after a rotation. A small
download sees little but that start. On 2026-12-25, from a node in Europe, 41 new tunnels
to JP and SG were read on their first download, some at every size and some not. All were
sound, at 2.8–4.4 MB/s over 8 MB:

| Size | Slowest reading | Below 800 KB/s | Below 2000 KB/s |
|---|---|---|---|
| 1 MB | 587 KB/s | 17 of 21 | 21 of 21 |
| 2 MB | 1026 KB/s | none of 41 | 41 of 41 |
| 4 MB | 1808 KB/s | none of 41 | 5 of 41 |
| 5 MB | 1903 KB/s | none of 20 | 1 of 20 |
| 6 MB | 2283 KB/s | none of 20 | none of 20 |
| 8 MB | 2810 KB/s | none of 41 | none of 41 |

Every reading below the floor here is a good tunnel taken for a slow one. [Turbo
mode](#turbo-mode) rotates it at once; without it the next check, five minutes later, has
to read slow as well. The larger the download, the fewer of them. Nearer exits did not need
more than 2 MB: the slowest of 7 to the US read 2362 KB/s and the slowest of 5 in Europe
6386. Tunnels that really are slow a small download catches as often as a large one: with
more viewers than a tunnel to JP or SG could carry, 27 of 32 downloads were below 800 KB/s
over their whole length, and 2 MB and 4 MB each caught 24 of them.

Up to 2.4 the default was 4 MB, on the ground that the download had to be larger than one
connection's window. That was reasoning, not a measurement, and it does not hold: 2 MB is
half of the 4 MB window and judges the floor of 800 as well as 4 MB does. Two things do
matter, and both are measured: the wait for the first byte, which is left out, and the start
of a new tunnel, which the size has to outlast. `update` replaces a stored 4, the old
default, with 2; any other size is kept.

### Turbo mode

`--turbo` rotates a slow tunnel at its first slow check instead of the second in a row. It
is the same rule with a threshold of one — `FAIL_THRESHOLD=1` in
`/etc/default/vps-psiphon` — and every other trigger rotates at the first failure anyway.

It was added after one evening, 16 December 2026. A tunnel read slow at 22:13:09 and was
rotated at its second check, at 22:18:35. Two exits Google placed in Russia were gone in
seconds; the next one read 74 KB/s at 22:20:30, then died, and was rotated at 22:26:44. A
good tunnel was up at 22:26:54, 13 min 45 s after the first slow reading, and 11 min 40 s
of that were the two waits for a second check. With turbo and the same exits it would have
taken about two minutes.

What it buys is the five minutes between the two checks, during which a tunnel that will
not recover goes on serving users. What it costs is the tunnels that would have recovered.
On one node, fourteen tunnels over 9–17 December 2026, 310 tunnels that read slow once got
a second check: 152 had recovered, 140 were still slow and 18 failed for another reason.
So about half of the rotations turbo adds replace a tunnel that was about to recover, and
each drops the connections open through it.

The first check of a new tunnel counts too. A slow one is replaced seconds after it
answers, in the same run, and the run ends only at a tunnel that passes — as with a
decisive failure, with no cap. That is the point on an evening when several exits in a row
are slow. In the same journals a new tunnel that read slow got that verdict at a median
46 s after the rotation began, 10% of them later than two minutes; turbo replaces it then
instead of five minutes later. It is also the risk where the slowness is the host's own,
such as a full port: no new exit cures that, and the tunnel is then replaced over and over
until the load drops.

### Rotating through a pool of countries

Psiphon takes **one** egress country, never a list, and rotating inside it retries
that country's servers — the very set that is exhausted when the country is busy.
Leaving the region empty (`auto`) does widen the choice, but it can answer from
another continent, and the watchdog would only notice a check later.

`REGION_POOL` closes that gap on this side: every rotation advances one step
through the list, so the retry draws on a different country while the exit stays
inside a set you chose.

```
bash psiphon_install.sh --region DE,NL,FR      # first entry is where it starts
vps-psiphon pool 'DE NL FR AT'                 # or set it later
vps-psiphon pool ''                            # back to a single fixed country
```

`vps-psiphon region SE` with SE outside the pool changes the country and leaves the pool as
you set it: the next rotation moves to the pool's first entry, and the command says so.

Keep the pool to countries near enough not to cost you the latency. Empty (the
default) keeps rotations in `EGRESS_REGION`.

Every rotation — the watchdog's and `vps-psiphon rotate` — starts the client on an
empty config directory, as `vps-psiphon region` does, and the launcher seeds
`psiphon.config` again from `/etc/default/vps-psiphon`. The client keeps the servers it
knows in that directory, and with it kept a plain restart kept bringing it back to the
same server in the country: rotations through a pool of four countries kept landing on
the same four exits — in one journal, 13 rotations into one country over two days all
came back to one server — and a pool with no good exit among them never left it.

### Why the country check is the one that matters

Google keeps its own opinion about where an address is, and that opinion can disagree
with everyone else's. YouTube publishes it in its page source as `"GL":"XX"`, which
costs one request and no credentials. Measured from a Finnish VPS, alongside two
independent geolocation services and wikidot.com — which blocks Russia outright and
therefore answers honestly:

| Exit | ip-api | ipinfo | Google | wikidot.com |
|---|---|---|---|---|
| Psiphon, region DE | DE | DE | `DE` | 200 |
| Cloudflare WARP | FI | FI | **`RU`** | 200 |
| The VPS's own address, over IPv6 | FI | FI | `FI` | 200 |
| The VPS's own address, over IPv4 | FI | FI | **`RU`** | — |
| A Russian VPS, as a control | RU | — | `RU` | **403, "Russia not available"** |

Only Google calls the WARP exit Russian. Independent geolocation says Finland, and
wikidot serves that exit normally while refusing a genuinely Russian address — so
this is not WARP leaking anyone's location. Google classifies those ranges that way
for its own reasons, and changing WARP endpoints does not help, because the
classification follows the range rather than the endpoint.

⚠️ **Probe with `curl -4`, or you will measure an address nobody uses.** The last two
rows are the same machine at the same moment, split only by which protocol the request
left over. On a dual-stack host `getent ahosts www.youtube.com` returns the AAAA first,
so an unflagged `curl` reads the country of the v6 address — while a Psiphon tunnel, and
usually the traffic you care about, leaves over IPv4. That is not a hypothetical: the
`FI` originally recorded for this VPS was an IPv6 reading, and forcing IPv4 turned it
into `RU`, which is a supported-country failure rather than the mystery it looked like.
Google also demonstrably rewrites an ordinary hoster address, not just a VPN provider's
ranges, once enough traffic through it looks like it belongs somewhere else.

```
# the host itself
curl -4 -s https://www.youtube.com/ | grep -o '"GL":"[A-Z]\{2\}"'

# through the tunnel; with --socks: --socks5-hostname 172.17.0.1:1080
curl -4 -s --interface 10.9.1.2 https://www.youtube.com/ | grep -o '"GL":"[A-Z]\{2\}"'
```

`vps-psiphon status` and the watchdog are unaffected by this: both read `GL` through the
tunnel, so they see the exit's own address and nothing else.

The consequence is therefore narrow and specific: **services gated on Google's view
refuse a WARP exit, while services with honest IP geolocation are unaffected.**
Psiphon is mostly consistent across both — most exits come back as the country asked
for, from Google and from the geolocation services alike. The ones that do not are
the subject of [A mismatch, not a country](#a-mismatch-not-a-country).

**`GL` is YouTube's verdict.** Force `-4` and take it at face value for YouTube. A `GL`
that agrees with the server's country says nothing reliable about Gemini, which runs a
geo-check of its own — that is the next section; a `GL` that disagrees is a sign of
trouble for all of Google's AI services and for music on YouTube.

### Gemini keeps its own geo-check

An exit can read as the right country to YouTube and still be refused by Gemini, and
the reverse happens too. Measured on one day across ten addresses, all logged out:

| Address | YouTube `GL` | Gemini |
|---|---|---|
| A Psiphon exit held for six days | `NL` | **refused, error 1060** |
| Four other Psiphon exits | `NL`, `DE` | replies |
| A Finnish VPS's own address, IPv4 | **`RU`** | replies, and places it in Finland |
| Another Finnish VPS's own address | `FI` | replies, and places it in Finland |
| A Dutch VPS's own address | `NL` | replies |
| Two Russian VPSes | `RU`, one not read | **refused, error 1060** |

The first row is the failure no country check can see: the tunnel fast, every check
green, and Gemini refusing it for days until its users noticed. The third row is the
mirror image.

Chatting without an account is part of Gemini — logged-out messages are answered by a
lighter model — so it can simply be asked: fetch the page for its session fields and
cookies, send one message. A serving address replies and states the country Gemini
places it in; a refused one returns error 1060 and no reply. Every refused address
above gave 1060 and every serving one replied, which is why one refusal is enough.

The answer can take a minute or more, and the check waits two minutes at most. On the packet
path a silent connection is not cut. Through the SOCKS5 Psiphon's servers close one after 30
seconds without a byte, so with `--socks` the check holds the message open with a second
request on the same HTTP/2 connection, its body trickling one byte every two seconds; without
it, every answer slower than 30 seconds, a reply or a refusal alike, reached the check as
nothing at all. A
long answer can open with a frame that is not a reply, so 1060 is read first, and only a
reply that names a place counts as served.

```
vps-psiphon-gemini-check            # through the tunnel
vps-psiphon-gemini-check --direct   # from the host's own address
```

Exit status 0 means served, 1 refused, 2 inconclusive, with `--impersonate-gemini` 3 a captcha
(next section), and 4 a denied country behind the captcha
([The captcha on the anonymous message](#the-captcha-on-the-anonymous-message)). The watchdog asks at every check and rotates on a refusal;
`vps-psiphon status` asks as well. What tells an address problem apart from your
account: an account-level restriction follows you from exit to exit, while this one
disappears the moment the exit changes.

### A captcha that cannot be solved

Not every node sends all of Google through the tunnel. A popular setup sends only
Gemini there and lets YouTube and `www.google.com` leave from the node's own address:
where Google places that address in Russia, YouTube comes without ads (and without part
of its music videos), while Gemini still needs a clean exit. That split has a failure
of its own.

Google can flag an exit for browsers alone. Gemini then answers a browser on that exit
with a redirect to its captcha on `www.google.com/sorry`, and the captcha remembers the
address it was issued for. Opened from that same address, it is an ordinary captcha
that can be solved. Opened from any other address it offers nothing to solve — only
"Please try your request again later" and a line `IP address: <opener> ≠ <flagged>` —
and in the split setup `www.google.com` leaves from the node's address, not the
exit's. Gemini stays closed to everyone on that exit until the exit changes. The node's
own IPv6 address is a different address too, so a split by protocol does not help.

The watchdog does not see it on its own. On one such exit, measured within a few
minutes:

| Request to `gemini.google.com` | Answer |
|---|---|
| plain curl through the flagged exit, with or without a browser's headers | the page |
| a browser's TLS handshake through it (Chrome, Firefox or Safari, via curl-impersonate), with or without a browser's headers, over HTTP/2 or HTTP/1.1 | `302` to `/sorry` |
| the same browser handshake through four other exits | the page |

The handshake decides. Through the same exit `www.google.com`, search and YouTube were
served as usual; only Gemini redirected. A browser handshake had got the page through
that exit right after it came up, so the exit was flagged while in use.

`--impersonate-gemini` installs [curl-impersonate](https://github.com/lexiforest/curl-impersonate),
its latest release, and the Gemini check sends its page request and its message with
the newest Chrome it knows. A redirect of the page to `/sorry` is exit status 3, and the
watchdog rotates at once. No request is added: they are the requests the check sends
anyway, only the handshake differs.

A redirect of the message alone is logged —
`inconclusive (the page passed; a browser's anonymous message was sent to /sorry)` — and
never rotates. The check's message is anonymous, sent without an account, while the
captcha `--impersonate-gemini` was built for is one that locked users out of Gemini. On one exit the
anonymous message went to `/sorry` on every check for hours, and Gemini kept serving
its users through that exit all the while; that captcha has not been shown to reach a
user. Until 1.4 the message went by plain curl even with the switch on, which
a contributor, zeroo011, pointed out
([PR #6](https://github.com/Chara-Freedom/vps-psiphon/pull/6)): on five of the six
exits where he tried it, a browser got the page and its anonymous message was sent to
`/sorry`. Without `--impersonate-gemini` the message still goes by plain curl, and its
`/sorry` is logged as `inconclusive (StreamGenerate sent to /sorry)`: a captcha for
curl's handshake says nothing about what a browser gets.

Leave it off where all of Google goes through the tunnel, as by default. There
`www.google.com` leaves from the same exit and the captcha can be solved — in one test
the flagged address was even let back to Gemini without one — so rotating would throw
away a usable exit. A captcha on the node's own address, where YouTube leaves directly,
is not the tunnel's and is not checked.

The build is checked against the sha256 digest GitHub publishes for it. The release and
its digest are read from the release page on github.com, not from the GitHub API: the
API's anonymous limit is 60 requests an hour per address, and an exit shares its
address with everything its users run — on one busy exit 26 of the 60 had been spent
within the hour, by others. That page is markup rather than a contract, and a newer
release may be renamed or broken, so when the latest cannot be read, fetched, verified
or run, a known-good release pinned in the installer, its digests written in, is taken
instead (`v2.3.2` at the time of writing; Google's flag answers any browser's
handshake, so an older Chrome serves as well). If that fails too — GitHub unreachable,
say — a first install stops before changing anything, and a reinstall keeps the build
it already has.

### The captcha on the anonymous message

The check's message is anonymous, and Google often sends it to its captcha. Then Gemini's
own answer — a reply or 1060 — is out of sight, and the check reads inconclusive. Measured:

| | Checks | Message sent to `/sorry` |
|---|---|---|
| Seven tunnels' watchdog logs, 2026-11-13 to 2026-12-01 | about 35 000 | 15 383 (44%); on one tunnel 71–86% a day in the last week |
| New tunnels in NL drawn one after another, 2026-12-01, 17 different exits | 37 | 34; Gemini replied twice, one page went unanswered |

Users were served meanwhile: on an exit where every check for hours ended in that captcha,
Gemini kept serving the people routed through it. What is behind the captcha the logs show
where it lifted: on 40 tunnels the captcha came and went, and the next verdict was a reply
30 times and a refusal never. 1060 itself was rare — three times in those 18 days, each on
a tunnel without the captcha. Whether plain curl and a browser's handshake see the message
differently, two comparisons say no: both got a reply on one exit, and both got the captcha
on the other.

A refusal can still hide behind it. A contributor, zeroo011, saw Gemini tell him, signed in,
that his country was not supported while the watchdog read inconclusive. On two such exits
Google Search placed the address in Iran and in Russia — in the `lang` attribute of its
front page, `lang="en-IR"` and `lang="en-RU"` — while YouTube and Psiphon both said the
Netherlands ([PR #6](https://github.com/Chara-Freedom/vps-psiphon/pull/6)). So when the
message meets the captcha, and only then, the check reads that attribute from
`www.google.com/?hl=en` by the same path. A country in `DENY_REGIONS` is exit status 4,
`DENIED`, and the watchdog rotates at once. Any other is logged beside the verdict —
`inconclusive (StreamGenerate sent to /sorry; Google Search: NL)` — and decides nothing; a
bare `lang="en"`, as on US exits, names no country. Among the 37 exits above, Search read
the Netherlands on every one it answered, the address the contributor had seen read
`en-RU` included.

### The captcha on YouTube

YouTube has a captcha of its own: on a flagged exit the page of a video is redirected to
`www.google.com/sorry`. Measured on 2026-12-02, each exit asked for the page of the
newest video on YouTube's own channel:

| Request | Exits | Video page redirected to `/sorry` |
|---|---|---|
| plain curl | 13 | 1 |
| a browser's TLS handshake (curl-impersonate) | 13 | the same 1 |

On that exit, asked five times over seven minutes, the page of the current video went to
`/sorry` every time, while the page of the oldest video on YouTube, asked four times in
between, kept loading — so the check takes a current video, not a fixed one. The YouTube
front page answered on every exit. In the same hour a browser opening Gemini's page was
sent to `/sorry` on each of 11 exits drawn in the US for seven tunnels within ten
minutes, and on 2 of 6 other exits.

`--impersonate-youtube` makes the watchdog look for it. At every check it searches YouTube
for `news` with the filters "last hour" and "video" (about 105 KB, up to 0.9 GB a month), opens
the page of the first video found with the newest Chrome curl-impersonate knows, through the
tunnel, and judges by its response head alone. A redirect to `/sorry` — of the search or of the video — is
exit status 3, and the watchdog rotates at once; 0 is a page served, 2 anything else,
which never rotates, and 5 a missing curl-impersonate. A page saying "Sign in to confirm
you're not a bot" is not the captcha and judges nothing: for a visitor without an account
it showed for both kinds of request on 8 of 9 exits checked that day.

Up to 2.6 the video came from the feed of YouTube's own channel. YouTube serves feeds from a
separate server, and that server often answers `503`, whoever asks and for any channel: on
2026-12-28 once to 100 requests of 100, 60 of them with no Psiphon in between. Without a video
the captcha went unwatched — in 8–14% of the checks on 2026-12-27 on two working nodes. Search is part of YouTube itself: it opened on all of 60 tunnels, the 11 with the captcha
among them. A video from the last hour and the channel's newest one, ten days old, gave the same
verdict on every tunnel where both were asked, 59 of 59. The filter "video" leaves Shorts out,
whose page judges nothing: it answers with a redirect to `/shorts/`.

```
vps-psiphon-youtube-check
```

It is independent of `--impersonate-gemini`: either can be on alone, and both share one
curl-impersonate build.

### AI Studio keeps a third one

Google AI Studio can refuse an exit that Gemini serves: the page opens, and the model
list fails with *"Failed to list models: User location is not supported for the API
use."* The verdict belongs to the exit, so it comes and goes as exits rotate, and two
servers can disagree at the same moment.

It is not the Gemini API's check, although the wording is the API's. The message comes
from the page's own model-list request, which only runs for a signed-in account —
logged out, the page is nothing but a redirect to sign-in. The public API, called with
a key through the very same exits, answered every one of them, including exits YouTube
places in Russia. So there is no anonymous way to ask, and vps-psiphon does not ask. It
does not need to: the exits AI Studio refuses are the ones the next section is about,
and a manual `vps-psiphon rotate` covers the rest.

### A mismatch, not a country

Fifty-nine exits (55 distinct addresses) in one night, each checked four ways — Google's
verdict, Gemini, AI Studio through a throwaway signed-in account, and the country
Psiphon reports for the server it connected to:

| Exit | Exits | Gemini or AI Studio broken |
|---|---|---|
| Google's verdict matches the server's country (FR, NL, DE) | 39 | 7 |
| Genuine US — the server in the US, and Google says US | 8 | 0 |
| Google says `US` for a server in FR, NL or DE | 6 | **6** |
| Google says `RU` for a server in FR, NL or DE | 6 | 6 |

The seven in the first row are refused by Gemini itself (error 1060), and the Gemini
check rotates them away. A `RU` verdict is a mismatch in name only: Google calls the
exit Russian, the refusal follows from that alone, and the denied-country check catches
it first. The `US` row is the real finding — a supported country, and broken every
time, while YouTube's pages keep loading and nothing else notices. A `US` verdict on a
European server looked like a harmless rewrite and was once accepted by default for
that reason — but genuine US exits work; what breaks is the disagreement. So the
watchdog compares Google's verdict with the country Psiphon reports and rotates on a
mismatch, and there is no list of acceptable verdicts at all.

By provider, DigitalOcean's servers in Germany fared worst that night — 9 of 11
broken, mismatched or refused — and Akamai's best, 7 of 7 fine. Psiphon does not let
you choose the provider, so that is information, not a setting.

### What a mismatch does to YouTube

One such exit was held and used through a signed-in browser: a European server placed
in Germany by Psiphon, by independent geolocation and by Google's own cookie-consent
page, while YouTube's `GL` read `US`. Gemini and AI Studio refused it, and watch pages
asked for a captcha — that came with the address, since the first request for a watch
page was sent to it whether signed in or not. A video blocked in Russia played. But
YouTube Music answered *"YouTube Music is not available in your area"*, and a whole set
of music videos showed a bare *"Video unavailable"* without naming any rights holder.

One of those videos lists 118 countries in its own `availableCountries`, the US and
Germany among them — and Russia too. So whatever country the licensing layer placed the
address in, it was neither of the two it had every reason to be, and for that video the
exit was worse than Russia. The video that played is allowed everywhere except Russia,
so it shows only that the address was not placed in Russia. The same bare *"Video
unavailable"* is familiar from Tor exits.

The two symptoms turn out to be one. The blocked video is an art track generated for a
*"… - Topic"* channel, and its 118 countries are almost exactly the
[120 where YouTube Music is available](https://support.google.com/youtubemusic/answer/6313540)
— the lists differ only in a few dependent territories. So the licensing layer placed
the address outside YouTube Music's market, which switches off YouTube Music and the
music licensed for it at once, and no rights holder is named because none blocked
anything.

The mismatch rotation therefore protects more than the AI services: it also keeps music
playing.

### Looking for a Russian verdict

`--seek-gl-ru` turns the country check around: it keeps only an exit Google places in
Russia, `"GL":"RU"`, and rotates every other readable verdict at once. On 3 March 2022
Google paused serving its ads to users located in Russia, YouTube included
([Google Ads policy update](https://support.google.com/adspolicy/answer/11940285)), so
YouTube through such an exit shows none. The pause still holds: on one node users saw ads
while its YouTube left from an IPv6 address Google placed in Finland, which is why its
traffic was pinned to the IPv4 address Google placed in Russia.

Such an exit is exactly what the rest of this section rotates away from, so the mode
changes what is judged:

- the deny-list and the mismatch rule are not asked. Psiphon offers no egress region in
  Russia, so a kept exit always disagrees with its server's country;
- Gemini is not asked: it refuses every exit Google places in Russia, and AI Studio does
  too — see [A mismatch, not a country](#a-mismatch-not-a-country). A tunnel in this mode
  is for YouTube alone: route nothing else to its outbounds, and keep Gemini, AI Studio
  and `google.com` on another tunnel;
- the liveness, stall and throughput checks stay as they are, and so does YouTube's
  captcha with `--impersonate-youtube`. Turn that on: the captcha lives on
  `www.google.com/sorry`, and with `google.com` leaving from another exit a user cannot
  solve it, so a captcha on this exit has to rotate.

How often the verdict comes. In one node's journals, up to fifteen instances, 13 November to
8 December 2026, 83 of about 1010 new tunnels drew `GL:RU` — 8%. By the server's country:
Germany 34 of 171, about 20%; France 23 of 223; the Netherlands 13 of 182; the US 9 of
347. On a test box on 8 December, 31 of 123 first readings were `RU`, 25% — France 14 of
36, Germany 12 of 36, the Netherlands 2 of 36. None of the 31 sent a browser to YouTube's
captcha, and all downloaded far above the floor. They were only 10 addresses, two of them
drawn seven times each: the verdict sticks to an address, and the same exits come back. A
pool of German and French servers finds one in a few tries, and with the first check right
after a tunnel answers that takes seconds — 4 s on the test box.

A second instance for it:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Chara-Freedom/vps-psiphon/main/psiphon_install.sh) \
  --instance 2 --region 'DE,FR' --impersonate-youtube --seek-gl-ru
```

`status` then shows `seek : RU` in place of the deny-list, `country : RU (the verdict this
tunnel looks for)` and `gemini : not asked`.

Refused together with it, before anything is written: `--impersonate-gemini` — Gemini
does not work on such an exit, so there is nothing to impersonate; `--no-watchdog` — the
search is the watchdog's; and a `--deny-regions` that names RU — it denies the very
verdict searched for. Without `--impersonate-youtube` it installs, and the captcha then
goes unwatched.

### When Google does not matter

The watchdog does not ask Google to learn where an exit is: Psiphon itself names the country of
its server, and no geolocation service is needed for that, one or several. It asks what Google
thinks of the exit. Google places some of them in the wrong country, and Gemini or AI Studio does
not work there: 12 of 59 exits measured in one night were like that, see
[A mismatch, not a country](#a-mismatch-not-a-country).

For a tunnel that is not meant for Google's services these rotations are only restarts.
`--ignore-google` leaves them out: neither the country Google names nor Gemini's answer is
judged, and what still rotates is a dead tunnel, a stalled one and a slow one:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Chara-Freedom/vps-psiphon/main/psiphon_install.sh) --ignore-google
```

YouTube's page is still fetched: one small request tells whether the tunnel is stalled and
names the exits of a pool. Google's country stays in the journal and in `status`, which then
shows `google : ignored` and `gemini : not asked`.

Refused together with it, before anything is written, is whatever judges by Google:
`--seek-gl-ru`, `--impersonate-youtube`, `--impersonate-gemini` and a `--deny-regions` with
countries in it.

### Optional settings

These live in `/etc/default/vps-psiphon`. That file is sourced by the shell, so **any
value containing spaces must be quoted** — unquoted, everything after the first space
is run as a command.

| Setting | Effect |
|---|---|
| `MIN_THROUGHPUT_KBPS=800` | throughput floor in KB/s: the rate of the watchdog's download after its first byte; not judged at `BULK_TEST_MB=0`. One value for every node; lower it only for a node that genuinely cannot reach it, raise it only for YouTube in 1440p, see [The floor and the size of the download](#the-floor-and-the-size-of-the-download). `0` disables the check |
| `BULK_TEST_MB=2` | size of that download, MB; about 18 GB a month at 2. `0` turns the check for a slow tunnel off |
| `FAIL_THRESHOLD=2` | slow checks in a row that rotate a slow tunnel; `--turbo` sets `1` |
| `TUNNEL_POOL_SIZE=1` | with `--socks`: tunnels kept open at once, 1-32; applies from the next restart (`systemctl restart vps-psiphon`) |
| `REGION_POOL='DE NL FR'` | countries each rotation advances through; empty pins rotations to `EGRESS_REGION` |
| `DENY_REGIONS='RU BY IR SY CU KP CN VE'` | countries the exit must never be in. Checked first, except with `--seek-gl-ru` and `--ignore-google`; empty disables it |
| `SEEK_GL_RU=0` | `1`: keep only an exit Google places in Russia — set it with `--seek-gl-ru`, which also refuses the settings that contradict it |
| `IGNORE_GOOGLE=0` | `1`: do not judge the exit by what Google thinks of it — set it with `--ignore-google`, which also refuses the settings that contradict it |
## Measurements

VPS in Finland (Hetzner, 12 CPU / 64 GB), August 2026, exit region DE.

**There is no rate limit.** The server reports `TrafficRateLimits: {downstream: 0,
upstream: 0}` with `ActiveAuthorizationIDs: []`. One gigabyte through a single
stream in twenty 50 MB blocks came out flat at 20.8–23.0 Mbit/s — first block
22.91, twentieth 22.93. No knee where `ReadUnthrottledBytes` would run out. A paid
subscription is not needed to lift a limit that is not applied.

| What | Value |
|---|---|
| Single stream | ~23 Mbit/s, steady across 1 GB — at Psiphon's default window, see below |
| 8 streams aggregate | 196 Mbit/s on one German exit, 53 on another |
| Upload, 4 streams | 62 Mbit/s |
| TTFB to DE/NL | 0.12 s |
| TTFB to SG | 0.8–1.1 s. One connection carried 1.6 Mbit/s at Psiphon's default window and 3.3–3.7 MB/s — about 28 Mbit/s — at the 1 MB one used up to 2.3, see [The window per connection](#the-window-per-connection) |
| Reconnects | none across the whole run, exit IP never changed |
| UDP | `UDP ASSOCIATE` → `REP=7 COMMAND NOT SUPPORTED`; `CONNECT` → `REP=0` |

Exit region sets the ceiling of one connection, since that ceiling is the window over
the round trip. Measured from Europe at the 1 MB window used up to 2.3, one connection carried
25–31 MB/s through NL and FR exits, 5.6–9.5 MB/s through US exits and 3.3–3.7 MB/s
through SG, each over a TCP tunnel: a far region costs speed, but at this window it no
longer makes an exit unusable, as it did at 128 KB. Tunnels over UDP ran slower than
that in the same night — 2.2–6.9 MB/s to the US. The individual server within a region
matters too — aggregate differed fourfold between two German exits.

### The window per connection

This is about the SOCKS5. The packet path has one window for everything, see
[SOCKS and the packet path](#socks-and-the-packet-path).

Every connection through the SOCKS5 is one SSH channel, and Psiphon gives each channel
a window of 4 × 32 KB = 128 KB by default. The window is how much the Psiphon server may
send down the channel before the client on the VPS allows it to send more. Once the
server has sent a full window it waits: the data has to reach the VPS and the grant has
to come back. That wait is the round trip (RTT), meaning the one between the VPS and the
Psiphon server, not the one to the site. Hence the ceiling: a connection moves at most
a window per round trip, however idle the tunnel is.

In practice less than a window is in flight. The client returns the window in batches
rather than after every piece, a rule Psiphon takes from OpenSSH: a grant goes out once
more than three 32 KB packets or more than half the window are unreturned. Against
OpenSSH's 2 MB window that is nothing, but at 128 KB the window comes back every
64–96 KB, so on average 32–48 KB has reached the VPS without being returned yet and
~80–96 KB is left in flight. On two nodes with different round trips a connection held
the same ~75 KB in flight, the signature of a fixed window — ~20 Mbit/s over a 30 ms
tunnel; the batches account for most of the gap to 128 KB. That is the single-stream
figure above. Psiphon keeps the window small on purpose: its client serves one person,
and a large window lets one bulk download queue ahead of everything else on the shared
SSH connection.

Since 2.4 the launcher sets `SSHChannelWindowSize` to 128 (4 MB), the largest value Psiphon
accepts; up to 2.3 it was 32 (1 MB). The first measurement chose 1 MB: a test box, exits in
DE, round trip held at ~30 ms, two runs per value on a different server each time (one
broken server each at 128 KB and 2 MB left out):

| Window | One connection | Small request, idle → behind 8 downloads |
|---|---|---|
| 128 KB (Psiphon's default) | 21 Mbit/s | 100 → 101 ms |
| 512 KB | 35–45 Mbit/s | 210 → 260, 260 → 265 ms |
| 1 MB | 110–300 Mbit/s | 99 → 102, 92 → 95 ms |
| 2 MB | 260–290 Mbit/s | 109 → 160 ms |
| 4 MB | 65–550 Mbit/s | 95 → 106, 108 → 250 ms |

At 1 MB one connection got several times faster and nothing else waited longer; from
2 MB a small request behind the downloads began to wait. But eight downloads that never
pause are not what a tunnel carries. On a busy node 232 connections were open and about
three moved data at any moment: a YouTube player takes a piece of 0.3–5.5 MB at full speed
and rests for several seconds. So on 25 December 2026 the two windows were compared again
under simulated viewers who do the same, in one tunnel, with small requests beside them:

| | Node in Europe, exits NL and FR | | Node in Tokyo, exits GB and NL | |
|---|---|---|---|---|
| Load | 134 and 230 Mbit/s | | 27–29 Mbit/s | |
| **Window** | **1 MB** | **4 MB** | **1 MB** | **4 MB** |
| One connection | 24–28 MB/s | 44–76 MB/s | 3.9–4.1 MB/s | 8.4–13.1 MB/s |
| A 2.5 MB piece | 0.12–0.17 s | 0.07–0.14 s | 0.74–0.77 s | 0.30–0.50 s |
| A 5.5 MB piece | 0.22–0.35 s | 0.11–0.23 s | 1.43–1.50 s | 0.50–0.59 s |
| Small request beside them | 0.15–0.16 s | 0.15–0.16 s | 0.72–0.75 s | 0.68–0.75 s |

Medians; four runs per window in Europe, all through one exit per country, and three and
four from Tokyo, where one more run, on a server slow even when idle, is left out. The wait
the first measurement saw does not appear, and a far exit gains the most, which is why 4 MB
is the default. Where the tunnel itself is full, the window decides nothing: with more
viewers than a tunnel from Tokyo could carry, one pair of runs favoured 4 MB and the other
did not. Not measured: an evening peak on a live node.

The price is memory. A connection whose reader stalls holds up to a window in the client:
30 stalled connections took about 36 MB at 1 MB and about 140 MB at 4 MB. On a host with
little memory and many users on slow links that is worth knowing.

It matters for whatever moves
a lot through one connection, and YouTube is the usual case: with QUIC unavailable a
player typically takes video and audio from one host over one connection. 1080p at 60
frames runs at roughly 5–9 Mbit/s, and the player keeps a margin above the bitrate it
picks, so it lands right at the default window's ceiling — ~20 Mbit/s at 30 ms, ~10 at
60 ms — and drops quality on any slower server. 1440p and 4K sit above that ceiling
outright. It changes nothing for Gemini, whose answers are small. The YouTube page the watchdog fetches rose only
1.3–1.7x: it is smaller than the window.

### Bad tunnels: what they turned out to be

Most of what the watchdog has had to rotate on busy exits — tunnels that report
themselves connected and carry nothing, and tunnels that crawl at a few hundred KB/s —
turned out to have one cause: Psiphon's in-proxy tunnels, which Psiphon's own servers
had started to put first. The way there took several wrong turns. They are kept here,
because each looked right at the time and the measurements behind them still stand.

1. **The window per connection** (August–September 2026). One connection was capped
   at about 20 Mbit/s by Psiphon's 128 KB channel window; the launcher raised it to 1 MB, and to 4 MB in 2.4 — see
   [The window per connection](#the-window-per-connection). Real and fixed, but it
   limits a connection, not a tunnel.
2. **The page test** (September). The watchdog judged the YouTube page, which reads a
   queue as slowness; it judges a download now, counted from its first byte — see the slow-tunnel check.
3. **The number of tunnels** (October). Rotations piled up on two exit hosts, dozens a
   day. A pool of three tunnels in one instance (`--tunnel-pool`) ran for a week against
   a single tunnel on a twin host: rotations for a dead SOCKS fell from 11 to under 3 a
   day, while the share of slow checks did not move beyond noise. It treated the
   symptom: a dead member was carried by the other two.
4. **The host's port** (October). Published here as the cause, and wrong. The two hosts
   shared an "up to 1 Gbit/s" port that ran at its guaranteed 100 Mbit/s on average,
   and when their users moved to another host, slow checks on one of them fell from 24%
   to 0% within a day. The conclusion rested on load slowing the tunnels down, and it
   barely does: on that host, tunnels that lived an hour or more — direct ones, almost
   all — had 3–8% of their checks below the floor under that load, against 0.3%
   without it. The quiet day after the move ran on one direct tunnel that came up
   before the users left; with no rotation, nothing new was drawn.

**What it was.** Psiphon's servers send each client *tactics*: parameters for the
client's network — timeouts, protocols and the like — that let Psiphon adapt to
blocking which changes by the week. The client applies them on top of its own config.
In October the tactics these exits received put in-proxy first: `InitialLimitTunnelProtocols`
set to `INPROXY-WEBRTC-SSH`, `INPROXY-WEBRTC-OSSH` and `INPROXY-WEBRTC-QUIC-OSSH` for the
first 10 candidates (`InitialLimitTunnelProtocolsCandidateCount`) of every tunnel
establishment — the container's start, and every reconnect inside it. The dead tunnels
began to pile up in the first week of October; the parameters themselves were read from
the clients' stores at the end of the month.

An in-proxy tunnel does not go to a Psiphon server directly. A broker, reached through
a CDN, pairs the client with a volunteer's proxy — Psiphon Conduit, running on someone's
phone or home computer — and the tunnel runs over WebRTC, on UDP, to that device and
from there to the server. That is what lets a user behind a censor reach Psiphon at
all, and for such a user it is a sound design. An exit is the opposite case: its network
is open, and its one tunnel carries a whole host's traffic, which a volunteer's link
rarely can.

Under that load in-proxy tunnels almost always either died within about five minutes —
the client still reporting a connected tunnel while SOCKS answered nothing — or crawled
at 100–400 KB/s. Of some sixty whose protocol is known, one lasted for hours, and one
held 9–11 MB/s for its first twelve minutes and was down to 1.2 MB/s at the next check:
a lottery decided by the volunteer's link, with few winning tickets. Without that load
in-proxy works — on an idle test box one in-proxy tunnel held a median of 7.9 MB/s for
two days and never fell below the floor. Direct tunnels (`SSH`, `OSSH`, `QUIC-OSSH`, `TLS-OSSH`) carried megabytes a
second for hours. A rotation is a restart, and a restart is a new establishment, so
each rotation drew in-proxy again: a storm went on until a direct tunnel came up by
chance. On one exit host, over the one day for which every tunnel's protocol is known,
checks on in-proxy tunnels fell below the floor 78% of the time (median 312 KB/s) and on
direct ones 12.5% (median 3074 KB/s); from the week in-proxy took hold, 75–90% of that
host's checks below the floor came from tunnels that lived under an hour. A host with a
dedicated 10 Gbit/s port went through the same storm one evening, 15 of its 16 tunnels
in-proxy — no port would have helped. UDP as such was not the problem there: `QUIC-OSSH`
tunnels held for more than a day. Under a heavier load of video they turned out to be a
problem of their own — see [QUIC under a load of video](#quic-under-a-load-of-video).

The protocol of a past tunnel was read from Psiphon's store of dial parameters
(`psiphon.boltdb`: a `LastUsedTimestamp` and a `TunnelProtocol` per server, a day or so
deep) and, live, from the sockets: an in-proxy tunnel has no TCP connection to a Psiphon
server at all, only UDP, plus a few kilobytes to the CDN. The watchdog now logs the
protocol of every tunnel that comes up, so the next such change shows in the journal on
the first day.

**What the launcher does.** In tunnel-core the client's config is applied first and the
tactics on top, so a protocol limit in `psiphon.config` alone is overridden. The
launcher therefore writes, at every start:

- `"DisableTactics": true` — no tactics are requested or applied;
- `"LimitTunnelProtocols"` — the protocols Psiphon itself offered these exits, minus
  the three in-proxy ones and, since 2.0, `QUIC-OSSH` — see the next section.

Diagnostic notices are left at Psiphon's default, off. They are the only notices that
name a tunnel's protocol, but on a busy exit they ran to about 25 MB a day — 140 lines a
minute under some 700 connections, nearly all of them `port forward failures`, one per
user connection that failed through the tunnel, which the client has no switch to
silence alone. That is hundreds of times what the watchdog itself writes, so the
watchdog takes the protocol from the client's store instead (`tunnel up` under
[The watchdog](#the-watchdog)).

`InproxyTunnelProtocolSelectionProbability`, which the tactics also set, is not read by
the client at all, and `InproxyAllowClient` is a server-side parameter; neither switches
in-proxy off. Turning tactics off gives up everything else they tune as well — they
exist for censored networks, and an exit does not sit on one.

Psiphon's tactics and its in-proxy network serve the people they were built for, and
serve them well. An exit server carrying a host's traffic is simply not that case.

### QUIC under a load of video

Of the direct protocols, `QUIC-OSSH`, the one over UDP, fails under the traffic of many
viewers. In the journals of five busy lanes from 2026-11-13 to 2026-12-17, the first check of
a new tunnel failed on speed (slow, dead or stalled; country and captcha left out) for 89 of
148 QUIC tunnels, 60%, against 97 of 522 SSH and OSSH ones, 19%. It held in every country and
every half of the month; in the evening it was 70% against 26%, and on the busiest lane 54 of
59 QUIC tunnels failed. On lanes carrying Gemini alone the difference was gone, 4% against
1–2%: it takes a load.

A test on 2026-12-18 reproduced it. Simulated viewers took chunks of 0.3–5.5 MB at full speed
with pauses of 3–15 s, the pattern measured on a busy lane, at 130 and 260 Mbit/s per lane,
five lanes at once, each on a server of its own. A run counted as bad when a chunk usually
took over a second or its slowest 5% over five seconds. With a QUIC tunnel in the run, 68%
were bad at 130 Mbit/s and 89% at 260; without one, 6% and 21%.

It is not the host's UDP receive buffer, left at Linux's default: in 29 of 55 bad QUIC runs
the buffer did not drop a single packet, while the good ones dropped more. What slows QUIC
down lies beyond the host and could not be told apart from here. So the launcher leaves
`QUIC-OSSH` out of `LimitTunnelProtocols`, and the client dials over TCP alone.

### Meek

The `MEEK` protocols wrap the tunnel in ordinary HTTP requests. They were made to hide
Psiphon from a censor, which an exit does not need, and they cost time: a small request
through a meek tunnel to a US server took 1.25 s, where SSH takes about 0.15 s. What they
limit is one connection, not the tunnel. On 2026-12-18 an instance allowed meek alone carried
2.2–2.5 MB/s over one connection through a US server and 10.2 MB/s over eight at once;
through servers in NL and DE, 7–9 and 28–44 MB/s. In a month of journals of busy lanes, 4 of
19 tunnels over `UNFRONTED-MEEK-OSSH` failed their first check on speed, against 15% over
SSH: not worse, on a small sample. So meek stays in the list. The watchdog measures one
connection, and a meek tunnel can read slower to it than it is for users, who open many.

## Pitfalls

- **`ListenInterface` is load-bearing.** The client runs on the host's network, and the
  image's config template says `"ListenInterface": "any"` — every address the host has,
  an open proxy. The launcher writes the interface of `BIND` at every start and does not
  start the client unless the file carries exactly that one value; the installer then
  checks that nothing of the client's listens anywhere else, and stops the service if
  it does. Keep it in mind if you edit by hand.
- **Since 1.4 nothing is published through docker.** With `--socks` the client listens on the host
  itself, so a host firewall applies to its ports like to any other, and a
  `DOCKER-USER` rule written for an older install has nothing left to filter.
  `ss -tlnp | grep 1080` should show your `BIND` address, never `0.0.0.0` or `[::]`.
- **Nothing but traffic bound to the device or from its IPv4 address may be routed into it.** Psiphon's
  server takes the client's address from the first packet of a session and answers
  there; a packet with another source address arriving first leaves the packet path
  dead for that session — see [SOCKS and the packet path](#socks-and-the-packet-path).
  A default route into the device does exactly that.
- **`status` does not show the tunnel's traffic.** On the host's network the container has no
  interface of its own. The packet path's is counted on its device: `ip -s link show
  vps-psiphon`.
- **Before 1.3 an empty region was not auto.** The image's config template carries
  `"EgressRegion": "SG"`, and the image replaces it only with a value that is not
  empty, so an empty `EGRESS_REGION` exited through Singapore. Since 1.3 the launcher
  writes both regions from `/etc/default/vps-psiphon` into `psiphon.config` on every
  start; an empty one is written as empty, which Psiphon reads as any country.
- **`--bind-loopback` requires the xray container to use host networking.**
  Loopback exists separately inside every namespace, so from a bridged container
  `127.0.0.1` names that container, not the tunnel. The default gateway address
  carries no such ambiguity and needs nothing changed about xray. The script checks
  and warns.
- **Moving the listening address is two edits, not one.** The installer rewrites
  its own files; the outbound lives in your panel, out of its reach. Until both are
  done the tunnel is up, every check reads green, and it carries nothing.
- **`TargetServerEntry`** in the Psiphon config pins one specific server, but it
  collapses the pool to size 1 with no failover and removes the ability to move
  off an unusable exit. Only the region is pinned here.

## Uninstall

```bash
vps-psiphon uninstall
```

Removes the units, the container, the image, the packet path (its device, rules and
routing table, IPv4 and IPv6), the config directory (with
curl-impersonate, if it was installed), the watchdog log and state — and finally
unlinks itself, so nothing is left to clean up by hand. It
then checks the disk and, if anything survived, names it and exits non-zero.

Each instance removes only itself: `vps-psiphon-2 uninstall` leaves the first one
running, and the image stays while any instance still uses it.

## Contributing

Pull requests go to the `dev` branch; `main` is brought up to `dev` at each release.
