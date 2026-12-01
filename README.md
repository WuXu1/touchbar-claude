# Touchbar Claude+ · Claude desktop edition

A little Claude guy on your MacBook Touch Bar that mirrors **exactly what Claude Code is doing in the Claude desktop app**: the same words, the same loading animation, the same shine over them, the same timer. Plus your plan usage at a glance.

This is a fork of [SyedAliAsghar-512/touchbar-claude](https://github.com/SyedAliAsghar-512/touchbar-claude), which is built on [Touchbar Claude](https://github.com/nokzon/touchbar-claude) by [Janelle Tan](https://github.com/nokzon) (MIT). The mascot, its animations and the session tracking are hers; the Stats page and the first usage support come from SyedAliAsghar-512. This edition is tuned for **Claude Code in the Claude desktop app** (Terminal sessions still work, but the app comes first) and drops the slash-command page.

<br>

## What you get

Swipe the bar left or right, either way, to flip between two pages. The mascot stays put while the page glides in and out.

### Claude page

- **The app's own words, the instant they change.** The bar listens to the Claude app's accessibility notifications, so "Thinking" → "Running a command" → "Reading files" shows up the same millisecond the app changes it, with the app's own wording. When the words change they transition the way the app's do: old words clipped away and fading, new words rising in, the timer gliding along.
- **The app's loading animation**, recorded from the app (four dots, 2.5 s loop), with the app's spacing to the words, the timer and the little ">" after it.
- **The shine** sweeping over the words every 3 s, measured from the app (it crosses the text in the same time however long the text is).
- **The same timer.** It starts at the moment you sent the prompt, as the app records it, so the seconds match the desktop's.
- **The Claude orange.** The Touch Bar lifts colours, so the mascot and the dots are drawn in the colour that *shows up* as the app's orange.
- **Tap** the Claude section to open the active session in the Claude app. **Tap three times** to hide the bar. **Hold** the mascot for model, context, usage and project details.

### Usage page

- **5-hour and weekly plan usage** as rounded bars that go green, yellow, orange, then red as you use more, with the reset time at the top right of each.
- **Context** as `645k / 1M` with the Claude app's little progress ring.
- **Tokens today** across every session, and **active sessions** (running or waiting for you): the Claude app's own list, cloud sessions included, plus Terminal sessions.

Plan usage comes from the Claude app's own window (its composer shows the 5-hour figure; the weekly figure is read from the card that opens when you press it, at most every 30 minutes and not while you're working in the window). It makes no network requests.

### Which session the bar shows

- If exactly **one** session is active (working, or waiting for you), the bar shows that one, whichever session you're looking at.
- If **several** are active, it follows the one you last viewed, and changes the moment you switch.
- If **none** is, it shows the session you're viewing.

### Menu bar settings

Click the Claude icon in the menu bar:

| Section | Setting |
|---|---|
| Touch Bar | Keep on Touch Bar · Pop up when status changes · Only while Claude is running · Start at login |
| Claude page | Shine on the status words · Loading animation · Tap opens the session · Triple-tap hides the bar |
| Usage page | Show tokens today · Show active sessions · Context window (auto / 200K / 1M) · Open on (Claude / Usage / wherever I left it) · Refresh usage now |
| Sources | Follow the session I'm viewing · Claude desktop app first · Accessibility status |

<br>

## Install

You need a MacBook Pro with a Touch Bar, the Claude desktop app, and Xcode (or the Xcode Command Line Tools: `xcode-select --install`).

```bash
git clone https://github.com/WuXu1/touchbar-claude.git
```

```bash
cd touchbar-claude
```

```bash
./install.sh --login
```

This builds the app, adds the Claude Code hooks to `~/.claude/settings.json` (a backup is saved next to it as `settings.json.claudebar-backup`), starts it, and has it start every time you log in. From then on it appears whenever Claude is running and goes away when Claude closes. Use `./install.sh` without `--login` if you'd rather start it yourself.

### Allow Accessibility (one time)

Touchbar Claude reads the Claude app's window (the status row, which session is open, the usage numbers) through macOS accessibility. The first time, macOS asks: open **System Settings → Privacy & Security → Accessibility** and turn on **Touchbar Claude**. Without it the bar still works, but falls back to the hooks' wording (which runs a second or two ahead of the app's own) and can't show plan usage.

If you have an Apple Development certificate (any Xcode sign-in gives you one), the build is signed with it, so you only allow it once. Without one, macOS may ask again after each rebuild.

### Terminal sessions and status lines

Claude Code in Terminal is still tracked by the hooks. If you want its context window and plan usage from a status line too, and you already have one, add this near the top of your status line script:

```bash
input=$(cat)
[ -x "$HOME/.claude/claudebar/claudebar-statusline.sh" ] && printf '%s' "$input" | "$HOME/.claude/claudebar/claudebar-statusline.sh"
```

<br>

## Everyday use

- **Switch pages:** swipe the bar either way
- **Open the session:** tap the Claude section. **Hide the bar:** tap it three times
- **Change anything above:** menu bar icon
- **Preview an animation:** menu bar icon → Preview animation
- **After changing the code:** `./install.sh --login` rebuilds and restarts it
- **Touch Bar goes dark?** macOS turns it off when the Mac has been idle for a bit; touch the keyboard or trackpad.

## Updating

```bash
cd touchbar-claude && git pull && ./install.sh --login
```

## Uninstall

```bash
./install.sh --uninstall
```

This removes the hooks, the status line, the login item and the app's files in `~/.claude/claudebar`. You can also turn Touchbar Claude off in Privacy & Security → Accessibility.

<br>

## How it works

- `hooks/claudebar-hook.sh` runs on Claude Code's hooks and writes each session's state to `~/.claude/claudebar/sessions`, stamped to the millisecond the hook starts. It also records the app hosting the session. It ignores headless `claude -p` runs and anything launched from opencode.
- `hooks/claudebar-statusline.sh` saves what Claude Code gives status lines (plan usage, context window) to `~/.claude/claudebar/status`. It prints nothing.
- The Claude app doesn't run hooks at the moment it changes its own display: its status row lags the hooks by a second or two. So for Claude app sessions the words come only from the app's accessibility notifications (`AXTitleChanged` on its status button, and on the window title when you switch session), never from the hooks.
- The Claude app keeps its own record of each session (`~/Library/Application Support/Claude/claude-code-sessions`): the moment your latest prompt was sent (where its timer starts counting) and when you last viewed each session. The bar reads those.
- The app (`Sources/`) reads those plus the session transcripts in `~/.claude/projects`. It makes no network requests.

| File | What's in it |
|---|---|
| `Sources/main.swift` | Touch Bar setup, pages and the slide between them, session tracking, the menu bar |
| `Sources/Mascot.swift` | The mascot, the live status line (cached text images, shine, transitions) |
| `Sources/AppEvents.swift` | Listens to the Claude app's accessibility notifications |
| `Sources/AppText.swift` | The Claude app's status row, with polling as a safety net |
| `Sources/AppUsage.swift` | Plan usage and the active-session count from the Claude app's window |
| `Sources/DesktopSessions.swift` | Which session is open, and when each prompt was sent |
| `Sources/Settings.swift` | Every menu bar setting, and the context window size |
| `Sources/SpinnerSheet.swift` | The Claude app's loading animation, recorded as frames |
| `Sources/Stats.swift` | The usage page |
| `Sources/Details.swift` | Long-press details, bars and the progress ring |
| `Sources/Presence.swift` | Notices when the Claude app or Claude Code starts and quits |

<br>

## License

Original [Touchbar Claude](https://github.com/nokzon/touchbar-claude) by [Janelle Tan](https://github.com/nokzon). Stats page and Claude app usage by [@SyedAliAsghar-512](https://github.com/SyedAliAsghar-512). Claude desktop edition by [@WuXu1](https://github.com/WuXu1). Released under the [MIT License](LICENSE).

If you share or build on this, please keep the copyright notice and link back to all of the above.
