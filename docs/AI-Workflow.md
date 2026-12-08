![image](https://raw.githubusercontent.com/Splitgate-Architects/Splitgate-Mods/refs/heads/master/assets/github_cover_small.png)

# AI-Assisted Modding Workflow

Splitgate Reborn (`Splitgate-Mods`) is developed using AI coding assistants alongside strict Unreal Engine 5 verification. This page explains **why AI agents fail on custom UE5 builds without grounding**, which **3 data sources** keep them accurate, and how our **Blueprint-First Workflow** works.

---

## 1. Why AI Hallucinates Without Context

Out of the box, an AI model knows generic Unreal Engine 5 C++ and Lua patterns — **not** `PortalWars2` internals. Without real game data, models routinely hallucinate:
- **Wrong class & property names:** Splitgate 2 uses custom prefixes (`UGF1047*`, `UCF1047*`, `UOF1047*`, `UPortalWars*`) and Blueprint widget hierarchies (`WBP_*`, `SBP_*`) that cannot be guessed from vanilla UE5.
- **Engine traps:** Stock UE4SS hooks (`LoadMap`, `BeginPlay`, native `RegisterHook`) crash or fail on `PortalWars2` due to encrypted `UFunction::Func` pointers and shifted VTables.
- **Performance regressions:** Guessing `FindAllOf` inside a loop or writing large JSON files mid-combat causes immediate 30-FPS stutters on the GameThread.

---

## 2. The 3 Ground-Truth Data Sources

To eliminate guesswork, every non-trivial feature is grounded in three real artifacts:

1. **UE4SS `CXXHeaderDump` (C++ Classes, Properties & Functions)**
   - Generated directly from the running game via UE4SS (`ue4ss/CXXHeaderDump/`).
   - Gives the AI exact `UCLASS` inheritance, property names/types, `UFunction` signatures, and component names before writing a single line of reflection code.
2. **FModel JSON Exports (Widgets, DataTables & Game Configs)**
   - Extracted locally from the game's `.pak` / IoStore containers using FModel (kept local and never committed to Git).
   - Reveals exact UMG widget trees (`SceneRoot -> Layer -> Widget`), button/text block names, `DefaultEngine` / `DefaultScalability` CVars, and map metadata.
3. **Live Runtime Snapshots (`/inspect <Mod>` & `/prof`)**
   - Every Reborn mod exposes `Core.RegisterInspect` and `Core.RecordEvent`.
   - Running `/inspect <Mod>` in-game dumps live object validity, resolved widget states, config values, and the last 30 blackbox events to JSON (`_inspect/inspect_<Mod>.json`), while `/prof` measures exact per-mod GameThread frame times (`ms/frame`).

---

## 3. The Blueprint-First Workflow (2-Phase Principle)

Instead of asking an AI to reverse-engineer UE5 internals and write code in one giant prompt, Splitgate Reborn splits every feature into **two distinct phases**:

### Phase A — Read-Only Reconnaissance & Blueprint
- **Goal:** Inspect headers, FModel widget/config JSONs, and `/inspect` snapshots **without modifying any code** (zero `.lua`, `.cpp`, or `.json` edits).
- **Output:** One structured **Blueprint** document containing:
  1. Verified class/property names, widget paths, or binary signatures.
  2. Clean architectural design (O(1) pointer caching, `Core.OnWorldTransition`, zero hot-loop disk I/O).
  3. A numbered step-by-step checklist (`- [ ] Step 1 ... - [ ] Step N`) with explicit **in-game test gates**.
- **Review:** Validate the plan and resolve design trade-offs before any code is written.

### Phase B — Phased Implementation & Live Verification
- **Fresh Context:** Start a clean chat pointing only to the rules (`Mod-Development` / Reborn Core standards) and the approved Blueprint — leaving raw header-search noise behind.
- **One Step at a Time:**
  1. Implement **only** the current checklist step.
  2. Check Reborn Core compliance (`RegisterCommand`, `RegisterReload`, `RegisterInspect`, `OnWorldTransition`) or compile native C++ cleanly (`/MT`, zero `.obj`/`.lib` leftovers).
  3. Test live in-game using **`F9`** reload, **`/inspect <Mod>`**, and **`/prof`**.
  4. Mark the step `[x]` in the Blueprint and move to the next step.

---

## Summary for Contributors

If you want to build or extend a Splitgate Reborn mod with AI assistance:
1. Dump `CXXHeaderDump` and inspect relevant UI/config JSONs locally first.
2. Follow the Reborn Core v2.1.0 rules in **[Mod Development](Mod-Development.md)**.
3. Write a small Blueprint first, execute one step at a time, and verify every step live with `/inspect` and `/prof`.
