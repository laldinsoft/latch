# Latch

[![CI](https://github.com/laldinsoft/latch/actions/workflows/ci.yml/badge.svg)](https://github.com/laldinsoft/latch/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
![Platform](https://img.shields.io/badge/platform-macOS%2014%2B%20Apple%20Silicon%20%26%20Intel-lightgrey)

<img src="docs/icon.png" width="128" align="right" alt="Latch icon: a brass barrel bolt">

A small, native macOS menu bar app that locks the keyboard, trackpad and mouse and leaves
everything else alone. The screen stays on, the Mac stays awake, and apps and AI agents keep
working. To unlock, press **Esc** and answer macOS's own prompt: Touch ID, Apple Watch or your
password.

Use it when a Mac has to stay on and in view, showing a dashboard, a long-running job or an agent at work,
and someone nearby (a colleague, a child, a cat) might touch it.

**Control + Option + L → keyboard and trackpad locked, screen on → Esc → Touch ID or your password → unlocked.**

- **Only Esc does anything.** Keys, clicks, the trackpad, gestures, the media and brightness keys
  and shortcuts such as Command–Tab are all dropped. Touch a locked Mac and "Locked · press Esc"
  shows for a moment.
- **Unlocking is macOS's job.** Latch never sees, asks for or stores your password; it only learns
  whether macOS accepted you. Cancel, a wrong finger or password, or a prompt left alone for a
  minute all leave the Mac locked.
- **Apps and agents keep working.** Only the physical keyboard, trackpad and mouse are blocked.
  Keystrokes and clicks that software posts (automation, scripts, AI agents) still reach the apps.
- **Awake while locked, and only then.** The display doesn't sleep while Latch is blocking.
  Brightness and the keyboard light are left as they are. Unlocked, the Mac sleeps as usual.
- **Says "Locked" only when it is.** Latch checks with macOS that its block is on before it says
  so. If it can't confirm the block, it doesn't lock, or it ends the lock and tells you.
- **Stays out of the way.** No window, no Dock icon, no account, no telemetry. It goes online only
  to check for and download updates.

## What Latch is not

Read this before you rely on it.

- **It isn't the macOS lock screen,** and it isn't a security boundary. When you walk away and
  don't want the Mac used, lock it with macOS (Control–Command–Q).
- **Everything on the screen can be read.** Latch stops typing and clicking, not looking.
- **Software input gets through, by design.** Anything that runs as you (an app, a script, an
  agent, someone connected remotely) can still use the Mac, and can quit Latch. Key remappers that
  repost your keys get past it too, Esc included.
- **The power button and the lid still work.** Holding the power button turns the Mac off. Closing
  the lid, or choosing Sleep, puts it to sleep; if your Mac asks for a password after sleep, the
  macOS lock screen comes first, and Latch blocks again once macOS says you're back.
- **It needs Accessibility access** to block input, and won't lock without it. If the access is
  turned off while Latch is locked, Latch lets go and quits.
- **A password field in another app can let typing through.** macOS hides the keys typed into a
  password field (or into Terminal with Secure Keyboard Entry on) from every app, Latch included.
  Latch won't lock while that is on. If it comes on after you lock, typing reaches that app and Esc
  can't reach Latch: Latch says so on screen, keeps blocking clicks, and a click opens the unlock
  prompt. More in [In detail](#in-detail).

## Download

**[Download Latch for Mac](https://github.com/laldinsoft/latch/releases/latest/download/Latch.dmg)** (macOS 14 or later, Apple Silicon or Intel)

1. Open the downloaded `Latch.dmg`.
2. Drag **Latch** onto the **Applications** folder in that window.
3. Open Latch from Applications. A bolt appears in the menu bar; there is no window.
4. From that menu, choose **Allow Accessibility Access…** and turn Latch on in System Settings ▸
   Privacy & Security ▸ Accessibility.
5. Press **Control + Option + L** (or choose **Lock Keyboard and Trackpad** from the menu).

The download is signed by Laldinsoft Ltd and notarized by Apple, so it opens normally. To
uninstall, quit Latch from its menu and move it to the Trash.

## Unlocking

Press **Esc**. macOS should show its own prompt, offering whichever of Touch ID, Apple Watch or
your password it can (after a restart, for example, it asks for the password). Latch checks before
locking that macOS can ask, but it can't promise the prompt appears. macOS handles your answer;
only a yes unlocks.

- **Typing the password:** keys reach the prompt only through its password field. If what you type
  doesn't show, click the field. Type only into the prompt's own field, and stop if Latch says typing
  isn't blocked.
- **Cancel, or no answer for a minute:** the prompt closes, without a message, and the Mac stays
  locked. Press Esc to try again.
- **If the prompt fails to appear:** Latch stays locked, and Esc tries again. If macOS reports an
  error, Latch says so; if no prompt ever shows, the attempt ends after a minute without one.

### If you can't get back in

- **Hold the power button** (the Touch ID button on a MacBook) for about ten seconds to turn the
  Mac off. **Anything unsaved is lost.** Latch never starts locked, so after a restart the
  keyboard and trackpad work.
- **From another computer**, if you set it up beforehand: with Remote Login (SSH) on,
  `killall Latch` quits it, and quitting lets go of the input. Screen Sharing should count as
  software input, so its **Unlock…** menu item would open the same prompt; that hasn't been tried
  yet.

If Latch crashes or is quit, macOS removes its block and its keep-awake request with it.

## Using it

| | |
|---|---|
| Lock | **⌃⌥L**, or **Lock Keyboard and Trackpad** in the menu bar menu |
| Unlock | **Esc**, then Touch ID, Apple Watch or your password |
| Accessibility access | the menu offers **Allow Accessibility Access…** until it's granted |
| Updates ▸ Check Automatically | on by default; checks about 30 s after Latch starts and about once a day while it runs |
| Updates ▸ Install Automatically | on by default; installs a new version once Latch has been unlocked for a minute, then reopens it |
| Updates ▸ Check for Updates… | checks now and offers a new version |
| Launch at Login | from the menu |

## Updates

Latch updates itself from this repository's latest release. A new version goes in only if its
checksum matches, it is signed by Laldinsoft and notarized by Apple, and it is newer than the copy
that is running. It takes that copy's place in one step, the old copy goes to the Trash (never
deleted), and Latch reopens. Nothing about you is sent beyond an ordinary web request, which names
the app and its version.

**Nothing installs while Latch is locked.** Reopening Latch would let go of the keyboard and
trackpad, so an update never installs, reopens Latch or shows a window while Latch is locked, while
the unlock prompt is up, or just after you ask for a lock. Checking and downloading can still
happen while it's locked. Asking for a lock closes any update window.

- An automatic install waits until Latch has been unlocked for a minute, with no lock asked for in
  that minute, and until the latest check has succeeded and still offers that version.
- An install you click goes in as soon as it is downloaded and verified. If you ask for a lock
  before then, it waits for that unlocked minute instead.
- **Not Now** cancels an install you clicked earlier and holds back automatic installs of that
  version for a day, also after Latch restarts. Choosing Install for that version ends the hold.
- With **Install Automatically** off, a new version that a check finds waits in the menu as
  **Install X.Y.Z and Relaunch**.

If the Trash refuses the old copy, the menu's update line says where it was left. If the copy
can't be replaced (it was moved, its folder can't be changed, or its disk can't swap two folders in
one step), nothing is replaced, and Latch says why.

## In detail

**What gets through while locked.** Only Esc on the physical keyboard. Every other key, click,
scroll, gesture and system key from the keyboard, trackpad or mouse is dropped before macOS acts on
it. Everything that a process posts passes.

**While the unlock prompt is up.** No key passes on its own: typing reaches the prompt only through
its password field, while that field has focus. A plain click (no Shift, Option, Command or
Control) passes only onto the prompt's own window, checked at the moment of the click, so you can
click its field and its buttons. Esc closes the prompt and the Mac stays locked.

**How it knows it's locked.** When locking, and each time it blocks again, Latch switches its block
back on if macOS turned it off, and reads back from macOS that the block is on and covers the
keyboard and the trackpad. It tries a few times within a second. If it still can't confirm the
block, it doesn't lock, or the lock ends and it says so.

**The macOS lock screen and other users.** Latch stops blocking when it sees the macOS lock screen
or another user's session; it looks once a second, so for a moment it may still block keys and
clicks there. While either is on screen, Latch lets everything through and its menu says so. It
blocks again when macOS says the screen unlocked or your session is back, or when you choose
**Block Again** from its menu. If it can't tell (for example, macOS said the screen locked but
never said it unlocked), it keeps not blocking, says so on screen, and offers **Block Again**. If
that happens while Latch isn't locked, asking for a lock tells Latch your desktop is back, but
only if there has been no sign of a lock screen for a few seconds and the desktop reads clearly;
otherwise Latch doesn't lock, and you can try again in a moment.

**Secure input.** macOS hides the keystrokes of a focused password field, or of Terminal with
Secure Keyboard Entry on, from every app, Latch included.
- Latch won't lock while another app has secure input on; it names the app if macOS says which.
- If an app turns it on after the lock, typing reaches that app, and Esc doesn't reach Latch. Latch
  says so on screen for as long as it lasts, keeps blocking clicks, and lets a click (instead of
  Esc) open the unlock prompt; while the prompt is up, the message leaves out the click. That includes another app's password dialog, even one drawn by
  macOS, and one that appears while Latch's own prompt is up.
- While the prompt is up, Latch treats secure input as its prompt's only when it has found the
  prompt's one window and the input belongs to that window's process; otherwise the message comes
  after two looks at the window, normally under half a second.
- While the prompt's own password field has focus, system shortcuts such as Command–Tab may work
  until the prompt closes. Latch can't tell that field apart from another macOS password dialog
  drawn by the same system process at the same time.

**Short gaps.** Latch looks up the prompt's window a few times a second, and the macOS lock screen
once a second; between looks, things can change. A click passes only onto the prompt as it is at
that moment, but in the first second of the macOS lock screen, keys and clicks can still be blocked.

**Keeping awake.** While it is blocking, Latch keeps the display from sleeping and tells macOS every
30 seconds that you're active, to keep the screen saver away (Apple doesn't promise that part).

**If Latch stops answering.** If Latch itself doesn't respond for ten seconds, its block lets
everything through until it recovers, so a stuck Latch can't hold your Mac. Afterwards it says so,
and that keys and clicks may have got through. If macOS stops the block and it can't be restarted,
the lock ends and Latch says so.

**Key remappers.** Latch lets every event that software posts through, and once a remapper has
reposted your keys it can't tell them from software's. A tool that works by reposting keys (rather
than by a virtual keyboard driver) turns your typing into software input, Esc included.

**One Latch at a time.** A second copy quits as soon as it starts. It checks a lock file and the
list of running apps, so a lock file that was replaced or can't be opened isn't enough to run two.

## Build from source

Requirements: macOS 14 or later, Xcode or the Command Line Tools.

```bash
git clone https://github.com/laldinsoft/latch.git
cd latch
make build ARCH=host                     # dist/Latch.app, signed ad hoc
make build ARCH=host SIGN=developer-id   # signed with the keychain's Developer ID
make test                                # unit tests; none of them locks anything
```

macOS ties Accessibility access to the app's signature. An ad hoc signed build has to be allowed
again after every rebuild; a build signed with a Developer ID keeps the access across rebuilds
(Apple, TN3127). See [RELEASING.md](RELEASING.md) for the signed, notarized release process.

A copy built from source updates itself like any other: when a release newer than its version is
published, it replaces your build with Laldinsoft's. Turn off **Updates ▸ Check Automatically** to
keep your own.

### Debug flags

```bash
dist/Latch.app/Contents/MacOS/Latch --probe   # what Latch would need; changes nothing, locks nothing
```

Debug builds only (`make debug`, which builds `dist/debug/Latch.app`):

```bash
open -n dist/debug/Latch.app --args --lock-for 30
log stream --predicate 'process == "Latch"'     # in another window, to watch what it does
```

`--lock-for` locks at launch and, that many seconds later (5 to 600), lets go of the input and
quits, whatever state it is in; five seconds after that a separate timer ends the process, whatever
else is happening. Release builds don't have this flag; the build fails if one does. Start it with
`open` rather than by running the binary from Terminal: launched from Terminal, macOS may judge
Accessibility access by Terminal's grant instead of Latch's. Quit any running Latch first: a second
copy quits at once.

## Layout

| Path | What |
|---|---|
| `Sources/LatchCore` | Pure logic: the lock's phases, which input passes when, the prompt's outcomes, the shortcut, every string, the update feed. Unit-tested. |
| `Sources/Latch` | The app: the event tap on its own thread, the LocalAuthentication prompt, the menu, the message, keep-awake, the updater. |
| `Tests` | `swift test`. The lock controller is tested with stand-ins for the tap and the prompt. |
| `icon/` | `make-icon.swift` draws the icon in code (with a hand-drawn 16 px); `build-icns.sh` packs `Resources/AppIcon.icns`; `glyphs/` holds the designer's rendering of the menu bar glyphs, which the tests check `MenuBarGlyph.swift`'s 2x drawing against (at 1x it snaps each straight edge to a whole pixel). |
| `scripts/` | `build.sh` assembles and signs the app; `release.sh` notarizes and builds the DMG. |

## License

MIT, see [LICENSE](LICENSE).
