# Nova Quiet Cinema Redesign Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Redesign Nova around compact Quiet Cinema presentation on iPhone/iPad and a focused cinematic tvOS experience without changing playback or data behavior.

**Architecture:** Centralize the platform-specific hero metrics and restrained visual tokens, then consume them in the shared Home, Library, and navigation surfaces. Keep the existing adaptive SwiftUI architecture and platform compilation branches; remove presentation-only dynamic accent and glass behavior from touched components.

**Tech Stack:** Swift 6, SwiftUI, XCTest, Xcode iOS/tvOS targets

**Spec:** `docs/superpowers/specs/2026-10-23-quiet-cinema-redesign.md`

## Global Constraints

- Preserve playback, detail navigation, queue management outside the hero, deep links, tab state, Dynamic Type, VoiceOver labels, Reduce Motion, and tvOS default focus.
- Keep all current data and persistence contracts unchanged.
- Add no package or runtime dependency.
- Use gradients only as artwork legibility scrims.
- Add no neon accents, floating glass cards, decorative blur panels, generated artwork, or ornamental effects.

## Review Focus

- Accessibility Dynamic Type must not make the compact hero clip its title or controls; the hero may grow only for accessibility sizes.
- tvOS default focus must still land on Play/Resume and every visible hero action must be unique.
- Empty viewing history must still produce a useful Home and Library header without artwork.
- Existing deep links and selected-tab state must retain their current destinations.
- Reduce Transparency and Reduce Motion must not expose unreadable content or mandatory animation.

---

### Task 1: Platform metrics and fixed visual tokens

**Files:**
- Modify: `Nova/App/PlatformCapabilities.swift`
- Modify: `Nova/App/Theme.swift`
- Modify: `Nova/Services/AccentManager.swift`
- Modify: `Tests/UIPresentationPolicyTests.swift`

**Interfaces:**
- Produces: `PlatformCapabilities.homeHeroHeight(for:)`, the existing `homeHeroHeight`, and fixed `Theme.Colors.accent`/`AccentManager.fallback` values used by later tasks.

- [ ] Add failing tests for iPhone, iPad, and Apple TV hero heights and the primary tab order.
- [ ] Run the focused tests and verify they fail because the explicit metrics interface does not exist.
- [ ] Add the explicit platform metric function, compact values, fixed accent token, and smaller shared radius scale.
- [ ] Remove obsolete artwork-derived accent implementation and comments while retaining the compatibility method as a fixed-accent reset.
- [ ] Run focused tests and verify they pass.

### Task 2: Home hero and content hierarchy

**Files:**
- Modify: `Nova/Components/AppleTVExperience.swift`
- Modify: `Nova/Components/FeaturedHero.swift`
- Modify: `Nova/Views/Home/HomeView.swift`

**Interfaces:**
- Consumes: Task 1 hero metrics and visual tokens.
- Produces: a two-action hero and Home sequence of hero, Continue Watching, then secondary discovery shelves.

- [ ] Add source-contract assertions that the active hero has exactly Play/Resume and More Info, with no accent derivation call.
- [ ] Run focused tests and verify the assertions fail against the current hero.
- [ ] Remove redundant tvOS hero queue/detail actions, decorative badge materials, and artwork-accent calls.
- [ ] Use restrained solid action styles and preserve tvOS default focus.
- [ ] Keep Continue Watching immediately after the hero and reduce handheld feed gaps.
- [ ] Run focused tests and Swift syntax checks.

### Task 3: Compact Library and native phone navigation

**Files:**
- Modify: `Nova/Views/Library/LibraryView.swift`
- Modify: `Nova/Views/RootView.swift`

**Interfaces:**
- Consumes: Task 1 visual tokens.
- Produces: compact Library heading/actions and a native flat phone tab surface with Library retained as a primary destination.

- [ ] Add source-contract assertions rejecting material-backed Library actions and rounded floating phone navigation.
- [ ] Run focused tests and verify they fail against the current surfaces.
- [ ] Shorten the Library artwork header, use system sans typography, flatten quick actions, and keep Continue Watching readily selectable.
- [ ] Replace the floating rounded phone bar with a safe-area-aligned opaque native bar and understated selected state.
- [ ] Run focused tests and Swift syntax checks.

### Task 4: Whole-project verification and knowledge record

**Files:**
- Modify only if verification exposes a defect in Tasks 1–3.
- Record: central ProjectKnowledge task report.

**Interfaces:**
- Consumes: Tasks 1–3 completed presentation contract.

- [ ] Run all relevant unit tests.
- [ ] Build the iOS target.
- [ ] Build the tvOS target.
- [ ] Inspect the final diff for visual-contract regressions and unrelated changes.
- [ ] Record actual changes, validation, and limitations in ProjectKnowledge, then sync and publish its generated references.
