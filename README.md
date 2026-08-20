# Janus

A local browser GUI for your LLM API keys — test them, chat with their models,
and export a ready-to-use [opencode](https://opencode.ai) config.
One Perl file. Keys never leave your machine.

## Screenshots

<p align="center">
  <img src="screenshots/setup-light.png" alt="Janus — provider setup" width="49%" />
  <img src="screenshots/chat-light.png" alt="Janus — chat" width="49%" />
</p>

## How it works

1. `janus.pl` starts a tiny server on `127.0.0.1:4444` (next free port if busy)
   and opens the GUI in your browser.
2. All test/fetch/chat traffic goes through that server — no browser CORS errors.
   Keys live only in your browser's `localStorage`.
3. A key can be `{env:MY_KEY}` instead of the literal key — the server reads it
   from your machine's environment when the request is made.
4. Close the tab → server stops by itself. Ctrl+C also stops it.

The server binds to localhost only and rejects requests from any other host or
origin, so other sites on your network can't reach it.

## Run it

### Linux — double-click (easiest)

1. Right-click `janus.pl` → **Properties** → **Permissions**.
2. Enable **Allow executing file as program**.
   (Same thing in terminal: `chmod +x janus.pl`)
3. Double-click `janus.pl` — the GUI opens in your browser.

Missing-module error? Install them once:

```bash
# Debian/Ubuntu
sudo apt install libwww-perl liblwp-protocol-https-perl
# Fedora
sudo dnf install perl-libwww-perl perl-LWP-Protocol-https
```

### Windows

1. Install [Strawberry Perl](https://strawberryperl.com) — it already includes
   every module Janus needs.
2. Right-click `janus.pl` → **Execute Perl Program**.
   (That's the entry Strawberry's installer puts in the right-click menu.)
3. If you don't see that entry — the .pl association is broken; run it from
   a terminal instead: `perl janus.pl`.

Any terminal also works on both: `perl janus.pl` (add a port number to
override: `perl janus.pl 8080`).

## Use it

- **+** adds a provider: Base URL (usually ends in `/v1`) + key or `{env:MY_KEY}`.
- **Test / Fetch models** verifies the key and pulls its models;
  a wrong URL ending is auto-fixed (e.g. missing `/v1`).
- **Test all** checks every key — and can be stopped mid-run.
- **Chat** to any model; **Config** tab copies/exports `opencode.jsonc`
  or a Hermes config.

Put the exported file at `~/.config/opencode/opencode.jsonc` — that's it.

## License

MIT — see [LICENSE](LICENSE).
