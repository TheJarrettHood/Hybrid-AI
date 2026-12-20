# Hybrid AI (`HybridAI v0.4.1`)

Automated Windows 11 setup, global AI policy sync, and single-menu control panel for a 2-tier Hybrid AI Coding Stack.

> **Pre-1.0 Release (`v0.4.1`):** Version stays below `1.0.0` while validating across different GPUs and machines. `v0.4.1` eliminates internal LM Studio (`[LMSInternal]` / `[MultiplexedLLMProvider]`) console log spam and prevents installer folder delete locks.

## Architecture

* **Tier 1 - Local Scouts (`qwen3.5-4b`):** `Qwen3.5 4B` (256K pool shared by 4 parallel scouts @ 64K each with `Q8_0` cache on 16 GB+ cards, ~10.5 GB VRAM; 64K / 2 parallel @ 32K each on 8-15 GB cards; thinking off) - fast read-only search, large-file reads, log triage, and noisy test runs.
* **Tier 2 - Frontier Main AI:** Choose **Gemini Pro** (Google Antigravity) **OR** **Claude** (Anthropic / Claude Code) via **T3 Code**. Handles all planning, edits, debugging, and reviews directly in one warm context.
* **Vision off on smaller cards:** on cards under 12 GB, setup offers to rename the scout model's `mmproj` (image-reading) file to `.disabled`. Remove `.disabled` from the name to turn vision back on.
* **GPU memory on a 16 GB card:** about **10.5 GB dedicated / 0.6 GB shared** with all 4 parallel 64K scouts loaded (~5.4 GB headroom left for Windows and desktop apps).
* **Trimmed OpenCode config:** setup adds top-level `policies` to strip T3 MCP tools, skills, and unused tools from OpenCode's starting prompt, disables auto-compaction loops (`compaction.auto: false`), and sets `agents.build.steps: 25`. To get stripped tools back, edit `%USERPROFILE%\.config\opencode\opencode.jsonc`.
* **Hardware Gate:** Enforces an **8 GB+ dedicated GPU VRAM** check at startup using 64-bit Windows Registry VRAM detection.

## Quick Start (One-Click Install)

1. Extract **`HybridAI v0.4.1.zip`** (or clone `https://github.com/TheJarrettHood/Hybrid-AI`).
2. Double-click **`CLICK_HERE_TO_INSTALL.bat`**.
3. Wait while it installs tools, validates your GPU, configures OpenCode + 2 scout helpers, installs global AI rules, and creates a single **`HybridAI`** Desktop Control Panel icon.
4. It pauses **only** when your login or GUI input is required:
   * Choosing **Gemini** or **Claude** and checking GPU drivers
   * Standard LM Studio one-time toggles (*Developer mode, discrete GPU only, ROCm/CUDA/Vulkan GGUF runtime, Idle TTL 60 min*)
   * Per-model `Load` settings, only if setup cannot save them in LM Studio for you
   * Signing into Gemini (Google) or Claude (Anthropic) and enabling OpenCode inside T3 Code

> **Note on LM Studio Bionic:** Running LM Studio Bionic will **not** block the installer. The script simply warns you that GPU, Runtime, Server, and per-model `Load` setting changes must be made inside **standard LM Studio**.

## Automatic Global Policies & GitHub Rule Updates

You do **not** have to copy rule files into every coding project:

* **Global Gemini Rules:** `%USERPROFILE%\.gemini\AGENTS.md`
* **Global Claude Rules:** `%USERPROFILE%\.claude\CLAUDE.md`
* **Global OpenCode Rules & 2 Scout Helpers:** `%USERPROFILE%\.config\opencode\AGENTS.md` (short scout rules from `rules/WORKER.md`) and `agents\swarm-scout.md`, `agents\test-triage.md`
* **Global Gitignore:** adds `.ai/` to your existing global ignore file, or creates `%USERPROFILE%\.gitignore_global` if you have none

HybridAI only updates the text between its `HYBRIDAI:BEGIN` and `HYBRIDAI:END` markers in those rules files. Put your own rules outside the markers and they are kept. Before any change, the old file is copied to `%USERPROFILE%\HybridAIStack\backups`.
