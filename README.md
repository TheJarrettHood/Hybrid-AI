# Hybrid AI (`HybridAI v0.4.0`)

Automated Windows 11 setup, global AI policy sync, and single-menu control panel for a 3-tier Hybrid AI Coding Stack.

> **Pre-1.0 Release (`v0.4.0`):** Version stays below `1.0.0` while validating across different GPUs and machines.

## Architecture (Models Preserved)

* **Tier 1 - Local Swarm (`local-swarm`):** `Qwen3.5 4B` (16K context, 4 concurrent scouts, Unified KV Cache) - fast read-only search, large-file reads, log/test triage.
* **Tier 2 - Local Coder (`local-coder`):** `Ternary Bonsai 2.5 27B (Q2_0)` (16K safe VRAM default, 1 concurrent worker, Flash Attention + KV Cache Quantization ON) - scoped edits, boilerplate, refactors, first-pass diff review. *(Includes Plan B for standalone PrismML `llama-server` on `:1235` or fallback models.)*
* **Tier 3 - Frontier Overseer:** Choose **Gemini Pro** (Google Antigravity) **OR** **Claude** (Anthropic / Claude Code) via **T3 Code**.
* **Hardware Gate:** Enforces a **16 GB+ dedicated GPU VRAM** check at startup using 64-bit Windows Registry VRAM detection.

## Quick Start (One-Click Install)

1. Extract **`HybridAI v0.4.0.zip`** (or clone `https://github.com/TheJarrettHood/Hybrid-AI`).
2. Double-click **`CLICK_HERE_TO_INSTALL.bat`**.
3. Wait while it installs tools, validates your GPU, configures OpenCode + 4 subagents, installs global AI rules, and creates a single **`HybridAI`** Desktop Control Panel icon.
4. It pauses **only** when your login or GUI input is required:
   * Choosing **Gemini** or **Claude** and checking GPU drivers
   * Standard LM Studio one-time toggles (*Developer mode, discrete GPU only, ROCm/Vulkan GGUF runtime >= `b11556`, Auto-Evict OFF, Idle TTL 60 min*)
   * Per-model `Load` settings **after** both models download (`Library -> My Models -> Actions gear icon -> Load sub-tab`)
   * Signing into Gemini (Google) or Claude (Anthropic) and enabling OpenCode inside T3 Code

> **Note on LM Studio Bionic:** Running LM Studio Bionic will **not** block the installer. The script simply warns you that GPU, Runtime, Server, and per-model `Load` setting changes must be made inside **standard LM Studio**.

## Automatic Global Policies & GitHub Rule Updates

You do **not** have to copy rule files into every coding project:

* **Global Gemini Rules:** `%USERPROFILE%\.gemini\AGENTS.md`
* **Global Claude Rules:** `%USERPROFILE%\.claude\CLAUDE.md`
* **Global OpenCode Rules & 4 Subagents:** `%USERPROFILE%\.config\opencode\AGENTS.md` and `agents\*.md`
* **Global Gitignore:** `%USERPROFILE%\.gitignore_global` (automatically ignores `.ai/` in every Git repo)

### Keeping This Installer & Rules in the Same Repo

`scripts/sync-ai-rules.ps1` **only** reads from `rules/` and `agents/` when syncing updates from `https://github.com/TheJarrettHood/Hybrid-AI`. Keeping the installer (`CLICK_HERE_TO_INSTALL.bat`, `scripts/`, `templates/`, `README.md`) in the same GitHub repository **never** breaks or pollutes global AI policies.

### Publishing / Updating the GitHub Repo (Repo Owner)

1. Double-click **`Publish-To-GitHub.bat`** once to create the public `TheJarrettHood/Hybrid-AI` repository and push everything.
2. Anytime you edit `rules/AGENTS.md` or `agents/*.md` on GitHub later, every PC running **HybridAI** pulls the updated rules automatically when clicking **[1] Start AI Stack** (or **[5] Sync AI Rules from GitHub Now**) in the Desktop Control Panel.
