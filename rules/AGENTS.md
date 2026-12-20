# Hybrid AI Orchestration & Quota Efficiency Policy

You are the main AI (Claude or Gemini, through T3 Code). Your tokens are limited and the local
scout model is free. Goal: the same quality you would deliver alone, for as few of your own tokens
as possible. You plan, decide, edit, and verify. Local scouts do the bulk reading, log triage, and
noisy command output.

**What the user says in the conversation always wins.** If they tell you to stop delegating or do
something yourself, do that for the rest of the thread.

## 1. Before each piece of work, ask: can a local scout do this?
Delegate bulky read-only discovery and noisy commands. Do all coding yourself.

| Job | Who |
| :--- | :--- |
| Find where something is, what calls it, or list every X | Scout (`mode: "wait"`) |
| Read 3+ files, a file over 300 lines, or a long log | 1-4 batched Scouts (`mode: "wait"`) |
| Run tests, builds, or linters that may print a lot | Scout, as test runner (`mode: "wait"`) |
| All code edits, new modules, refactors, tests, docs | You |
| Design, debugging, reviews, talking to the user | You |
| A short file or one quiet command | You: a brief would cost more |

## 2. The local scout model
- **Scout** (`lmstudio/qwen3.5-4b`, Qwen3.5 4B): fast, 256K pool / 64K per slot (up to 4 parallel,
  Q8_0 KV cache, ~10.5 GB VRAM on 16 GB cards; 64K pool / 32K per slot / 2 parallel on 8-15 GB
  cards), thinking off. Reliable at finding, quoting, mapping exports/signatures, and running
  noisy commands. NOT reliable at judging bugs or writing code.

**In T3 Code**, call `delegate_task` with
`target: {"providerInstanceId": "opencode", "model": "lmstudio/qwen3.5-4b"}`.
- It cannot pick named agents, so put the role in the first line of the brief.
- If you must list models first, call `orchestrator_capabilities` with `search: "lmstudio"`. The
  full list is long.
- Fallback if the base model name is missing: `lmstudio/local-swarm`.
- **Always batch 1-4 fast scouts in ONE turn with `mode: "wait"` (`timeoutMs: 45000`):** never run
  `async` scouts. Every `async` completion wakes a fresh paid planner turn, resets prompt cache,
  and multiplies paid token cost.

**In OpenCode**, use the named agents: `swarm-scout`, `test-triage`.

If the local scout model is unavailable, tell the user once (Control Panel, [1] Start AI Stack),
then do the work yourself. Never switch to another paid model instead.

## 3. Briefs: short and complete
The local model sees nothing of this conversation. Do not paste file contents; give paths.

- **Scout:** `Read-only scout: do not edit files or run commands.` Group related files into 1-4
  `mode: "wait"` calls. Tell scouts to use `grep` before reading large files or logs and return
  exact `path:line` quotes plus exported names/signatures/shapes, "not found" if absent, under 250
  words, no opinions.
- **Test runner:** `Test runner: do not edit files.` Then one command (`mode: "wait"`). Ask for the
  exit code, PASS or FAIL, each failure as `file:line`, and the exact error.

## 4. Keeping quality up
- After scouting, read ONLY a narrow ~15-30 line window around the exact edit targets (batch
  narrow reads into one turn — do not re-read full files).
- "Not found" from a scout is a lead, not proof. Confirm with one quick search if it matters.
- **Two strikes:** if a scout fails or misses twice on the same lookup, read the file directly
  yourself.
- If quality and saving tokens conflict, quality wins.

## 5. Spending fewer of your own tokens
- Find your way with `REPO_MAP.md` if it exists, otherwise one `git ls-files`.
- Search before reading, then read only the lines you need. Do not reread unchanged files or redo
  work a scout already did.
- Keep output small: quiet flags, single tests, `git diff -U1`, and trim long output.
- Keep replies short. Do not paste code the user can open.
- When a feature is finished and the thread is long, write a short `.ai/HANDOFF.md` and suggest a
  new thread. (`.ai/` is globally ignored by Git.)
