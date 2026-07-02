# EasyVoIP

One command sets up your own **internal VoIP phone server** (Asterisk 20 / PJSIP).
Users on the server get extensions and call each other over the internet or LAN -
no real phone number and no external trunk required.

## Install

**A) Softphone apps** (Zoiper / Linphone on a phone or computer):

```bash
wget -qO- https://raw.githubusercontent.com/mariamtchelidze66/easy-voip/main/install.sh | bash
```

**B) Browser calling panel** (call from a web page, no app to install):

```bash
wget -qO- https://raw.githubusercontent.com/mariamtchelidze66/easy-voip/main/install.sh | bash -s -- --panel
```

Run it as **root** on a fresh Debian/Ubuntu server.

> The `--panel` option requires a **domain** pointed at the server. Browsers
> only allow microphone access over HTTPS, so the panel needs a real
> Let's Encrypt certificate. Without a domain, use option A (softphone apps).

The installer asks you for:

- the public/LAN IP phones will reach the server on (auto-detected)
- the SIP port (default `5060/udp`)
- the RTP media port range (default `10000-20000/udp`)
- an optional **domain** - if its DNS already points to the server, a free
  Let's Encrypt certificate is fetched and **encrypted SIP (TLS 5061 + WebRTC/WSS 8089)** is turned on automatically
- how many extensions to create, and **each extension's own password**

## What it fixes for you automatically

These are the exact things that break a hand-built Asterisk and give you *no audio*
or *unregistered phones* - all handled up front:

- `chown asterisk:asterisk` on every config (otherwise endpoints never load)
- full `systemctl restart` (a `pjsip reload` does **not** pick up new endpoints)
- opens SIP + RTP ports in `ufw` / `firewalld` (otherwise one-way or no audio)
- NAT survival: `rtp_symmetric`, `force_rport`, `rewrite_contact`, external IP set
- SSL auto-renewal hook that reloads Asterisk when the cert renews

## Using it

### Browser panel (option B)

Open `https://your-domain:8443` in any modern browser, enter an extension
number and its password, press **Connect**, then type another extension and
press **Call**. Dial `600` for the echo test.

The panel is served by nginx on port `8443` with your Let's Encrypt
certificate, and the SIP WebSocket is proxied to Asterisk internally - so only
`8443/tcp` needs to be open for it.

### Softphone apps (option A)

Point any SIP softphone (Zoiper, Linphone, Groundwire, ...) at the server:

- **Server / Domain**: your IP or domain
- **Username**: the extension number (e.g. `101`)
- **Password**: the one you set during install
- **Transport**: UDP (or TLS 5061 if you enabled a domain)

**Test audio:** register one phone and dial `600` - the echo test plays your
voice back. **Two-way call:** register two phones and dial one extension from the other.

## Uninstall

```bash
wget -qO- https://raw.githubusercontent.com/mariamtchelidze66/easy-voip/main/uninstall.sh | bash
```

Asks before deleting, backs your configs up to `/root/easyvoip-backup-<date>` first,
then stops the service, removes the package, deletes the configs/keys, closes the
firewall ports it opened, and removes the SSL auto-renew hook.

## Manage

```bash
systemctl restart asterisk      # restart
asterisk -rvvv                  # live console
asterisk -rx "pjsip show endpoints"
```
