# TrueWide

Get the real native resolution on super-ultrawide monitors that macOS mistakes for a TV, on Apple Silicon Macs. No third-party app needed.

## The problem

Some budget 49" 32:9 monitors (5120×1440) send an EDID that confuses macOS:

- **4K TV video formats** (CTA VICs such as 97, 117, 118) make macOS label the display a **Television**. System Settings then only offers stretched 16:9 TV resolutions like 3840×2160.
- **A 16:9 physical size** (for example 108×61 cm instead of about 120×34 cm) makes macOS pick 2560×1440 as native. The real 5120×1440 only appears as a double-size HiDPI mode (it looks like 2560×720).

A different cable doesn't help: both HDMI and DisplayPort showed the same behaviour on the monitor this was built for.

## What it does

1. `tools/patch_edid.py` makes a corrected copy of the monitor's EDID. It removes the TV formats and sets the true physical size. The DisplayID block that holds the 5120-wide timings is left untouched.
2. `edidfix` sends the corrected EDID to the Mac's display controller at runtime, using the same private IOKit calls as [force-edid](https://gist.github.com/danii1/99fa5f849a4d42807418259abfbf03d5) and [mac-edid-override](https://github.com/kdotc2/mac-edid-override).
3. A LaunchAgent runs `edidfix watch`, which re-applies the override after login, wake and cable reconnects.

Nothing is written to the monitor. Unplugging the cable, restarting, or running `edidfix reset` brings back the original EDID.

**Result on a Tiansu TS3449-U5LW with a MacBook Pro M4 Pro (macOS 26):** native 5120×1440 at 1:1, up to 165 Hz, no "Television" label, and 3840×1080 up to 165 Hz.

## Requirements

- An Apple Silicon Mac (M1 to M4). Plist overrides in `/Library/Displays/.../Overrides` are ignored on Apple Silicon, which is why this works at runtime instead.
- Xcode Command Line Tools (`xcode-select --install`) for `clang`.
- Python 3 for the patch script.

## The app (recommended)

```bash
git clone <this repo> && cd truewide
make install-app
```

This builds **TrueWide**, a menu bar app, and copies it to `/Applications`. Click its icon (three columns) in the menu bar:

- **Fix This Display** detects a monitor that reports TV formats or the wrong shape, builds the corrected EDID itself and applies it. No Python or Terminal needed.
- **Resolution** and **Refresh Rate** list the modes System Settings hides.
- **Open at Login** keeps the fix applied after restarts. The app also re-applies it after wake and reconnects.

### Split Screen (experimental)

**Split Screen** turns one monitor into 2 or 3 virtual displays shown side by side on it. Each one is a real display to macOS, with its own menu bar, Spaces and full-screen mode, and each can be shared on its own in a video call.

- Layouts: two screens (equal, or one wide and one narrow) and three screens (equal, wide middle, narrow left, narrow right). On a 5120-wide panel, Wide Middle is 1280 + 2560 + 1280.
- It needs the **Screen Recording** permission, because the app shows each virtual display by capturing it.
- What you see is a live copy, so it lags a frame or two and runs at up to 120 fps. Protected video shows as black.
- To share one screen in a video call, set **Default Screen to Share** in the Split Screen menu. When you choose to share your entire screen, the macOS picker covers the panes; TrueWide puts the pointer on that screen's Share button, and you click once. **Control-Option-Command-1/2/3** does the same for a specific screen.
- Turn it off from the menu or with **Control-Option-Command-U**. Quitting the app also turns it off.
- When it turns off, windows that were on the virtual displays move to the main display.

A fix is tied to the exact EDID it was made from. Other inputs and picture-by-picture modes of the same monitor report a different EDID, so they're left alone.

The app is ad-hoc signed when you build it yourself, so macOS opens it without a Gatekeeper prompt on the Mac that built it.

## Command-line tool

The same fix is available without the app, as a CLI plus a LaunchAgent. Don't run both at once.

```bash
make install EDID=profiles/tiansu-ts3449-u5lw/patched.bin
```

Unlike the app, the CLI matches displays by vendor and product ID only, so turn it off before using picture-by-picture.

### Other monitors

```bash
make
./build/edidfix list                         # find your monitor's vendor:product
./build/edidfix dump my-original.bin 4cf4:0049
python3 tools/patch_edid.py my-original.bin --info
python3 tools/patch_edid.py my-original.bin my-patched.bin --remove-tv-vics --size-mm 1198 337
./build/edidfix apply my-patched.bin         # test it; unplug the cable to undo
make install EDID=my-patched.bin             # make it stick
```

Set `--size-mm` to your panel's real width and height. For a 49" 32:9 panel that's about 1198×337 mm. A diagonal of D inches gives roughly `D×24.5` by `D×6.9` mm.

If your monitor works, please add a folder under `profiles/` with `original.bin`, `patched.bin` and the command you used.

### Commands

| Command | What it does |
|---|---|
| `edidfix list` | List external displays with vendor:product IDs |
| `edidfix dump <out.bin> [vendor:product]` | Save a display's current EDID |
| `edidfix apply <edid.bin>` | Inject the EDID into matching displays (matched by the vendor/product inside the file) |
| `edidfix reset <edid.bin>` | Clear the override on matching displays |
| `edidfix watch <edid.bin>` | Keep it applied (used by the LaunchAgent) |

## Uninstall

```bash
make uninstall
```

This removes the LaunchAgent and the installed files, and clears the override.

For the app: untick **Fix This Display**, quit it, and delete `/Applications/TrueWide.app`.

## Caveats

- It uses undocumented Apple APIs (`IOAVServiceSetVirtualEDIDMode`). A macOS update could break it.
- The screen flickers briefly each time the override is applied.
- On M4 Macs, HiDPI modes are limited to a backing width of about 6720 pixels, so "3840×1080 HiDPI" (7680 wide) isn't possible. Native 5120×1440 at 1:1 is fine.
- Use at your own risk. It has been tested on one monitor so far.

## Credits

- [danii1/force-edid](https://gist.github.com/danii1/99fa5f849a4d42807418259abfbf03d5): runtime EDID injection on Apple Silicon
- [kdotc2/mac-edid-override](https://github.com/kdotc2/mac-edid-override): LaunchAgent and re-apply approach

## License

MIT
