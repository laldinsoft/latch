# Latch

<img src="docs/icon.png" width="128" align="right" alt="Latch icon: a brass barrel bolt">

> **Draft.** Latch is in development and has no release yet. The wording will change.

A small native macOS menu bar app that locks the keyboard, trackpad and mouse while the screen
stays on. Whatever is on the screen keeps showing and keeps running; nobody at the Mac can type
or click into it. Press **Esc**, then use Touch ID or your login password, to unlock.

**Control + Option + L → keyboard and trackpad locked, screen on → Esc → Touch ID or password → unlocked.**

- **Only Esc does anything.** Other keys, clicks, the trackpad, gestures, the media and
  brightness keys and shortcuts such as Command–Tab are dropped before macOS acts on them. Touch
  a locked Mac and a small "Locked · press Esc" message appears for a moment.
- **Unlocking is macOS's own prompt.** Esc shows the standard Touch ID or password prompt.
  Latch never sees, asks for or stores your password; it only learns whether you passed.
  Cancel, a wrong finger or password, or a prompt left alone for a minute all leave the Mac
  locked.
- **Apps and agents keep working.** Only the *physical* keyboard, trackpad and mouse are
  blocked. Keystrokes and clicks that software posts (automation, AI agents, scripts, Screen
  Sharing) still reach the apps.
- **Stays awake while locked, and only then.** The display doesn't sleep and the screen saver
  doesn't start while locked, so the screen stays readable. Unlocked, the Mac sleeps as usual.
- **Leaves the screen alone.** Brightness and the keyboard light are not touched.

## What Latch is not

Read this before relying on it.

- **The screen stays readable.** Anyone at the Mac can read whatever is on it. Latch stops
  typing and clicking, not looking.
- **It does not replace the macOS lock screen** (Control–Command–Q). It is not a security
  boundary. Anything that runs as you (an app, a script, an agent, someone connected by Screen
  Sharing or SSH) can still use the Mac, and can quit Latch. When you walk away from a Mac and
  don't want it used, lock it with macOS.
- **It needs Accessibility access** to block input, and won't lock without it.
- **It won't lock while another app has secure typing on** (a focused password field, or
  Terminal's Secure Keyboard Entry): macOS hides those keystrokes from every app, Latch included,
  so they would get through. Latch says which app it is.
- **While the unlock prompt's password field is focused**, macOS hides keystrokes from Latch for
  the same reason, so system shortcuts may work until the prompt closes.
- **The Mac still sleeps when you close the lid** (or choose Sleep). When it wakes, macOS's own
  lock screen comes first; after that Latch is still locked.

## If Latch ever gets stuck

- **Hold the power button** (the Touch ID button on a MacBook) for about ten seconds to turn the
  Mac off. Latch never starts locked, so after a restart the keyboard and trackpad work.
- **From another computer:** Screen Sharing and SSH count as software and are not blocked. Quit
  Latch with `killall Latch`, or unlock it from its menu bar menu (Unlock…), which shows the same
  prompt.
- If Latch crashes or is quit, macOS removes its block and its keep-awake request with it.

## Using it

| | |
|---|---|
| Lock | **⌃⌥L**, or **Lock Keyboard and Trackpad** in the menu bar menu |
| Unlock | **Esc**, then Touch ID or your password |
| Accessibility access | the menu offers **Allow Accessibility Access…** until it's granted |
| Launch at Login | from the menu |
| Updates | Updates ▸ Check for Updates…; checks and installs automatically by default, never while locked |

## Build from source

Requirements: macOS 14 or later, Xcode or the Command Line Tools.

```bash
make build ARCH=host            # dist/Latch.app, signed ad hoc
make build ARCH=host SIGN=developer-id   # signed with the keychain's Developer ID
make test                       # unit tests; none of them locks anything
```

macOS ties Accessibility access to the app's signature. An ad hoc signed build has to be
allowed again after every rebuild; a build signed with a Developer ID keeps the access across
rebuilds (Apple, TN3127).

### Debug flags

```bash
dist/Latch.app/Contents/MacOS/Latch --probe   # what Latch would need; changes nothing, locks nothing
```

Debug builds only (`make debug`, which builds `dist/debug/Latch.app`):

```bash
open -n dist/debug/Latch.app --args --lock-for 30
log stream --predicate 'process == "Latch"'     # in another window, to watch what it does
```

locks at launch and, 30 seconds later, lets go of the input and quits, whatever state it is in
(5 to 600 seconds). Release builds don't have this flag; the build fails if one does. Start it
with `open` rather than by running the binary from Terminal: launched from Terminal, macOS may
judge Accessibility access by Terminal's grant instead of Latch's.

## Layout

| Path | What |
|---|---|
| `Sources/LatchCore` | Pure logic: the lock's phases, which input passes when, the prompt's outcomes, the shortcut, every string, the update feed. Unit-tested. |
| `Sources/Latch` | The app: the event tap on its own thread, the LocalAuthentication prompt, the menu, the message, keep-awake, the updater. |
| `Tests` | `swift test`. The lock controller is tested with stand-ins for the tap and the prompt. |
| `icon/` | `make-icon.swift` draws the icon in code (with a hand-drawn 16 px); `build-icns.sh` packs `Resources/AppIcon.icns`; `glyphs/` holds the designer's rendering of the menu bar glyphs, which the tests check `MenuBarGlyph.swift` against. |
| `scripts/` | `build.sh` assembles and signs the app; `release.sh` notarizes and builds the DMG. |

## License

MIT, see [LICENSE](LICENSE).
