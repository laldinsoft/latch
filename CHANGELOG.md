# Changelog

## Unreleased

First version, for trying out. Placeholder words.

- Control–Option–L, or the menu, locks the physical keyboard, trackpad and mouse. The screen stays on.
- Esc shows macOS's own prompt (Touch ID, Apple Watch or your password, whichever macOS offers); only a
  successful answer unlocks. Cancel, a failure or a prompt left alone for a minute leaves the Mac locked.
  If the prompt can't be shown, Latch stays locked and says so.
- While the prompt is up, keys reach it only through its own password field (click the field if typing
  doesn't show), and only a plain click, with no modifier, passes, onto the prompt's own window as it is
  at that moment.
- "Locked" is said only once macOS reports Latch's block switched on for keys and the trackpad, and only on
  your own desktop. Every time Latch blocks again it switches the block back on if needed and reads it back,
  trying a few times within a second before it gives up. While the macOS lock screen is up or another
  user has the screen, Latch lets everything through and says so. It blocks again when macOS says the
  screen unlocked or the session is back, or on Block Again; if it can't tell whether your desktop is
  back, it keeps saying so on screen and offers Block Again.
- If another app turns on secure typing while locked, or while the prompt is up, Latch says that typing
  reaches it, and a click opens the prompt. Only Latch's own prompt is an exception.
- Software input (automation, agents) keeps working while locked; key remappers that repost keys get past
  the lock.
- The Mac stays awake while Latch is blocking, and only then.
- Touching a locked Mac shows "Locked · press Esc" for a moment.
- Won't lock without Accessibility access, without a way to authenticate, while another app has secure
  typing on, or while it can't confirm your desktop is on screen. A lock asked for inside an alert or an
  open menu happens only if that closes within two seconds.
- One copy at a time.
- Updates itself from GitHub Releases. Nothing installs, reopens Latch or
  shows a window while locked, while the prompt is up or just after a lock is asked for; an automatic
  install waits until Latch has been unlocked for a minute. The old copy goes to the Trash. Not Now
  holds a version back for a day, also over a restart.
- The icon and the menu bar glyphs: a brass barrel bolt, drawn back while unlocked and shot while locked.
