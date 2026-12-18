# Lab power-down and power-up

`lab-down.sh` and `lab-up.sh` shut the whole lab down in order before a planned power cut and
bring it back afterwards. Both run on **pve1 as root**. The reasoning behind the order is in
HCB-513's plan document. In short:

- **Every VM disk is on TrueNAS NFS (`tank`).** TrueNAS goes down after the Proxmox hosts and
  comes up before them.
- **18 VMs are Proxmox HA resources.** The cluster has `ha: shutdown_policy=migrate`, so the
  scripts stop and start these VMs through `ha-manager set vm:<id> --state stopped|started`
  rather than `qm`. The *stopped* state survives the outage, so nothing starts on its own at
  power-up, and `lab-up.sh` chooses the order.
- **Elasticsearch.** Before the nodes stop, each cluster (lab2 and sectest, managed by ECM, and lab,
  which ECM only discovers) has shard allocation limited to primaries, ML upgrade mode on, and a
  flush. Data nodes stop before masters. Power-up runs in reverse, then sets allocation back to
  default and turns ML upgrade mode off. ECM needs no action: it has no stop operation, and its
  background sync only reads.

## One-time setup on pve1

```sh
# from a checkout of this repo (or scp the directory over)
scp -r scripts/lab-power root@pve1:/root/lab-power
ssh root@pve1
install -d -m 700 /etc/lab-power
# Elasticsearch credentials (optional; without them the ES API steps are skipped with a warning)
install -m 600 /dev/null /etc/lab-power/es.netrc
$EDITOR /etc/lab-power/es.netrc     # see es.netrc.example
cp /root/lab-power/lab-power.conf.example /etc/lab-power/lab-power.conf   # optional overrides
/root/lab-power/lab-down.sh --dry-run    # check what it would do
/root/lab-power/lab-up.sh --dry-run
```

## When the power cut is announced (about 30 minutes ahead)

```sh
ssh root@pve1
/root/lab-power/lab-down.sh --detach --yes
tail -f /root/lab-down.log
```

`--detach` runs the script as the transient systemd unit `lab-down`, so it keeps going if your
SSH session drops. You need that, because Paperclip and infra go down near the end. It takes
about 10 to 20 minutes. Any VM that has not shut down cleanly within its timeout is hard-stopped
(data loss is accepted).

1. ES consumers: otel-gw, lab2 Kibana, Fleet and pl, apm, then plex and docker2
2. ES cluster prep through the API
3. ES data nodes (lab2-04..06, es01..03, sectest-01)
4. ES masters (lab2-01..03, es04..06)
5. cchs, then docker (pihole, cloudflared, minio, media)
6. vault, nginx-lb01 and nginx-lb02
7. infra (Paperclip, ECM, Caddy, CI runners)
8. Wait for every HA LRM to go idle (the fallback is `disarm-ha freeze`), then shut down pve2
   and pve3, and pve1 a minute later

**Then, by hand, once the three hosts are off:** shut down TrueNAS (web UI), then the Synology
(DSM), then the network tier, or let them lose power.

If the power is cut partway through, the UPS and NUT handle the rest. pve1's `SHUTDOWNCMD` was
fixed for this on 2026-12-18; see `ansible/host_vars/pve1/main.yml`.

## When power is back

1. Network gear (UDM, switch, modem)
2. TrueNAS and the Synology. Wait until TrueNAS's web UI loads.
3. pve1, pve2 and pve3
4. Run:

```sh
ssh root@pve1
/root/lab-power/lab-up.sh --detach
tail -f /root/lab-up.log
```

`lab-up.sh` waits for quorum and for `tank` to be active, then starts things in this order:

1. The lab ES nodes (non-HA, masters first) and apm
2. The load balancers
3. docker
4. vault, then prints how to unseal it (3 of 5 keys). It does not wait for you.
5. infra
6. The lab2 masters (it waits for an elected master), then the lab2 data nodes
7. Allocation back on and ML upgrade mode off for every cluster
8. Kibana, Fleet and otel-gw, then plex, cchs and docker2

It is safe to run again: anything already running is left alone.

## Files

| File | What |
|---|---|
| `lab-down.sh` | power-down; `--dry-run`, `--yes`, `--detach`, `--skip-es-prep`, `--no-host-shutdown` |
| `lab-up.sh` | power-up; `--dry-run`, `--detach`, `--skip-es-post` |
| `lab-power-lib.sh` | shared helpers and the VM inventory (VM IDs and cluster URLs) |
| `lab-power.conf.example` | copy to `/etc/lab-power/lab-power.conf` to override the inventory |
| `es.netrc.example` | the format of `/etc/lab-power/es.netrc` (0600, never committed) |

If you add a VM, add its ID to the right list in `lab-power-lib.sh` or in the conf file.
`lab-down.sh` also stops any VM still running that the lists don't cover. It warns when it does,
but it can't know where in the order that VM belongs.
