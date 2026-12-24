# Latch

<img src="docs/icon.png" width="128" align="right" alt="Latch icon: a brass barrel bolt">

> **Draft.** Latch is in development and has no release yet. The wording will change.

A small native macOS menu bar app that locks the keyboard, trackpad and mouse while the screen
stays on. Whatever is on the screen keeps showing and keeps running; nobody at the Mac can type
or click into it. Press **Esc**, then use Touch ID, Apple Watch or your password, whichever macOS
offers, to unlock.

**Control + Option + L → keyboard and trackpad locked, screen on → Esc → macOS asks who you are → unlocked.**

- **Only Esc does anything.** Other keys, clicks, the trackpad, gestures, the media and
  brightness keys and shortcuts such as Command–Tab are dropped before macOS acts on them. Touch
  a locked Mac and a small "Locked · press Esc" message appears for a moment.
- **"Locked" means locked.** Before it says so, Latch checks that its block really catches keys
  and the trackpad, and it checks again every few seconds. If a later check fails, the lock stays,
  Latch says it can't confirm it's catching every key, and a click opens the unlock prompt. While the macOS lock
  screen is up or another user has the screen, Latch lets everything through and its menu says
  so; it blocks again when your desktop is back. If it can't tell which is on screen, it doesn't
  block and doesn't claim to.
- **Unlocking is macOS's own prompt.** Latch never sees, asks for or stores your password; it only
  learns whether macOS accepted you, not how. Cancel, a wrong finger or password, or a prompt left
  alone for a minute all leave the Mac locked.
- **Apps and agents keep working.** Only the *physical* keyboard, trackpad and mouse are
  blocked. Keystrokes and clicks that software posts (automation, AI agents, scripts) still
  reach the apps.
- **Stays awake while locked, and only then.** While it is blocking, Latch keeps the display
  from sleeping and tells macOS every 30 seconds that you're active, to keep the screen saver
  away (Apple doesn't promise that part). Unlocked, or paused, the Mac sleeps as usual.
- **Leaves the screen alone.** Brightness and the keyboard light are not touched.

## What Latch is not

Read this before relying on it.

- **The screen stays readable.** Anyone at the Mac can read whatever is on it. Latch stops
  typing and clicking, not looking.
- **It does not replace the macOS lock screen** (Control–Command–Q). It is not a security
  boundary. Anything that runs as you (an app, a script, an agent, someone connected remotely)
  can still use the Mac, and can quit Latch. When you walk away from a Mac and don't want it
  used, lock it with macOS.
- **Key remappers can get past it.** Latch lets every event that software posts through, and
  can't tell a person's keys from software's once a remapper has reposted them. A tool that
  works by reposting keys (rather than by a virtual keyboard driver) turns your typing into
  software input, Esc included.
- **It needs Accessibility access** to block input, and won't lock without it. If the access is
  turned off while locked, Latch lets go and quits.
- **Secure typing.** macOS hides the keystrokes of a focused password field (or Terminal's
  Secure Keyboard Entry) from every app, Latch included.
  - Latch won't lock while another app has secure typing on; it names the app if macOS says which.
  - If an app turns it on *after* the lock, typing reaches that app. Latch shows a message saying
    so for as long as it lasts, keeps blocking clicks, and lets a click (instead of Esc, which it
    can't see then) open the unlock prompt.
  - While the unlock prompt's own password field has focus, system shortcuts such as Command–Tab
    may work until the prompt closes.
- **If Latch itself stops answering** for ten seconds, its block lets everything through until it
  recovers, so a stuck Latch can't hold your Mac. It tells you afterwards how long that lasted.
- **If macOS stops its block** and it can't be restarted, the lock ends and Latch says so.
- **The Mac still sleeps when you close the lid** (or choose Sleep). If your Mac asks for a password
  after sleep, the macOS lock screen comes first; after you unlock it, Latch is still locked.
- **One Latch at a time.** A second copy quits as soon as it starts.

## If the unlock prompt doesn't work

If the prompt can't be shown or used three times in a row (macOS reports an error, or the prompt
never appears), Latch locks the Mac with the **macOS lock screen** instead, and lets go once macOS
shows it. You then unlock macOS itself. A cancel or a wrong password doesn't count: the prompt
worked. This uses a private macOS call; if it's missing, Latch says so and stays locked.

## If Latch ever gets stuck

- **Hold the power button** (the Touch ID button on a MacBook) for about ten seconds to turn the
  Mac off. **Anything unsaved is lost.** Latch never starts locked, so after a restart the
  keyboard and trackpad work.
- **From another computer**, if you set it up beforehand: with Remote Login (SSH) on, `killall Latch`
  quits it, and quitting lets go of the input. Screen Sharing input should count as software and
  pass, so its Unlock… menu item would open the same prompt; that hasn't been tried yet.
- If Latch crashes or is quit, macOS removes its block and its keep-awake request with it.

## Using it

| | |
|---|---|
| Lock | **⌃⌥L**, or **Lock Keyboard and Trackpad** in the menu bar menu |
| Unlock | **Esc**, then Touch ID, Apple Watch or your password |
| Accessibility access | the menu offers **Allow Accessibility Access…** until it's granted |
| Launch at Login | from the menu |
| Updates | Updates ▸ Check for Updates…; checks and installs automatically by default. A check or download can happen while locked; installing and relaunching never do |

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
(5 to 600 seconds); if it hasn't quit five seconds after that, it exits hard. Release builds don't
have this flag; the build fails if one does. Start it with `open` rather than by running the binary
from Terminal: launched from Terminal, macOS may judge Accessibility access by Terminal's grant
instead of Latch's. Quit any running Latch first: a second copy quits at once.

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
