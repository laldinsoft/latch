# Changelog

## Unreleased

First version, for trying out. Placeholder words.

- Control–Option–L, or the menu, locks the physical keyboard, trackpad and mouse. The screen stays on.
- Esc shows macOS's own prompt (Touch ID, Apple Watch or your password, whichever macOS offers); only a
  successful answer unlocks. Cancel, a failure or a prompt left alone for a minute leaves the Mac locked.
- "Locked" is said only once Latch has checked that its block catches keys and the trackpad, and only on
  your own desktop: while the macOS lock screen is up or another user has the screen, Latch lets
  everything through and says so.
- If the prompt can't be shown or used three times in a row, Latch locks the Mac with the macOS lock
  screen instead and lets go once that is up.
- If another app turns on secure typing while locked, Latch says that typing reaches it, and a click opens
  the prompt.
- Software input (automation, agents) keeps working while locked.
- The Mac stays awake while Latch is blocking, and only then.
- Touching a locked Mac shows "Locked · press Esc" for a moment.
- Won't lock without Accessibility access, without a way to authenticate, while another app has secure
  typing on, or while it can't confirm your desktop is on screen. Never locks from inside an alert or an
  open menu: it waits until that has closed.
- One copy at a time.
- Updates itself from GitHub Releases; never installs or relaunches while locked.
- The icon and the menu bar glyphs: a brass barrel bolt, drawn back while unlocked and shot while locked.
