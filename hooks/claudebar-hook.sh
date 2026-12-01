#!/bin/sh
# Touchbar Claude hook: records what each Claude Code session is doing.
# Usage (from Claude Code hooks): claudebar-hook.sh idle|working|waiting|done|end
# Writes ~/.claude/claudebar/sessions/<session_id> as: state since workStart updated tool
# Must stay silent on stdout (UserPromptSubmit output would be added to the prompt).

state="$1"

# Only Claude itself: ignore headless `claude -p` / SDK runs and anything launched from opencode.
[ "${CLAUDE_CODE_ENTRYPOINT:-}" = "sdk-cli" ] && exit 0
case "${__CFBundleIdentifier:-}" in *[Oo]pen[Cc]ode*) exit 0 ;; esac
# The moment this hook started: row and turn times come from here, not from after the slow lookups below.
now_hi=$(perl -MTime::HiRes=time -e 'printf "%.3f", time' 2>/dev/null || date +%s)
dir="$HOME/.claude/claudebar/sessions"
mkdir -p "$dir" 2>/dev/null

input=$(cat)
field() { printf '%s' "$input" | plutil -extract "$1" raw -o - - 2>/dev/null || true; }
sid=$(field session_id)
case "$sid" in *"Could not extract"*) sid="" ;; esac
tool=$(field tool_name)
case "$tool" in *"Could not extract"*) tool="" ;; esac
tool=$(printf '%s' "$tool" | tr -cd 'A-Za-z0-9_.-')
[ -z "$sid" ] && sid=default
sid=$(printf '%s' "$sid" | tr -cd 'A-Za-z0-9_-')
f="$dir/$sid"

# Remember where this session's transcript lives (the app reads model + token usage from it).
meta="$HOME/.claude/claudebar/meta"
transcript=$(field transcript_path); case "$transcript" in *"Could not extract"*) transcript="" ;; esac
cwd=$(field cwd); case "$cwd" in *"Could not extract"*) cwd="" ;; esac
if [ -n "$transcript" ] && [ "$state" != "end" ]; then
  mkdir -p "$meta" 2>/dev/null
  # Lines 3-4: the app hosting this session (so tapping the bar can bring it forward).
  # Worked out once per session: bundle id the app passed down, and our ancestor pids.
  app=""; chain=""
  if [ -f "$meta/$sid" ]; then
    app=$(sed -n 3p "$meta/$sid"); chain=$(sed -n 4p "$meta/$sid")
  fi
  if [ -z "$chain" ]; then
    app=$(printf '%s' "${__CFBundleIdentifier:-}" | tr -cd 'A-Za-z0-9._-')
    p=$PPID; i=0
    while [ -n "$p" ] && [ "$p" -gt 1 ] 2>/dev/null && [ $i -lt 15 ]; do
      chain="$chain $p"
      p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
      i=$((i + 1))
    done
    chain=${chain# }
  fi
  # Lines 5-6: project and git branch. Read here because this runs inside Terminal or Claude, which
  # already have access to the folder; the app reading it could bring up a macOS permission prompt.
  project=${cwd##*/}; branch=""
  if [ -n "$cwd" ]; then
    { read -r top; read -r common; read -r ref; } <<GIT
$(unset GIT_DIR GIT_WORK_TREE; git -C "$cwd" rev-parse --show-toplevel --git-common-dir --symbolic-full-name HEAD 2>/dev/null)
GIT
    case "$top" in /*) project=${top##*/} ;; esac
    case "$common" in /*/.git) common=${common%/.git}; project=${common##*/} ;; esac   # worktree: name the main repository
    case "$ref" in refs/heads/*) branch=${ref#refs/heads/} ;; esac                     # otherwise not on a branch
  fi
  pcmds=""   # line 7 used to list slash commands; kept (empty) so the lines after it stay where they were
  # Line 8: how Claude Code was started (cli, claude-vscode, claude-desktop...), so the Touch Bar can
  # leave out terminal-only commands where there's no terminal (the VS Code panel, the Claude app).
  entry=$(printf '%s' "${CLAUDE_CODE_ENTRYPOINT:-}" | tr -cd 'A-Za-z0-9._-')
  printf '%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n' "$transcript" "$cwd" "$app" "$chain" "$project" "$branch" "${pcmds# }" "$entry" > "$meta/$sid"
fi

# What Claude is doing right now, for the Touch Bar's live line, worded like the Claude app's own status row:
# ~/.claude/claudebar/desc/<sid> = "tools-running\ntext". (The timer is the turn's, from the session file.)
descdir="$HOME/.claude/claudebar/desc"
event=$(field hook_event_name)
label() {
  case "$1" in
    "") echo "Thinking" ;;
    Bash|BashOutput|KillShell) echo "Running a command" ;;
    Edit|MultiEdit|Write|NotebookEdit) echo "Editing files" ;;
    Read) echo "Reading files" ;;
    Grep|Glob|LS) echo "Searching the code" ;;
    WebFetch|WebSearch) echo "Browsing the web" ;;
    Task|Agent) echo "Running a subagent" ;;
    TodoWrite) echo "Planning" ;;
    mcp__*) echo "Using a tool" ;;
    *) echo "$1" ;;
  esac
}
[ -f "$HOME/.claude/claudebar/debug" ] && echo "$now_hi $sid $event $tool" >> "$HOME/.claude/claudebar/hook.log"
# desc file: line 1 tools running, 2 the words, 3 when this row started (the app's row animations restart then),
# 4 when the turn started (the app's timer counts from there).
running=0; mount=$now_hi; turn=$now_hi
if [ -f "$descdir/$sid" ]; then
  running=$(sed -n 1p "$descdir/$sid" | tr -cd '0-9'); [ -z "$running" ] && running=0
  mount=$(sed -n 3p "$descdir/$sid"); [ -z "$mount" ] && mount=$now_hi
  turn=$(sed -n 4p "$descdir/$sid"); [ -z "$turn" ] && turn=$now_hi
fi
case "$event" in
  PreToolUse)
    running=$((running + 1))
    text=$(label "$tool")
    # The tool's own description (Bash, subagents) when it's the only thing running, as the Claude app does.
    if [ "$running" -le 1 ]; then
      case "$tool" in Bash|Task|Agent)
        d=$(field tool_input.description); case "$d" in *"Could not extract"*) d="" ;; esac
        d=$(printf '%s' "$d" | head -n1 | tr -d '\000-\037' | cut -c1-120)
        [ -n "$d" ] && text="$d" ;;
      esac
    fi
    mkdir -p "$descdir" 2>/dev/null
    printf '%s\n%s\n%s\n%s\n' "$running" "$text" "$now_hi" "$turn" > "$descdir/$sid"
    ;;
  PostToolUse)
    running=$((running - 1)); [ "$running" -lt 0 ] && running=0
    mkdir -p "$descdir" 2>/dev/null
    if [ "$running" -eq 0 ]; then printf '0\nThinking\n%s\n%s\n' "$now_hi" "$turn" > "$descdir/$sid"
    else printf '%s\n%s\n%s\n%s\n' "$running" "$(sed -n 2p "$descdir/$sid")" "$mount" "$turn" > "$descdir/$sid"; fi
    ;;
  UserPromptSubmit)
    mkdir -p "$descdir" 2>/dev/null
    printf '0\nThinking\n%s\n%s\n' "$now_hi" "$now_hi" > "$descdir/$sid"
    ;;
  Stop|SessionEnd|SessionStart) rm -f "$descdir/$sid" ;;
esac

if [ "$state" = "end" ]; then
  rm -f "$f" "$HOME/.claude/claudebar/meta/$sid"
  exit 0
fi

now=$(date +%s)
pstate=""; psince=$now; pwork=$now
if [ -f "$f" ]; then
  read -r pstate psince pwork _rest < "$f"
fi

since=$now; work=$now
case "$state" in
  working)
    if [ "$event" != "UserPromptSubmit" ] && { [ "$pstate" = "working" ] || [ "$pstate" = "waiting" ]; }; then work=$pwork; fi
    [ "$pstate" = "working" ] && since=$psince
    ;;
  waiting|done)
    if [ "$pstate" = "working" ] || [ "$pstate" = "waiting" ]; then work=$pwork; fi
    [ "$pstate" = "$state" ] && since=$psince
    ;;
esac

printf '%s %s %s %s %s\n' "$state" "$since" "$work" "$now" "$tool" > "$f.tmp" && mv -f "$f.tmp" "$f"
exit 0
