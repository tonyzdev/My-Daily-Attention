---
name: mda-inbox
description: Read the user's My Daily Attention (MDA) inbox — things they pasted on the Mac or sent from their phone (text, links such as 小红书/xhslink posts, screenshots) — and pick up the work. Use when the user says "看一下我 mda 里的…", "我刚从手机发的…", "inbox 里那个帖子/链接/截图", or otherwise refers to something they saved in MDA / 发到 Mac.
---

# MDA inbox

The user saves things into My Daily Attention (a macOS widget) from the Mac or from their phone ("发到 Mac" page), so they can act on them later at the computer. Your job: find the item they mean, open it, and continue the task they ask for.

## Read the inbox (read-only)

Use the helper next to this file (installed at `~/.claude/skills/mda-inbox/` by default; adjust the path if this skill lives elsewhere). It opens the database read-only. Never write to the MDA database.

```bash
~/.claude/skills/mda-inbox/mda-inbox.sh recent 15        # newest first
~/.claude/skills/mda-inbox/mda-inbox.sh search 小红书 AI  # all words must match (text, url, AI title/summary, line name)
~/.claude/skills/mda-inbox/mda-inbox.sh show <id>        # one item in full
```

Columns: `id`, `at` (local time), `source` (`phone` = sent from the phone, `paste` / `drop` / `typed` = on the Mac), `kind` (text / link / image), `line` (the work line MDA's AI filed it under), `title` (AI title), `content` (start of the text, URL or image path). `show` adds the AI `summary`, `next_step` and `intents`.

## Finding the item the user means

- "刚发的 / 刚才手机上那个" → `recent`, prefer `source = phone`, newest.
- A topic ("那个讲 AI 做 app 精致的帖子") → `search` with 1–2 key words; if nothing, `recent 40` and match by meaning yourself.
- Several plausible matches → list them briefly (time + title) and ask which one. One clear match → go ahead.

## Opening it

- **Image**: `image_path` is a local PNG/JPEG — read it with the Read tool.
- **Link**: phone shares often put the post title in front of the URL (`标题… https://xhslink.com/o/…`). Take the URL out of the text.
  - Sites that need login or render with JS (小红书 / xhslink, etc.): open it in a browser tool that uses the user's logged-in browser, if one is available.
  - Ordinary public pages: any web-fetch / page-reading tool.
- **Text**: the text itself is the content; it may be a note to self or a to-do.

Then do what the user asked with it (summarise, extract steps, try the idea in the current repo, …). Mention which inbox item you used (time + title) so they can tell it's the right one.

## Don't

- Don't modify, delete or mark anything in the MDA database (it is append-only and the App owns it).
- Don't paste long raw dumps of the inbox back to the user; give the few relevant rows.
