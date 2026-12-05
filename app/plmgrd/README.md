# plmgrd

PL (FPGA) image manager for tezuka on the PlutoSky R2. Programs ask it for a PL **module** by name (`maia`, `dvb`,
`lte`, `docsis`) and hold a **lease** while they use it. plmgrd loads the smallest library image that has the module,
through `fpga_manager`, or does nothing when the running image already has it. It never starts or stops the programs:
they ask, it loads.

Off by default. Enable with `fw_setenv plmgrd_enabled 1` and reboot (or `/etc/init.d/S26plmgrd start`). Extra
arguments go in `plmgrd_args`.

## Library

`/boot/plmods/<dir>/manifest`, one directory per image (shipped from `board/tezuka/<board>/plmods/`):

```
# comments to end of line
name=lte kind=profile modules=maia,dvb,hdzero,lte file=lte_v2.bit.bin
```

`file` is in `fpga_manager` format (`bootgen -process_bitstream bin`). Three kinds:

* `kind=profile`: a full bitstream; `modules` is everything in it.
* `kind=shell`: a full bitstream with a reconfigurable slot. `modules` is the static part. Also
  `slot_ctrl=0x7C490000` (CTRL register: bit 0 decouple, bit 1 slot reset), optional `slot_magic=0x534C4F54` (read at
  CTRL+4 before every partial load), `slot_module=` (what is in the slot after the full load) and `blank=` (what to
  fall back to when a partial load fails).
* `kind=module`: a partial bitstream for one shell's slot: `shell=`, `modules` (what it provides, may be empty), and
  optional `id_reg=`/`id=` (read after the load; a mismatch fences the slot off and loads `blank`).

```
name=spike kind=shell modules=maia,dvb file=spike.bit.bin slot_ctrl=0x7C490000 slot_magic=0x534C4F54 slot_module=dfx_a blank=dfx_blank
name=dfx_b kind=module shell=spike modules=counter_b file=dfx_b.bit.bin id_reg=0x7C480000 id=0xB
```

The boot bitstream is always the item `stock`: the file `bitstream_image` names in `/boot/uEnv.txt` (else the
flash env, else `system_top.bin`), with modules `maia,dvb` (`-M` changes that). `PROVENANCE` beside each blob says
where it came from.

## Protocol

One flat JSON object per line, both ways, on `/run/plmgrd.sock` (root only) and TCP 5700 (`-p 0` turns TCP off; there
is no authentication, so it is for a trusted LAN). A lease lives as long as the connection: when the client exits
or crashes, the kernel closes the socket and the lease is gone.

| request | answer |
|---|---|
| `{"op":"acquire","module":"lte","client":"srsenb","revocable":false,"wait":true}` | `{"ok":true,"lease":7,"module":"lte","image":"lte"}` or `{"ok":false,"error":"busy","holders":"maia-httpd:maia"}` |
| `{"op":"release","lease":7}` | `{"ok":true}` |
| `{"op":"status"}` | image, swap in progress, leases, queue, counters, last error |
| `{"op":"list"}` | rescans the library: `{"ok":true,"items":"stock=maia,dvb;lte=...","current":"lte"}` |
| `{"op":"load","image":"stock","force":false}` | admin: put an image in place and hold nothing |

Events to lease holders: `{"event":"revoke","lease":7,"module":"maia","deadline_ms":5000,"for":"lte"}` (stop using
the PL and release before the deadline), `{"event":"lost","lease":7}` (the deadline passed and the swap went ahead).

Rules:

* **A full swap reloads the whole PL**, so it revokes every lease, including ones whose module the new image also
  has. Holders re-acquire afterwards, which is immediate when the new image covers them.
* **A partial load only touches the slot**, so it revokes only leases on what the slot provides. A lease on the
  shell's static part (maia-httpd's `maia`) is not touched, and no driver, iiod or piiod is touched either.
* To get a module in, a partial load into the running shell beats any full swap. Otherwise plmgrd picks the
  configuration (full image, or shell then module) that keeps the most current holders, then the smallest.
* A swap only happens when every holder is **revocable**; otherwise the request is `busy`, or queues with
  `"wait":true`.
* A **fresh** request may preempt revocable holders. A **queued** request preempts them only if it is not revocable
  itself. So a waiting LTE session gets past maia-httpd, but two revocable background services that need different
  images never take turns forever.
* Something holding `/dev/uio*` or a converter IIO device **without a lease** blocks the swap (`busy: unleased PL
  users maia-httpd(12499):uio0`). That is checked before anyone is revoked or anything is stopped.
* With no leases, nothing unloads: the image stays until something needs another one.

## The swap

A partial load: park TX, CTRL = decouple + reset, write the partial with `flags=1`, CTRL = decouple only (out of
reset while fenced off), CTRL = 0, check the ID. 17-22 ms on the R2 with the DFX spike's RP-A partials (~500 KB),
during a 30.72 MS/s RX stream that kept running.

A full swap:

1. Park TX (-89.75 dB, TX LO powered down). It stays parked afterwards; the client un-parks when it is ready.
2. AD9361 FIR off and 30.72 MS/s, restored at the end. Rebinding the ADC driver runs the digital interface tune at
   25/40/61.44 MS/s; with the FIR decimating x4 two of those rates are refused, a nested tune runs inside the first,
   and every delay fails (`Tuning RX/TX FAILED`). With the FIR off it passes and stores delays for the new bitstream.
3. piiod: `quiesce` on `/run/piiod.ctl`, `resume` afterwards. Stock iiod (USB, or everything with
   `iiod_impl=stock`): `S23udc stop` / `start`.
4. Unbind maia UIO, DDS, ADC, both DMAs; write the bitstream; rebind. `ad9361-phy` stays bound (rebinding it powers
   the TX LO up). A failed load falls back to stock.

What it loaded is kept in `/run/plmgrd.state` (`image`, or `shell/module`). Without it (plmgrd restarted, or a `pl_reload.sh` from before), the
last `fpga_manager ... writing X` line in `dmesg` names the file.

## plctl

```
plctl status | list | load IMAGE|MODULE [-f] | stock [-f]
plctl hold MODULE [-r] [-w]                        hold until Ctrl-C or revoked
plctl run -m MODULE [-r] [-w] [-1] [-n NAME] -- CMD [ARGS...]
plctl -H pluto.local:5700 ...                      from a host
```

`run` holds the lease for a program that doesn't speak the protocol: acquire, start CMD, and on a revoke stop it
(SIGTERM, SIGKILL at the deadline), release, wait for the module, start it again. `-1` exits after a revoke instead.
If CMD exits by itself, plctl releases and exits with its status. If plmgrd restarts, CMD keeps running and plctl
re-acquires. For an init script:

```
start-stop-daemon -S -b -m -p /var/run/maia-httpd.pid -x /usr/bin/plctl -- \
    run -m maia -r -w -n maia-httpd -- /usr/bin/maia-httpd --listen 0.0.0.0:80 ...
```

## Testing

`-n` is a dry run (no PL changes) and `-D` logs to stderr, so the lease logic can run on any Linux host:

```
gcc -fsanitize=address,undefined plmgrd.c -o plmgrd && gcc plctl.c -o plctl
./plmgrd -n -D -L ./lib -S ./stock.bin -s /tmp/plm.sock -p 0
```
