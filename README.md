# Hybrid AI (`HybridAI v0.4.1`)

Automated Windows 11 setup, global AI policy sync, and single-menu control panel for a 3-tier Hybrid AI Coding Stack.

> **Pre-1.0 Release (`v0.4.1`):** Version stays below `1.0.0` while validating across different GPUs and machines. `v0.4.1` eliminates internal LM Studio (`[LMSInternal]` / `[MultiplexedLLMProvider]`) console log spam and prevents installer folder delete locks.

## Architecture (Models Preserved)

* **Tier 1 - Local Swarm (`local-swarm`):** `Qwen3.5 4B` (48K context shared by 4 scouts, up to 16K each, 8-bit cache, thinking off) - fast read-only search, large-file reads, log/test triage.
* **Tier 2 - Local Coder (`local-coder`):** `Ternary Bonsai 2.5 27B (Q2_0)` (16K context, 1 worker, 8-bit cache, thinking capped at 3,072 tokens) - scoped edits, boilerplate, refactors, first-pass diff review. *(Includes Plan B for standalone PrismML `llama-server` on `:1235` or fallback models.)*
* **Tier 3 - Frontier Overseer:** Choose **Gemini Pro** (Google Antigravity) **OR** **Claude** (Anthropic / Claude Code) via **T3 Code**.
* **Vision off on 16 GB cards:** setup offers to rename the two models' `mmproj` (image-reading) files to `.disabled`. This frees about 2.3 GB, so both models fit in fast GPU memory. Remove `.disabled` from the names to turn vision back on.
* **GPU memory on a 16 GB card:** about 14.3 GB with both models loaded and a normal desktop open. Slowdowns start near 14.9 GB, so close games and other GPU-heavy apps while the stack is running.
* **Trimmed OpenCode `build` agent:** setup turns off skills, image and video generation, automations, and code mode there, because T3 Code runs delegated local tasks on it. To get them back, delete `agents.build` from `%USERPROFILE%\.config\opencode\opencode.jsonc`.
* **Hardware Gate:** Enforces a **16 GB+ dedicated GPU VRAM** check at startup using 64-bit Windows Registry VRAM detection.

## Quick Start (One-Click Install)

1. Extract **`HybridAI v0.4.1.zip`** (or clone `https://github.com/TheJarrettHood/Hybrid-AI`).
2. Double-click **`CLICK_HERE_TO_INSTALL.bat`**.
3. Wait while it installs tools, validates your GPU, configures OpenCode + 4 subagents, installs global AI rules, and creates a single **`HybridAI`** Desktop Control Panel icon.
4. It pauses **only** when your login or GUI input is required:
   * Choosing **Gemini** or **Claude** and checking GPU drivers
   * Standard LM Studio one-time toggles (*Developer mode, discrete GPU only, ROCm/Vulkan GGUF runtime >= `b11556`, Auto-Evict OFF, Idle TTL 60 min*)
   * Per-model `Load` settings, only if setup cannot save them in LM Studio for you
   * Signing into Gemini (Google) or Claude (Anthropic) and enabling OpenCode inside T3 Code

> **Note on LM Studio Bionic:** Running LM Studio Bionic will **not** block the installer. The script simply warns you that GPU, Runtime, Server, and per-model `Load` setting changes must be made inside **standard LM Studio**.

## Automatic Global Policies & GitHub Rule Updates

You do **not** have to copy rule files into every coding project:

* **Global Gemini Rules:** `%USERPROFILE%\.gemini\AGENTS.md`
* **Global Claude Rules:** `%USERPROFILE%\.claude\CLAUDE.md`
* **Global OpenCode Rules & 4 Subagents:** `%USERPROFILE%\.config\opencode\AGENTS.md` (short rules for the local models, from `rules/WORKER.md`) and `agents\*.md`
* **Global Gitignore:** adds `.ai/` to your existing global ignore file, or creates `%USERPROFILE%\.gitignore_global` if you have none

HybridAI only updates the text between its `HYBRIDAI:BEGIN` and `HYBRIDAI:END` markers in those rules files. Put your own rules outside the markers and they are kept. Before any change, the old file is copied to `%USERPROFILE%\HybridAIStack\backups`.
