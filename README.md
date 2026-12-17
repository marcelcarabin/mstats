# mstats

Mstats is a macOS menu bar app that shows CPU and RAM usage as two small columns, followed by a thermometer icon. The thermometer turns red and a notification is posted when the CPU gets too hot. It runs as a menu bar item only, with no Dock icon.

## Features

- CPU usage (percent of all cores, from host CPU ticks) and RAM usage (app memory, wired and compressed memory, excluding file cache), refreshed every 2 seconds.
- CPU temperature: the hottest of the CPU die sensors, read through IOKit HID services. No root access is needed. Shown in the menu.
- Overheat warning: the thermometer turns red and one notification ("Mac is running hot") is posted when the temperature reaches the threshold (default 95 °C). The warning clears once the temperature is 10 °C below the threshold.
- "Launch at Login" menu item, using `SMAppService`.
- The text follows the light or dark menu bar appearance.

## Requirements

- macOS 14 or later (`LSMinimumSystemVersion` is 14.0).
- The Swift compiler (`swiftc`) from Xcode or the Xcode Command Line Tools.
- Temperature readings depend on Apple silicon HID sensors named `tdie` or `MTR Temp`. If no such sensor exists, the temperature shows as "–" and the warning never triggers.
- The temperature code uses private IOKit HID functions and sensor names. Apple can change them in a macOS update, which would break the reading.
- Ad hoc signed builds (what `build.sh` produces) can make launch at login and notifications unreliable, because macOS ties those permissions to the code signature. If either stops working, rebuild and install in the same location, or check System Settings > General > Login Items and Notifications.

## Build and install

```sh
./build.sh                 # builds ~/Applications/Mstats.app
./build.sh /path/to/Mstats.app   # builds to another location
```

The script compiles `Sources/main.swift` for the current architecture, copies `Info.plist` into the bundle and signs it ad hoc (`codesign --sign -`).

## Run

```sh
open ~/Applications/Mstats.app
```

Allow notifications when macOS asks. Quit from the menu (Quit Mstats, ⌘Q).

## Command line options

The executable is `Mstats.app/Contents/MacOS/Mstats`.

- `--login on|off` enables or disables launch at login without opening the menu bar item, then prints the resulting state.
- `--dump [file.png]` prints one CPU, RAM and temperature reading and exits. If the last argument ends in `.png`, it also saves the menu bar image to that file.
- `-hotAt <degrees>` overrides the overheat threshold for one run.

## Configuration

The overheat threshold is read from user defaults. The default is 95 °C.

```sh
defaults write com.marcel.mstats hotAt 90
```

There is no other configuration.

## License

MIT. See [LICENSE](LICENSE).
