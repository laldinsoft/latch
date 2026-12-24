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
- **It says "Locked" only when it's blocking.** When locking, and each time it blocks again, Latch
  switches its block back on if macOS turned it off and reads back from macOS that it is on and
  covers the keyboard and the trackpad. It tries a few times within a second; if it still can't
  confirm the block, it doesn't lock, or the lock ends and it says so.
- **It never blocks the macOS lock screen or another user.** While the macOS lock screen is up, or
  another user has the screen, Latch lets everything through and its menu says so. It blocks again
  when macOS says the screen unlocked or your session is back, or when you choose **Block Again**.
  If it can't tell (for example, macOS said the screen locked but never said it unlocked), it keeps
  not blocking, says so on screen, and offers **Block Again** in its menu.
- **Unlocking is macOS's own prompt.** Latch never sees, asks for or stores your password; it only
  learns whether macOS accepted you, not how. Cancel, a wrong finger or password, or a prompt left
  alone for a minute all leave the Mac locked.
  - While the prompt is up, no key passes on its own: typing reaches the prompt only through its
    password field, while that field has focus. If what you type doesn't show, click the field.
    A plain click (no Shift, Option, Command or Control) passes only onto the prompt's own window,
    checked at the moment of the click, so you can click its field or its buttons.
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
    can't see then) open the unlock prompt. That includes another app's password dialog, even one
    drawn by macOS, and one that appears while Latch's own prompt is up. While the prompt is up,
    Latch treats secure typing as its prompt's only when it has found the prompt's one window and the
    typing belongs to that window's process; otherwise the message comes within half a second.
  - While the unlock prompt's own password field has focus, system shortcuts such as Command–Tab
    may work until the prompt closes. Latch can't tell that field apart from another macOS password
    dialog drawn by the same system process at the same time.
- **If Latch itself stops answering** for ten seconds, its block lets everything through until it
  recovers, so a stuck Latch can't hold your Mac. Afterwards it says it didn't respond for a while
  and that input may have got through.
- **If macOS stops its block** and it can't be restarted, the lock ends and Latch says so.
- **Short gaps.** Latch looks up the prompt's window a few times a second, and the macOS lock screen
  once a second; between looks, things can change. A click passes only onto the prompt as it is at
  that moment, but the first second of a lock screen can still have clicks blocked.
- **The Mac still sleeps when you close the lid** (or choose Sleep). If your Mac asks for a password
  after sleep, the macOS lock screen comes first; after you unlock it, Latch blocks again.
- **One Latch at a time.** A second copy quits as soon as it starts. It checks a lock file and the
  list of running apps, so a lock file that was replaced or can't be opened isn't enough to run two.

## If the unlock prompt doesn't work

Latch stays locked, says it couldn't show the prompt, and Esc tries again. If macOS never shows it,
the way out is the power button (below).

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
| Updates | Updates ▸ Check for Updates…; checks and installs automatically by default (see [Updates](#updates)) |

## Updates

Latch updates itself from this repository's latest release. It checks about 30 seconds after it
starts and then about once a day while it runs; **Updates ▸ Check Automatically** turns that off. A
new version goes in only if its checksum matches, it is signed by Laldinsoft and notarized by Apple,
and it is newer than the copy that is running. It takes that copy's place in one step, the old copy
goes to the Trash (never deleted), and Latch reopens. If the Trash refuses it, the menu's update line
says where it was left. If the copy can't be replaced (it was moved, its folder can't be changed, or
its disk can't swap two folders in one step), nothing is replaced, and Latch says why.

**Nothing happens while locked.** Reopening Latch would let go of the keyboard and trackpad, so an
update never installs, reopens Latch or shows a window while Latch is locked, while the unlock prompt
is up, or just after you asked for a lock. Checking, downloading and verifying can still happen.
Asking for a lock closes any update window.
- An automatic install waits until Latch has been unlocked for a minute, with no lock asked for in
  that minute, and until the latest check has succeeded and still offers that version.
- An install you click goes in as soon as it is downloaded and verified. If a lock is asked for
  before then, it waits for that unlocked minute instead.
- **Not Now** cancels an install you clicked earlier, and holds back automatic installs of that
  version for a day, also after Latch restarts. Choosing Install for that version ends it.

**Install Automatically** turns off only the downloading and installing: a new version that a check
finds is offered when you check, and waits in the menu as **Install X.Y.Z and Relaunch**.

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
(5 to 600 seconds); five seconds after that a separate timer ends the process, whatever else is
happening. Release builds don't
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
