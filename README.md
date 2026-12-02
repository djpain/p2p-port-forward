# p2p-port-forward: Unraid dual-client fork

A User Scripts job for each torrent client, sharing one Unraid WireGuard tunnel. Each job renews its own Proton NAT-PMP TCP/UDP lease, sets its client's peer port to the assigned public port, and installs tunnel-only Docker forwarding rules. This fork adds Transmission support to [sombreserotonin/p2p-port-forward](https://github.com/sombreserotonin/p2p-port-forward).

## Requirements

- Unraid with native WireGuard and Docker using the iptables backend (`DOCKER-USER` chain), plus the User Scripts plugin.
- A paid Proton VPN account and a WireGuard config for a P2P server with NAT-PMP enabled.
- A qBittorrent container with `curl` and a Transmission container with a `transmission-remote` compatible with its daemon. The LinuxServer images are the intended starting point. Both need `natpmpc` (libnatpmp 20230423 or newer); the script installs missing Alpine packages as root if needed.

## Setup

1. Import the Proton configuration into Unraid Settings → VPN Manager. Use **VPN tunneled access for Docker**, activate the tunnel, and optionally enable Autostart. Note the tunnel name (usually `wg0`). Proton's NAT-PMP gateway is `10.2.0.1`.
2. Set both containers' Network Type to **Custom: wg0**, or your actual tunnel name. Do not attach them to another Docker network. Use distinct, unused host peer-port slots: `6881` for qBittorrent and `51413` for Transmission (TCP and UDP for each). If publishing peer ports in the Unraid Docker templates, use these fixed host numbers; do not try to publish a new port every time Proton issues a lease. Never forward the WebUIs on your router or use their ports as the peer-port slots.
3. In qBittorrent, turn off **Use UPnP / NAT-PMP port forwarding**, and turn on **WebUI → Bypass authentication for clients on localhost**. Preserve normal WebUI authentication for other addresses. In Transmission, turn off automatic port forwarding and random peer port on startup; allow local RPC from `127.0.0.1`. Keep existing Transmission RPC auth enabled if configured (see below).
4. If upgrading, abort and unschedule the original script first. It doesn't clean up its broader firewall rules on exit. If it previously installed rules, schedule a reboot of Unraid before enabling this fork to clear those runtime rules. The fork's normal exit removes its own rules.
5. Create two jobs in **Settings → User Scripts**. Paste the contents of [p2p-port-forward-script.sh](p2p-port-forward-script.sh) into each job. Immediately below `#!/bin/bash`, insert the corresponding snippet and adjust the container names, tunnel, and **internal** WebUI ports to match your setup:

   **qBittorrent**

   ```bash
   CLIENT_TYPE=qbittorrent
   CONTAINER=qbittorrent
   WGINTERFACE=wg0
   LISTENING_PORT=6881
   WEBUI_PORT=8080
   ```

   **Transmission**

   ```bash
   CLIENT_TYPE=transmission
   CONTAINER=transmission
   WGINTERFACE=wg0
   LISTENING_PORT=51413
   WEBUI_PORT=9091
   # TRANSMISSION_NETRC=/config/rpc.netrc
   ```

   For an authenticated Transmission RPC, set `TRANSMISSION_NETRC` to a file readable by `transmission-remote` **inside** the container. For example, create `/config/rpc.netrc` on the existing appdata mount with permissions `0600` and a line in the format `machine 127.0.0.1 login YOUR_RPC_USER password YOUR_RPC_PASSWORD`. Don't paste your credentials into the User Script, this repository, or a support log. If you set a custom Transmission RPC URL path, this version assumes the default `/transmission/rpc`.
6. Select **Run in Background** for both jobs. Wait for both logs to show a `VPN lease active` line, with two **different** public ports. When verified, schedule both jobs **At Startup of Array**.

## Verify before resuming downloads

- Check each container exits through Proton, not your ISP, and loses internet access when the tunnel is taken down. This script opens ingress; it does not implement an egress kill switch.
- Follow the logs (substitute your exact names): `tail -f /var/log/natpmp_forward_qbittorrent.log /var/log/natpmp_forward_transmission.log`. Confirm each client's displayed peer port equals its own reported public port across several renewal cycles.
- While both clients are listening, check each public TCP port from outside the tunnel, against its VPN exit IPv4 address. A leased port or a matching UI setting alone does not confirm reachability. A TCP probe does not verify UDP.
- If TCP and UDP get different public port numbers or Proton echoes the wrong internal port, that job declines to forward and retries. Check the NAT-PMP output and verify both jobs are using different `LISTENING_PORT` values and the same intended tunnel. `iptables -t nat -S PREROUTING` and `iptables -S DOCKER-USER` show the tagged rules.

## How it works

The two clients use distinct internal ports in their NAT-PMP requests, so Proton can distinguish the leases even when both requests traverse the same tunnel. Each client must listen on the assigned public port, not the fixed internal port, so it can announce the right port to peers. The fork rewrites incoming traffic addressed to the fixed port on WireGuard ingress to the assigned peer port at the correct container IP. Renewal attempts start 35 seconds apart by default for a 60-second lease. If a job cannot validate a lease or confirm its peer port, it removes its tagged rules and retries; it does not change Docker's own rules.

Local test command: `python3 -m unittest discover -s tests -v`. Tests exercise the Bash script with fake Docker, NAT-PMP, RPC responses, and firewall tools. Live ingress on Unraid/Proton still needs to be verified.

---

## Changelog

### v0.4.0

Fixes qBittorrent staying firewalled even though the log shows a mapped port ([#6](https://github.com/sombreserotonin/p2p-port-forward/issues/6), [#9](https://github.com/sombreserotonin/p2p-port-forward/issues/9)). Thanks to [peglah](https://github.com/peglah) for pointing to the iptables approach.

- qBittorrent's listening port is set to the forwarded port through the WebUI API. New setting: `WEBUI_PORT`.
- Incoming traffic on `LISTENING_PORT` is sent to the forwarded port in the container, and allowed past Docker's firewall.
- `curl` is installed in the container alongside `natpmpc` if it's missing.

### v0.3.1

Thanks to [gautamk](https://github.com/gautamk) for the ideas in this release ([#7](https://github.com/sombreserotonin/p2p-port-forward/pull/7)).

- Settings are checked at startup, with a clear `ERROR:` if one is invalid.
- Settings can be overridden with environment variables.
- One copy can run per container, so two containers can each have their own script.
- Clearer messages when the container doesn't exist (lists the running containers), isn't Alpine-based, or the `natpmpc` install fails.
- A timed-out `natpmpc` request is now logged as a timeout instead of empty output.

### v0.3.0

- `natpmpc` is checked every loop and reinstalled if missing, so port forwarding survives container image updates.
- Log rotation fixed: the log is cleared once it passes `LOG_MAX_BYTES`. The old age-based check never ran, so the log grew until reboot. `LOG_RETENTION_DAY` has been removed.
- Waits for the container instead of exiting if it isn't running at startup.
- Only one copy can run at a time; aborting the script releases the lock immediately.
- Timeouts on all Docker calls.
- Both the TCP and the UDP mapping are checked.

### v0.2.0

- Initial release by the-ephus.

---

## License

GPL-3.0. See [LICENSE](LICENSE).
