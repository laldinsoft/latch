# Changelog

## 0.1.0 — 2026-12-24

First release.

- **Locks the keyboard, trackpad and mouse, and nothing else.** Press Control–Option–L, or choose Lock Keyboard
  and Trackpad from the menu bar. The screen stays on, and the Mac stays awake while it's locked.
- **Unlocks through macOS's own prompt.** Press Esc, then use Touch ID, Apple Watch or your password. Cancel, a
  wrong answer or a minute without one leaves the Mac locked; an unanswered prompt closes without a message.
- **Apps and agents keep working.** Keystrokes and clicks that software posts (automation, scripts, AI agents)
  still get through.
- **Touch a locked Mac** and "Locked · press Esc" shows for a moment.
- **Says "Locked" only when it is.** Latch checks with macOS that its block is on. It stops blocking when it
  sees the macOS lock screen or another user (it looks once a second), and says so. If a password field in
  another app lets typing through, which also keeps Esc from Latch, it says that too.
- **Won't lock** without Accessibility access, when macOS says it can't ask for Touch ID, Apple Watch or your
  password, while another app has secure input on, or while it can't tell that your desktop is back from the
  macOS lock screen (its alert says how to clear that). Once locked, macOS should show its prompt, but Latch
  can't promise it.
- **Updates itself** from this repository's releases. It may download an update while locked; an automatic
  install waits until Latch has been unlocked for a minute, and one you click can go in sooner.

Latch doesn't replace the macOS lock screen: anyone at the Mac can read the screen, and software can still use
it. The README lists what it does and doesn't do.
