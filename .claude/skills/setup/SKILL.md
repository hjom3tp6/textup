---
name: setup
description: Guided install of textup on this Mac. Use when the user wants to install, set up, reinstall or repair textup.
allowed-tools: Bash(./scripts/doctor.sh), Bash(make -j3 install), Bash(./scripts/wait-accessibility.sh), Bash(~/.local/bin/textup status:*), Bash(~/.local/bin/textup run:*), Bash(~/.local/bin/textup config set hotkey:*), Bash(~/.local/bin/textup login-item:*), AskUserQuestion
---

Get the user from a fresh clone to a working translation with as few steps as possible. Talk in their language, one short line per step. Do the work yourself; ask only what is listed here. Run every command from the repo root, exactly as written, so it does not need extra approval.

Open with two short lines: what is about to happen, and that Claude can do every textup setting for them, now and later, so there is no config syntax to learn. The one thing only they can do is turn on Accessibility.

## 1. Check

Run `./scripts/doctor.sh`. Each line is `ok`, `missing` or `warn`.

Fix every `missing` line before going on, then run it again:
- `macos`, `chip`: cannot be fixed. Say so and stop.
- `swift`: ask, then run `xcode-select --install`. It opens a system dialog; tell the user to click Install and to tell you when it is done (it takes several minutes).
- `node`: ask, then `brew install node`. Without Homebrew, point to https://nodejs.org instead of installing Homebrew.
- `claude`: tell the user to type `! claude auth login --claudeai`.

If `claude` is a `warn`, tell the user what it means before installing.

## 2. Ask once

Skip this step when `config` says it exists: keep those settings.

Otherwise ask both questions in one AskUserQuestion call:
- Hotkey: `option+space` (default), `ctrl+shift+space`, or `shift+space` (say that it swallows spaces typed while Shift is held). If doctor printed a `hotkey` warning, name those apps and recommend `ctrl+shift+space`.
- Start at login: yes or no.

Say in the question text that both can be changed later just by asking Claude.

## 3. Install

Run `make -j3 install` (under a minute). It builds, installs `~/Applications/TextUp.app`, starts it, and links `~/.local/bin/textup`. macOS may show an Accessibility prompt now; the next step covers it.

Then apply the answers, only where they differ from the default:
- `~/.local/bin/textup config set hotkey KEY`
- `~/.local/bin/textup login-item on`
- the `config set node` command from a `node-path` warning, with `~/.local/bin/textup`

## 4. Accessibility

Tell the user first: System Settings opens, turn on **TextUp** under Privacy & Security → Accessibility. It lets textup read the selected text and paste the result back. Then run `./scripts/wait-accessibility.sh`; it returns as soon as access is granted.

If it times out, ask whether to wait again or skip. Skipping is fine: typing and copying still work. If TextUp is on in the list but still not granted, remove it from the list and add it again.

## 5. Try it

Run `~/.local/bin/textup run "今天天氣很好"` and show the result. If it fails, read `~/Library/Logs/textup.log` and fix the cause.

Then have the user try it: select text in any app, press the hotkey, press Enter to paste the result back.

## 6. Finish

Keep it short, but always cover these, the first one most prominently (first, in bold):
- **Claude can change every setting for you.** Open `claude` in this folder (give its full path) and say what you want in your own words. Give two or three example sentences they could type, such as "make the font bigger", "change the hotkey to ctrl+shift+space", "make translations more casual". Changes apply without restarting textup.
- The hotkey, and that Tab switches between translate and correct.
- **Tune the prompts**: each mode is a plain-text prompt in `~/.config/textup/modes/`. If translations are not to their taste (tone, terms to keep in English, formality), they can change it. Give one example that fits them, such as "keep technical terms in English".
- **Add their own modes**: any instruction can be a mode, such as a polite work email, a summary in three points, or a reply in Japanese. It shows up as another Tab.
- Prefer clicking? The menu bar icon → **Settings…** has the common settings, and modes can be dragged into order there.
- `make uninstall` removes it and keeps their settings.

Then ask in plain text, not with AskUserQuestion, whether they want to tune a prompt or add a mode now. If yes, do it, show the result of a `~/.local/bin/textup run -m MODE "..."` on a sample, and adjust until they like it:
- Tune: read `~/.config/textup/modes/NAME.md`, make the smallest edit that does it, and show what changed. The original is in `defaults/modes/` if they want it back.
- Add: `~/.local/bin/textup mode add NAME "PROMPT"`. NAME is short, such as `polite-en`.

If doctor warned about `path`, offer to add `export PATH="$HOME/.local/bin:$PATH"` to `~/.zprofile`; edit the file only after a yes.
