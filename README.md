# Zugriff

A fast, native command palette for macOS. *Zugriff* is German for *access*.

Press the hot key, and the palette is on screen in about 10 ms, centred on the
display under the pointer. Type a few letters and press Return to open an app,
calculate a task or insert an emoji. The app you were working in keeps its
focus, and nothing leaves your Mac.

Zugriff is a single 1.8 MB binary written in Zig 0.17 on AppKit, without other
dependencies. It runs as a background agent without a Dock icon and speaks
English and German.

<table>
  <tr>
    <td><img src="docs/images/apps.png" alt="App search" width="400"></td>
    <td><img src="docs/images/calculator.png" alt="Calculator with a pasted task" width="400"></td>
  </tr>
  <tr>
    <td><img src="docs/images/sheet.png" alt="Pasted lines added up" width="400"></td>
    <td><img src="docs/images/emoji.png" alt="Emoji picker" width="400"></td>
  </tr>
</table>

<sub>Rendered offscreen with `zig build shots`. On screen the panel is
translucent, with the desktop blurred behind it.</sub>

## At a glance

| | |
| --- | --- |
| Opening after the hot key | 5–10 ms (default), about 80 ms with `--unload-mode process` |
| Memory | 18–19 MB idle, 23 MB while open; 8–10 MB idle with `--unload-mode process` |
| Start | ready for the hot key about 105 ms after launch |
| Binary | 1.8 MB, nothing to install besides it |
| Languages | English and German, following macOS |
| Network | none: no account, no telemetry |

Details and the measuring method are in [Performance](#performance).

## Features

### Launch apps

- Fuzzy search over the apps in `/Applications`, `~/Applications`,
  `/System/Applications` and the Finder, including apps in subfolders.
- Every word narrows the list: `chrome goog` finds Google Chrome. Parts of the
  bundle identifier match too, ranked below the name.
- `↵` opens the app, `⌘↵` shows it in the Finder.
- Real app icons, rendered once and cached as PNG files.
- The palette is there before the app list: the scan runs in the background,
  you can type at once, and the hits follow your query when the list arrives.

### Open files and addresses

- A path that starts with `/` or `~/` opens the file or folder.
- Paths also count as tools copy them: escaped for the shell
  (`/Users/me/Library/Application\ Support/…`), in single or double quotes, or as a
  `file://` URL (`file:///Users/me/Application%20Support/…`). The row shows the path itself;
  text that exists as typed wins, since a file name may contain a backslash.
- An `http://` or `https://` address opens in the default browser.

### Calculate

Type or paste a task. Zugriff reads English and German notation, the
operator signs that come out of Word, PDFs and web pages, and words such as
`times`, `divided by`, `of`, `mal`, `zzgl.` and `von`.

| Task | Result |
| --- | --- |
| `(1,299 + 89.90) × 3` | 4,166.70 |
| `80 + 19%` | 95.2 (as on a pocket calculator) |
| `19% of 80` | 15.2 |
| `Net $1,299.00 plus 19% sales tax` | $1,545.81, and the other readings $246.81 (the 19% alone) and ≈ $1,091.60 (19% already included) |
| `2.4 GB in MB` | 2,400 MB, also in MiB and GiB |
| `100 km/h in m/s` | ≈ 27.78 m/s |
| `2 weeks in days` | 14 days |
| `20 °C in °F` | 68 °F |
| `0.1 + 0.2` | 0.3 (exact) |
| `tan 45` | 1 (exact) |

The results follow the notation of your region: with a decimal comma,
`Netto 1.299,00 € zzgl. 19 % MwSt.` gives 1.545,81 €. A number that reads
both ways, such as `1,250` or `1.250`, is read the way of your region, and the
other reading is offered below it.

- Units: length, area, volume, mass, time, speed, temperature, angle and data
  (decimal and binary). Convert with `in`.
- Functions and constants: `wurzel`/`sqrt`, `sin`, `cos`, `tan`, `ln`, `log`,
  `abs`, `runden`/`round`, `pi`, `e`.
- Exact fractions instead of binary floating point; a float only where a
  function or a constant has no exact value (`wurzel 2`, `pi`). Rounded results
  are marked with `≈`.
- Paste several lines, and Zugriff calculates each line and shows the sum,
  the mean, the largest and the smallest value.
- `=` alone lists the calculations of the current session.
- `↵` copies the result, `⌥↵` only the number with a decimal point, `⇧↵` the
  task with its result.
- There are no currency conversions, because Zugriff never goes online.

### Insert emoji

- All 1,906 emoji of Unicode 16, compiled into the binary.
- Search in English or German by name, keyword or shortcode: `heart`,
  `thumbsup`, `herz`. Names in the palette's language rank first, and the
  footer names the emoji in it. Umlauts are optional.
- Open the picker with `⌃⌘Space`, with `:` at the start of a query, or through
  the *Emoji* row.
- `↵` inserts the emoji into the app in front, `⌘↵` copies it, `⌘1`–`⌘9`
  insert one of the recently used emoji. `⇥` opens the skin tones.
- With the mouse, a click inserts; a right-click or a long press opens the
  skin tones.
- Without a query the grid starts with the recently used emoji; in a search
  they win ties. The chosen skin tone is remembered.
- Inserting borrows the clipboard: Zugriff marks the emoji as transient, so
  clipboard managers skip it, and puts back what was there before.
- Inserting needs the Accessibility permission. Without it, or while a password
  field is active, `↵` copies the emoji instead.

### Help

- `?` lists everything the palette understands, each with an example. `↵` puts
  the example into the search field, so you see at once what it does.
- `help` and `hilfe` find the help row too.

### English and German

- The texts and the emoji names follow the first language in System Settings
  → General → Language & Region: German for German, English for every other
  language.
- The calculator's numbers follow the region: a decimal point means English
  notation (`1,299.50`), a decimal comma German notation (`1.299,50`). With
  English as the language and Germany as the region, the palette speaks English
  and writes `1.299,50`.
- `--language en` or `--language de` sets both, for `zugriff run` and for
  every other command.

### Stays out of the way

- A non-activating panel: the app in front stays active, and its text field
  gets the keyboard back when the palette closes.
- The palette closes with `esc`, with the hot key again, or when you click
  somewhere else.
- It appears on every Space and over full-screen apps.
- No Dock icon, no menu bar item.
- A lean start: Zugriff does not load WebKit, and it keeps AppKit from
  connecting the palette to Apple Intelligence (App Intents, Writing Tools).
  That leaves about 500 system libraries unloaded on macOS 27. Text input,
  accents and input methods work as usual.

### Control from the command line

- `zugriff show`, `hide`, `toggle`, `emoji`, `quit` and `status` control the
  running palette over a Unix socket. A second launch controls the running
  instance instead of starting a duplicate.
- `zugriff apps`, `emojis`, `calc` and `icons` work without the UI.

### Use less memory when idle

By default the palette stays loaded, so the hot key shows it within one or two
frames. `--unload-after <seconds>` frees memory after that much idle time, in
one of two ways (`--unload-mode`):

- `window` (default): the hidden window is closed and made again on the next
  hot key. The query, the last calculation and the emoji history stay. This
  saves next to nothing: a hidden palette takes 19 MB either way.
- `process`: a small daemon keeps only the hot keys and the socket, and starts
  the palette as a separate process that ends itself after the idle time.
  Keys you type while that process starts are caught and handed over: text,
  and `↵`, `esc`, `⇥`, `↑` and `↓` in the order you pressed them. So you can
  press the hot key, type `saf` and Return before the palette is on screen,
  and Safari opens.
  Known issue: when the palette closes in this mode, the app in front often gets
  the keyboard back only after you click into it.

```sh
zugriff run --unload-after 60
zugriff run --unload-after 60 --unload-mode process
```

On a Mac that is often busy, do not use `process`. It must start a new process
at the hot key, and that takes longer when the CPU and the disk have other work.
Also start the agent with `ProcessType` set to `Interactive` (see
[Start at login](#start-at-login)).

## Performance

Measured in December 2026 with the changes after Zugriff 0.3.0 (ReleaseSafe) on
a MacBook Pro with M2 Max, macOS 27.2.1 and the built-in display at 120 Hz,
with 165 apps installed. Every value is the median of 10 to 30 runs unless it
says otherwise.

**Opening:** the time from the show command (the hot key or `zugriff show`)
until the first frame with the text cursor reaches the window server. The
display shows it at its next refresh, at most one frame (8 ms) later.

| Mode | First opening | Later openings |
| --- | --- | --- |
| Default (stays loaded) | 8 ms | 5 ms |
| `--unload-mode window` | 8 ms | 14 ms after an unload |
| `--unload-mode process` | 80 ms (the palette process starts) | 84 ms after the idle time |

The emoji picker takes 9 ms the first time and 5 ms after that. When you go back
and forth between the apps and the emoji, each opening takes 7 ms.

**Memory:** `phys_footprint` as reported by `footprint`, the value that
Activity Monitor shows as *Memory*.

| Mode | Idle, not opened yet | Open | Idle after use |
| --- | --- | --- | --- |
| Default | 18 MB | 23 MB | 19 MB |
| `--unload-mode window` | as default | 23 MB | 19 MB after an unload |
| `--unload-mode process` | 8 MB (daemon) | 10 MB daemon + 21 MB palette | 10 MB (daemon) |

The emoji picker takes no more than the app list. About two seconds after the
palette closes, macOS stops counting the 4 MB of its pictures: it may take that
memory back, and the palette draws them again if it did.

An open palette holds AppKit, the panel and what the views draw into. The
`process` mode frees all of it and pays for that with the start of a new
process at the next hot key.

**CPU:** about 20 ms for opening and closing the palette once, and nothing
measurable while it is open and waits for a key (median of 5 runs).

**Under load:** the main thread, which takes the hot key and draws the
palette, runs at the quality of service for user interaction, as the main
thread of an app does. A launch agent would otherwise get the default level,
the same as a compiler. Measured with Zugriff 0.3.0, before the palette was
drawn with AppKit views, and 24 busy loops at the default level on the 12
cores, from the show command until the panel has the keyboard (median of 32):

| Show | Default level | User interaction |
| --- | --- | --- |
| Window made again (`--unload-mode window`) | 25 ms | 15 ms |
| Window loaded | 4.3 ms | 2.1 ms |

Without load the two levels do not differ: 42 ms and 9–10 ms. That is longer
than under load, probably because idle cores run at a lower clock.

**Start:** the panel and the hot keys come first; the app scan, the icons and
the emoji preferences load in the background after that. The palette is ready
for the hot key about 105 ms after launch. The first start of a newly copied
binary takes 100 to 150 ms longer. After the first app list, the hidden palette
draws itself once and gets the first emoji ready, so the first opening does not
wait for them.

**Size:** 1.8 MB for the ReleaseSafe binary (arm64), including the emoji table
with German and English names and every text in both languages.

## Install

Zugriff is developed and tested on macOS 27 on Apple Silicon. You need
Zig 0.17.1; [mise](https://mise.jdx.dev) installs it from `mise.toml`.

```sh
mise install
mise x -- zig build -Doptimize=ReleaseSafe
./zig-out/bin/zugriff
```

`zugriff` without arguments uses `⌘Space` for the palette and `⌃⌘Space` for
the emoji picker. `⌘Space` belongs to Spotlight by default: turn it off in
System Settings → Keyboard → Keyboard Shortcuts → Spotlight, or choose another
hot key:

```sh
./zig-out/bin/zugriff run --hotkey alt+space --emoji-hotkey none
```

If macOS refuses a hot key because another app has it, Zugriff writes that to
its log and runs without it.

### Start at login

Copy the binary to a fixed place:

```sh
install -d ~/.local/share/zugriff/bin
install -m 0755 zig-out/bin/zugriff ~/.local/share/zugriff/bin/zugriff
```

Save this as `~/Library/LaunchAgents/local.zugriff.plist`, with your user name
in the path:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>local.zugriff</string>
  <key>ProgramArguments</key>
  <array>
    <string>/Users/YOU/.local/share/zugriff/bin/zugriff</string>
    <string>run</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <!-- Without it launchd throttles the CPU and I/O of the agent. -->
  <key>ProcessType</key>
  <string>Interactive</string>
  <!-- Restart after a crash, stay stopped after `zugriff quit`. -->
  <key>KeepAlive</key>
  <dict>
    <key>SuccessfulExit</key>
    <false/>
  </dict>
  <key>StandardErrorPath</key>
  <string>/Users/YOU/Library/Logs/zugriff.log</string>
</dict>
</plist>
```

```sh
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.zugriff.plist
```

If you do not set `ProcessType`, launchd applies light resource limits to the
agent and throttles its CPU and I/O. When the Mac is busy, the palette then
opens later. `Interactive` gives it the limits of an app, which means none.
`launchctl print gui/$(id -u)/local.zugriff` shows `spawn type = interactive`
when the setting is active.

After an update, copy the new binary and restart the agent with
`launchctl kickstart -k gui/$(id -u)/local.zugriff`. `make install` does both
from a clean tree and signs the binary first. Without settings it signs ad hoc
and restarts `local.zugriff`; put your own `SIGN_IDENTITY`, `SIGN_ID`,
`LAUNCH_AGENT` or `INSTALL_BIN` into `local.mk`, which Git ignores:

```make
SIGN_IDENTITY = Apple Development: Your Name (TEAMID1234)
SIGN_ID = local.zugriff
```

### Accessibility permission

Inserting emoji needs the permission in System Settings → Privacy & Security →
Accessibility. `zugriff status` shows whether the running palette has it.
macOS ties the permission to the code signature: a binary signed with your own
certificate keeps it across updates, a locally built binary without one needs
it again after every build.

## Command line

The commands answer in the palette's language. Every command takes
`--language de|en`.

```text
zugriff                        Start the palette (⌘Space, ⌃⌘Space)
zugriff run [--hotkey <spec>] [--emoji-hotkey <spec|none>]
            [--unload-after <s|never>] [--unload-mode window|process]
                               Start with your own hot keys, optionally unloading
zugriff show                   Show the running palette
zugriff hide                   Hide it
zugriff toggle                 Show or hide it
zugriff emoji                  Show the emoji picker
zugriff quit                   Quit the running palette
zugriff status                 Version and insert permission of the running palette
zugriff apps [query]           Search the installed apps (no UI)
zugriff emojis [query]         Search emoji as the palette does (no UI)
zugriff icons                  Render the app icons into the cache (no UI)
zugriff calc <task>            Calculate a task as the palette does (no UI)
zugriff --version              Version
```

Hot keys are written like `cmd+space`, `ctrl+cmd+space`, `alt+space`,
`ctrl+shift+space` or `cmd+k`.

## Files

| Path | Content |
| --- | --- |
| `~/Library/Application Support/zugriff/control.sock` | the control socket |
| `~/Library/Application Support/zugriff/emoji.txt` | skin tone and recently used emoji |
| `~/Library/Application Support/zugriff/help-seen` | marker: the help was opened once |
| `~/Library/Caches/zugriff/icons` | app icons as PNG |

## Development

```sh
make hooks-install            # once per clone: the changeset pre-commit hook
make verify                   # changesets, build, zig fmt, tests (Debug, ReleaseSafe), ziglint
mise x -- zig build shots     # the palette's states as PNG in zig-out/shots/de and /en, offscreen
```

The tests drive and draw the palette offscreen (`src/ui/appkit/offscreen.zig`).
Nothing comes on screen, and they register no hot key and touch neither the
clipboard nor the icon cache.
The real agent takes the global hot keys and can post `⌘V` to other apps, so
try changes with their own `HOME` or on a separate test Mac.

The pictures in `docs/images` come from `zig build shots` (`en`).

The emoji table (`src/core/emoji_data.zig` with its texts in
`src/core/emoji_strings.txt`) is generated by `scripts/emoji_data.py` from
pinned Unicode, CLDR and gemoji sources; do not edit it by hand.

Every commit carries a changeset; the flow and releases are in
[CONTRIBUTING.md](CONTRIBUTING.md).

### Layout

```text
src/core/        Search, catalog, emoji table and calculator, without platform code
src/mac/         App discovery, icons, launching, hot keys, panel, inserting (AppKit/Carbon);
                 objc.zig is the bridge to Objective-C
src/ui/          Palette, calculator, emoji picker and help without a toolkit, theme;
                 texts.zig holds every text of the palette in German and English
src/ui/appkit/   The views that draw them and take keys and clicks; offscreen.zig drives them
                 for the tests and the pictures
src/agent.zig    Resident agent: window and hot keys first, content in the background
src/daemon.zig   Daemon for --unload-mode process: hot keys and socket, starts the UI process
src/control.zig  Unix socket for show, hide, toggle, emoji, status and quit
src/main.zig     Command line; messages.zig holds its texts in German and English
src/shots.zig    Offscreen pictures for `zig build shots`
```

## Background

Zugriff started as a Rust app on GPUI. This Zig version replaced it in
November 2026 and reads the same emoji history. `PRODUCT.md` describes what
the palette is for and what it leaves out. Where this version differs from the
Rust version:

- Calculator: its own evaluator with exact fractions replaces fend-core. The
  Rust version's calculator tests pass unchanged; where fend was approximate,
  the result here is exact (`log 1000` is `3`, not `≈ 3`).
- Interface: AppKit views (`src/ui/appkit/`) instead of GPUI's.
- Emoji with the mouse: right-click and long press open the skin tones.
- Languages: English and German; the Rust version speaks German only.
- Size: 1.8 MB instead of about 12 MB.
- Apple Intelligence: `src/mac/intelligence.zig` replaces seven private AppKit
  methods with empty ones before the start, and only when their signature is
  the expected one.

## License

Zugriff is licensed under the [MIT license](LICENSE). The licenses of the code
and data it includes are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)
and `licenses/`.
