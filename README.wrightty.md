# ghostty-wrightty

A fork of [Ghostty](https://ghostty.org) with native [Wrightty](https://github.com/wrightty) protocol support built in.

## Goal

Add a first-class Wrightty WebSocket JSON-RPC 2.0 server directly into the Ghostty process so that automation clients can:

- Enumerate and inspect Ghostty surfaces (windows / splits / tabs)
- Capture screen text without relying on OS-level screenshot APIs
- Inject text and key events at the PTY level (not via X11/Wayland input simulation)
- Subscribe to real-time output events

This removes the limitations of the external `wrightty-bridge-ghostty` (no screen-text capture, input injection requires `xdotool`).

## Architecture

```
Ghostty process
  └─ apprt::Action::WrighttyServer (new)
       └─ tokio WebSocket listener (ws://127.0.0.1:9481)
            └─ JSON-RPC 2.0 over WebSocket
                 ├─ Session.*   → ghostty Surface
                 ├─ Input.*     → Surface.write() / key injection
                 ├─ Screen.*    → Surface.screen() vt100 grid dump
                 └─ Terminal.*  → Surface.resize()
```

## Status

| Feature | Status |
|---------|--------|
| Session.list / getInfo | Planned |
| Session.create / destroy | Planned |
| Input.sendText | Planned |
| Input.sendKeys | Planned |
| Screen.getText | Planned |
| Terminal.getSize / resize | Planned |
| Screen.screenshot (PNG) | Future |
| Events (output streaming) | Future |

## Development Setup

This fork tracks the upstream Ghostty `main` branch. Wrightty-specific changes live on the `wrightty` branch.

```bash
git clone https://github.com/wrightty/ghostty ghostty-wrightty
cd ghostty-wrightty
git checkout wrightty
zig build
```

The Wrightty server is enabled by default and listens on `127.0.0.1:9481`.
Override with the `wrightty_port` config key:

```ini
# ghostty config
wrightty_port = 9481
wrightty_host = 127.0.0.1
```

## Using with Wrightty

Once Ghostty is running with native Wrightty support, point any Wrightty client at it directly — no bridge process needed:

```python
from wrightty import Terminal

async with Terminal("ws://127.0.0.1:9481") as term:
    await term.send_text("echo hello\n")
    output = await term.wait_for_output()
    print(output)
```

## Upstream

This fork is based on [ghostty-org/ghostty](https://github.com/ghostty-org/ghostty).
Patches that are not Wrightty-specific will be submitted upstream when appropriate.
