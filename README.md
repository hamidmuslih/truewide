<h1 align="center">TrueWide</h1>

<p align="center">
  <b>Your ultrawide monitor at its true resolution on a Mac.</b><br>
  A free, open-source menu bar app for Apple Silicon.
</p>

<p align="center">
  <img alt="macOS 13+" src="https://img.shields.io/badge/macOS-13%2B-black">
  <img alt="Apple Silicon" src="https://img.shields.io/badge/Apple%20Silicon-M1%20to%20M4-blue">
  <img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-green">
</p>

<p align="center">
  <img alt="The TrueWide menu with the fix active" src="docs/menu-fixed.png" width="382">
</p>

---

Some 49" super-ultrawide monitors (5120×1440) tell macOS they are a **TV**. macOS then offers stretched TV resolutions, hides the native one, and text looks blocky. A new cable doesn't help.

TrueWide corrects what the monitor reports, so macOS treats it as a monitor.

| | Without TrueWide | With TrueWide |
|---|---|---|
| macOS sees | A television | A monitor |
| Default resolution | 3840×2160, stretched | **5120×1440, native** |
| 5120×1440 | Only as a double-size HiDPI mode | 1:1, full workspace |
| Refresh rate | Up to 120 Hz | **Up to 165 Hz** |

Tested on a Tiansu TS3449-U5LW with a MacBook Pro (M4 Pro, macOS 26).

## Features

- **One-switch fix.** TrueWide detects a monitor that reports TV formats or the wrong shape, builds a corrected EDID and applies it. No Terminal needed.
- **Stays fixed.** The fix is re-applied after login, wake and cable reconnects.
- **Hidden resolutions.** Pick any resolution and refresh rate, including the ones System Settings doesn't list.
- **Split Screen (experimental).** Turn one monitor into two or three separate displays, each with its own menu bar, Spaces and full-screen mode.
- **Share one screen in a call.** Share a single part of the monitor in Google Meet, Zoom or Teams.
- **Safe to undo.** Nothing is written to the monitor. Switch the fix off, unplug the cable or restart, and the monitor is back to its original state.

## Install

TrueWide needs an Apple Silicon Mac running macOS 13 or later.

### Download (easiest)

1. Download `TrueWide-0.0.1-beta.zip` from the [latest release](https://github.com/hamidmuslih/truewide/releases).
2. Unzip it and drag **TrueWide** into your **Applications** folder.
3. Open it. Its icon, a rectangle with three columns, appears in the menu bar.

The download is not notarized by Apple, so macOS blocks it the first time. To allow it, either run:

```bash
xattr -dr com.apple.quarantine /Applications/TrueWide.app
```

or try to open the app once, then go to **System Settings → Privacy & Security** and click **Open Anyway**.

### Build from source

You need the Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/hamidmuslih/truewide.git
cd truewide
make install-app
```

This builds TrueWide and copies it to `/Applications`. A copy you build yourself opens without the Gatekeeper step.

## Use

1. Click the TrueWide icon in the menu bar.
2. Switch on **Fix This Display**. The screen flickers once.
3. Choose your **Resolution** and **Refresh Rate**.
4. Switch on **Open at Login** to keep the fix after restarts.

The header shows the monitor's state: **Fix active**, **Needs fix** or **No fix needed**.

| Before: macOS treats the monitor as a TV | After: the fix is active |
|---|---|
| <img alt="Menu showing Needs fix, with a stretched 1920×1080 mode" src="docs/menu-needs-fix.png" width="312"> | <img alt="Menu showing Fix active at 5120×1440 and 165 Hz" src="docs/menu-fixed.png" width="312"> |

The **Resolution** menu lists every mode the monitor supports, including HiDPI ones. Modes with a different shape are grouped under **Other**.

<p align="center">
  <img alt="Resolution menu listing 5120×1440 and scaled modes" src="docs/resolutions.png" width="520">
</p>

## Split Screen (experimental)

Split Screen divides the monitor into virtual displays shown side by side. macOS treats each one as a real display.

<p align="center">
  <img alt="A 49-inch monitor split into three screens, each with its own menu bar" src="docs/split-three-screens.jpg" width="100%">
  <br>
  <em>A 49" monitor (5120×1440) split into three screens. Each one has its own menu bar.</em>
</p>

Pick a layout from the menu:

<p align="center">
  <img alt="Split Screen menu with seven layouts" src="docs/split-layouts.png" width="330">
</p>

| Layout | Screens on a 5120-wide panel |
|---|---|
| 2 Screens: Equal | 2560 + 2560 |
| 2 Screens: Wide Left | 3440 + 1680 |
| 2 Screens: Wide Right | 1680 + 3440 |
| 3 Screens: Equal | 1706 + 1708 + 1706 |
| 3 Screens: Wide Middle | 1280 + 2560 + 1280 |
| 3 Screens: Narrow Left | 1280 + 1920 + 1920 |
| 3 Screens: Narrow Right | 1920 + 1920 + 1280 |

Good to know:

- It needs the **Screen Recording** permission, because TrueWide shows each virtual display by capturing it. Nothing is recorded or sent anywhere.
- You see a live copy, so it lags a frame or two and runs at up to 120 fps. Protected video shows as black.
- When the split turns off, windows on the virtual displays move to the main display.
- The split turns itself off before sleep, and whenever the monitor is unplugged or reconfigured.

### Sharing one screen in a video call

1. Choose a screen under **Split Screen → Default Screen to Share**.
2. In your call, choose to share your **entire screen**.
3. The macOS picker covers the monitor, so the split looks like one empty screen. That is expected.
4. TrueWide puts the pointer on your chosen screen's Share button. **Click once**, without moving the mouse.

### Shortcuts

| Shortcut | Action |
|---|---|
| `Control-Option-Command-U` | Turn the split off |
| `Control-Option-Command-1` / `2` / `3` | While the share picker is open: aim at the left, middle or right screen |

## How it works

1. **Reads the EDID**, the data block a monitor uses to describe itself.
2. **Patches a copy.** It removes the 4K TV video formats (CTA VICs such as 97, 117 and 118) that make macOS label the display a television. It also corrects the physical size when the monitor reports a 16:9 shape for a 32:9 panel, which is what makes macOS choose the wrong native resolution. The DisplayID block holding the 5120-wide timings is left untouched.
3. **Applies it at runtime** to the Mac's display controller, using the private IOKit call `IOAVServiceSetVirtualEDIDMode`.

A fix is tied to the exact EDID it was made from. Other inputs and picture-by-picture modes of the same monitor report a different EDID, so they are left alone.

Plist overrides in `/Library/Displays/.../Overrides` are ignored on Apple Silicon, which is why TrueWide works at runtime.

## Command-line tool

The same fix is available without the app, as a CLI plus a LaunchAgent. Don't run both at once.

```bash
make install EDID=profiles/tiansu-ts3449-u5lw/patched.bin
```

For another monitor:

```bash
make
./build/edidfix list                         # find your monitor's vendor:product
./build/edidfix dump my-original.bin 4cf4:0049
python3 tools/patch_edid.py my-original.bin --info
python3 tools/patch_edid.py my-original.bin my-patched.bin --remove-tv-vics --size-mm 1198 337
./build/edidfix apply my-patched.bin         # test it; unplug the cable to undo
make install EDID=my-patched.bin             # keep it applied
```

Set `--size-mm` to your panel's real width and height. For a 49" 32:9 panel that's about 1198×337 mm.

| Command | What it does |
|---|---|
| `edidfix list` | List external displays with vendor:product IDs |
| `edidfix dump <out.bin> [vendor:product]` | Save a display's current EDID |
| `edidfix apply <edid.bin>` | Apply the EDID to matching displays |
| `edidfix reset <edid.bin>` | Clear the override on matching displays |
| `edidfix watch <edid.bin>` | Keep it applied (used by the LaunchAgent) |

The CLI matches displays by vendor and product ID only, so turn it off before using picture-by-picture.

## Tested monitors

| Monitor | Panel | Connection | Result |
|---|---|---|---|
| Tiansu TS3449-U5LW | 49", 5120×1440, 165 Hz | DisplayPort (USB-C) | Native 5120×1440 at 165 Hz |

If TrueWide works on your monitor, please open a pull request adding it to this table, with its EDID under `profiles/`.

## Limitations

- **Private APIs.** TrueWide uses undocumented Apple interfaces for the EDID override and for virtual displays. A macOS update could break it.
- **HiDPI width limit.** M4 Macs limit HiDPI modes to a backing width of about 6720 pixels, so "3840×1080 HiDPI" isn't possible. Native 5120×1440 at 1:1 is fine.
- **Flicker.** The screen flickers briefly each time the fix is applied.
- **Signing.** A self-built app is ad-hoc signed. It opens without a Gatekeeper prompt on the Mac that built it. The build pins the app's code-signing requirement to its bundle identifier, so privacy permissions survive rebuilds.
- **Use at your own risk.** It has been tested on one monitor so far.

## Uninstall

- **App:** switch off **Fix This Display**, quit TrueWide and delete `/Applications/TrueWide.app`.
- **CLI:** run `make uninstall`. This removes the LaunchAgent and clears the override.

## License

[MIT](LICENSE)
