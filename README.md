# Omasshd

An [Omarchy](https://omarchy.org/) bar-widget plugin that gives you an unmistakable, high-contrast indicator in the menu bar whenever one or more incoming SSH sessions are active on your machine.

![Omasshd bar pill and session manager popup](preview.png)

- **Unmistakable on any bar** — solid theme-urgent capsule pill (`● 󰢩 SSH`, `● 󰢩 192.0.2.10`, count, or icon-only) with automatic luminance-matched ink and contrasting border so it stays crisp on transparent, glassy, and opaque bars over light or dark wallpapers
- **Zero clutter when idle** — hides completely by default when nobody is connected (configurable via `hideWhenIdle`)
- **Pure Bash probe, zero Python, no root** — reads `systemd-logind` (`loginctl`), established/listening `sshd` sockets (`ss`), and targeted `sshd`/`sftp-server` processes (`ps`/`pgrep`) without elevated privileges or external dependencies
- **Catches every session type** — interactive shells (`pts/X`), non-TTY sessions, SFTP sessions, Tailscale SSH, custom `Port` / `ListenAddress` configs, and port-forward-only tunnels (`ssh -N`)
- **Inspect, copy, and close sessions** — scrollable `PopupCard` showing each session's user, peer IP, kind, local port, connection duration, and `sshd` listening status; click a session card to copy `user@peer` via `wl-copy`, or use the two-step **Close → Confirm?** button to disconnect an active session straight from the popup
- **Multi-monitor safe** — shared singleton store with leader election runs a single probe loop across all monitors and fires at most one desktop notification per connect/disconnect transition
- **Theme, motion, and i18n native** — follows Omarchy's active theme live, respects `omarchy toggle animations`, supports horizontal and vertical bars, and ships `i18n/en.json`
- **Shell IPC** — trigger an instant refresh or toggle the popup via `omarchy-shell omasshd <refresh|open|close|toggle>`

## Requirements

- Omarchy with `omarchy-shell`
- Standard system utilities already present on Arch/Omarchy: `bash`, `loginctl`, `ss`, `ps`, `pgrep`, and a Nerd Font (`md-console_network` glyph)
- For direct session close: util-linux 2.41+ (`getino`, `kill PID:inode`) and Linux 6.9+ (both standard on current Omarchy); without them Close falls back to `loginctl terminate-session`
- Optional: `wl-copy` (for click-to-copy in the popup) and `omarchy-notification-send` (for connect/disconnect desktop notifications)

No Python, Node.js, or elevated privileges are required at runtime.

## Install

```bash
omarchy plugin add https://github.com/lewapf/omarchy-omasshd.git --enable
```

The widget lands in `centerEnd` by default. Move it to any bar section with:

```bash
omarchy bar move io.github.lewapf.omasshd --section left --after omarchy.indicators
```

## Update

```bash
omarchy plugin update io.github.lewapf.omasshd
```

## Remove

```bash
omarchy plugin disable io.github.lewapf.omasshd
omarchy plugin remove io.github.lewapf.omasshd
```

## Configuration

Configure from the Omarchy bar settings or with `omarchy bar set io.github.lewapf.omasshd <key> <value> --json`:

| Option | Type | Default | Description |
| --- | --- | --- | --- |
| `hideWhenIdle` | bool | `true` | Hide the bar widget completely when no incoming SSH session is active |
| `inlineMode` | enum | `"label"` | Inline text inside the active badge: `"label"` (`SSH` / `SSH 2`), `"peer"` (`192.0.2.10`), `"count"` (`1`), or `"icon"` (icon only) |
| `notifyOnChange` | bool | `true` | Send a desktop notification when a new session connects or all sessions end |
| `pulseIndicator` | bool | `true` | Gently pulse the live dot while active (respects `omarchy toggle animations`) |
| `pollIntervalSec` | integer | `3` | Background probe interval in seconds (`1`–`30`) |

## Controls & IPC

- **Left-click** — toggle the session details popup (`Esc` or clicking outside dismisses it)
- **Right-click** — force an immediate refresh
- **Click a session card** — copy `user@peer` (or peer IP) to the clipboard
- **Close → Confirm?** — disconnect an active incoming SSH session (sends `SIGTERM` to your own `sshd-session` worker race-free via util-linux `kill PID:pidfs-inode`, only while that exact process is still inside the session's logind scope, with no root required; otherwise falls back to `loginctl terminate-session`)
- **IPC commands:**
  ```bash
  omarchy-shell omasshd refresh
  omarchy-shell omasshd toggle
  omarchy-shell omasshd open
  omarchy-shell omasshd close
  ```

## Privacy & Security

- Runs entirely locally with the user's normal permissions. No sudo or pkexec is required, no SSH keys are read, and no network requests are made.
- Every `Text` element uses `Text.PlainText`, dynamic strings passed to shared tooltip and notification sinks are sanitized against markup injection in `Model.js`, all external commands run via argv arrays (no shell string interpolation), and session output is strictly bounded.

## Development & Tests

```bash
omarchy plugin validate .
bash test/probe.test.sh
node test/model.test.mjs
node test/store.test.mjs
omarchy agent look plugin .
```

## License

MIT — see [LICENSE](LICENSE).
