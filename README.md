i needed this

# LidAwake

A tiny menu bar app that keeps your Mac awake, even with the lid closed and no external display.

- **Left-click** the icon: toggle on/off (sun = awake, moon = normal sleep)
- **Right-click**: menu (status, minimum battery level, Launch at Login, remove permission, quit)

## How it works

It toggles `pmset -a disablesleep 1/0`. That needs root, so the first time you turn it on, macOS asks for your admin password once and LidAwake installs `/etc/sudoers.d/lidawake`, which allows only these two exact commands for your user without a password:

```
/usr/bin/pmset -a disablesleep 0
/usr/bin/pmset -a disablesleep 1
```

Safety:
- Quitting the app restores normal sleep. On next launch it re-applies your last choice.
- "Minimum Battery" (10% to 50%, default 10%, never lower than 10%): while unplugged, LidAwake turns itself off when the battery drops below this level, and refuses to turn on if the battery is already below it.
- Registers itself as a login item on first launch (toggle in the menu).

## Requirements

macOS 13 or later, Xcode Command Line Tools (`xcode-select --install`). Built for Apple silicon.

## Build

```
./build.sh            # builds build/LidAwake.app
./build.sh --install  # builds, copies to /Applications and launches
```

## Uninstall

Right-click > "Remove Admin Permission…", quit, then delete `/Applications/LidAwake.app`.

## Warning

Do not put your Mac in a bag while LidAwake is on. With the lid closed and the system awake, airflow is limited and it can get hot.

## License

MIT
