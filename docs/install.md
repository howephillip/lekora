# Installing the Lekora host plugin

Run this **on the machine that runs Hermes** (not on your phone). Needs Hermes 0.22 or newer and nothing else: the plugin has no extra dependencies.

## One command

```bash
hermes plugins install howephillip/lekora#plugin/lekora --enable && hermes lekora pair
```

It takes about 20 seconds on a new Hermes:
1. Installs and enables the plugin from this repo (Hermes' own installer).
2. `hermes lekora pair` backs up your Hermes config, then turns on the `lekora` messaging platform. This and step 1 are the only two config changes (`plugins.enabled` gains `lekora-platform`; `platforms.lekora.enabled: true` is added).
3. It starts Hermes if it isn't running. A running Hermes 1.x picks Lekora up by itself; an older one has to restart once, and you're asked first.
4. It prints the pairing QR code, a `lekora-pair://` link and the code. It works once and expires in 30 minutes.

Run `hermes lekora pair` again whenever you want a new code. When Lekora is already running it only prints the code.

If Hermes isn't set up as a background service, it won't be back after the computer restarts. `hermes gateway install` fixes that.

## Update
```bash
hermes plugins update lekora-platform && hermes gateway restart
```

## Pairing the phone
- The phone and the Hermes machine must be able to reach each other: same Wi-Fi, or both on Tailscale. Lekora advertises every route it finds (LAN and Tailscale) and the app uses whichever answers first.
- In the Lekora app tap **Scan the Code**, or copy the link and tap **Paste Code**. On the phone itself you can also just tap the link; Lekora then asks before it connects.
- Over SSH from a phone terminal (e.g. Termius), run `hermes lekora pair --no-qr` and tap the link.

## Paired phones
- `hermes lekora devices` lists every phone ever paired: ID, name, active or revoked, and when it last connected.
- `hermes lekora devices --revoke <ID>` removes a phone (repeat `--revoke` for several). A connected phone is cut off at its next message; the app then forgets the instance and its setup screen says it's no longer paired.
- "Forget This Instance" in the app also removes the phone here. If the instance couldn't be reached at the time, the app says so; revoke it with the command above.

## Security
- Every connection is encrypted with a certificate the plugin creates itself; the pairing code carries its fingerprint and the phone accepts only that certificate. See `docs/encryption.md`.
- The certificate and key are in `~/.hermes/lekora-tls/` (owner-only). Deleting that folder means every phone must pair again.

## Where things live
- Data: `~/.hermes/lekora.db` (override with `LEKORA_DB_PATH`). Safe to keep across re-installs.
- The port is chosen once and saved in that database, so restarts keep the same address.
- Extra address to advertise (a domain you own): `hermes lekora pair --host my.domain.example`. Only the name or IP: no `https://`, no port. Or type it in the app: Get Started > My Own Setup.

## Undo
```bash
hermes config set platforms.lekora.enabled false
hermes plugins disable lekora-platform   # or: hermes plugins remove lekora-platform
hermes gateway restart
```
The config from before Lekora is `~/.hermes/lekora-backups/config/default/config.yaml.original`. Pairing data stays in `lekora.db` unless you delete it.
