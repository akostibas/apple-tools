# open_uri — Open URIs

Open a URI in whatever app macOS has registered as its default handler — a
web `https://` URL, a `mailto:`, a `tel:`, or an app deep link
(e.g. `shortcuts://run-shortcut?name=…`).

**Access:** action
**Permissions:** none (no TCC prompt). Every open is gated by the host's
confirmer, and a denial returns an error without opening anything. A host that
shows the dialog (Shannon's Mac app) needs a click on Allow: Return does nothing
and Escape denies. The CLI doesn't ask.

## Actions

- **open** — open the single required `uri`. The string is parsed with
  `URL(string:)` (empty or unparseable URIs are rejected), the user is asked to
  confirm, then it's passed to `NSWorkspace.shared.open(url)` for the OS to
  route to the default handler. Returns `{"ok": true, "uri": …}` on success.

Run `apple-tools open_uri --help` for the exact parameters.

## Examples

```bash
apple-tools open_uri --uri "https://example.com"
apple-tools open_uri --uri "mailto:user@example.com"
apple-tools open_uri --uri "tel:+15551234567"
```

## Shortcomings

- **No control over which app handles the URI.** The tool calls
  `NSWorkspace.shared.open(url)`, which routes to whatever macOS has registered
  as the default handler for that scheme — you can't target a specific browser,
  mail client, or app.
- **Fire-and-forget: success only means "handed off".** A successful result
  reflects `NSWorkspace.shared.open` returning `true` (the OS accepted the URL),
  not that the target app actually loaded the page, composed the mail, or placed
  the call — there's no confirmation of the end state.
- **Every open is confirmation-gated.** `host.confirmer.confirm(…)` prompts the
  user before opening; if they decline, the call returns
  `"User denied the request to open: …"`. This makes it unsuitable for silent /
  unattended automation.
- **Files, network drives and `shannon:` links are refused**, without asking:
  `file:`, `smb:`, `afp:`, `nfs:`, `ftp:` and similar. Opening one can run a
  program, hand over a login, or change how Shannon is set up. Every other scheme
  macOS can handle is accepted, but the string must have a scheme and parse via
  `URL(string:)`; otherwise it fails with `invalid URI…`.
- **Opens exactly one URI, no batching or options.** The only parameter is
  `uri`; there's no way to open multiple links at once or to pass activation
  options (e.g. open in background, hide the window).

## Testing gaps

What `make test` can't prove for this tool (see [Tests/README.md](../../Tests/README.md)).

- **Attended only.** Opening a URI puts something in front of the user, so its test runs only with `make test-attended`. It opens System Settings; web and `mailto:` links are not exercised.
