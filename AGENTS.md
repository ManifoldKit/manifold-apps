# manifold-apps — guide for AI coding assistants

Two native SwiftUI targets implement the flagship **Manifold** reference app:
`Manifold` for iOS 26+ and `ManifoldMac` for macOS 26+. Both consume ManifoldKit by
published tag (`https://github.com/ManifoldKit/ManifoldKit`, pinned
`upToNextMinor` from a released version — see `project.yml`). Core
ManifoldKit conventions (bootstrap recipe, sending messages, theming, tool
calling, concurrency rules) live in ManifoldKit's own `AGENTS.md` — this file
covers only what's specific to manifold-apps.

## Product direction

ManifoldKit and its companion packages are the product; these applications are
executable documentation. A future **Manifold Studio** will be a dedicated
SwiftPM server daemon plus browser workbench for advanced public ManifoldKit,
companion, benchmark, and external `manifold-eval` surfaces. It is not the
current macOS SwiftUI target, a second inference implementation, or an eval
authority. See `docs/plans/manifold-and-studio.md` for the accepted boundaries,
spike evidence, upstream prerequisites, and staged backlog.

## Layout

- `Mobile/` — the `Manifold` iOS app target (`ManifoldApp.swift`).
- `Mac/` — the `ManifoldMac` macOS app target (`ManifoldMacApp.swift`).
- `Shared/` — code shared by both targets: `App/` (the `AppEnvironment`
  composition root, the `AppFeature` protocol seam, `RootView`, per-platform
  feature registries), `Features/` (one stub directory per feature — later
  workers replace only a stub's `install(into:)`/`makeView(env:)`),
  `Support/` (launch-argument parsing, the ported-but-not-yet-wired
  `InboundPayload`/`PendingSharePayload` types), `DesignSystem/` (minimal
  spacing/typography tokens).
- `project.yml` — XcodeGen spec. The generated `Manifold.xcodeproj` is
  **gitignored** (basechat precedent) — regenerate with `make generate`
  whenever `project.yml`, target sources, or dependencies change.
- `docs/plans/manifold-and-studio.md` — accepted product definition, target
  architecture, spike findings, dependency order, and issue-ready backlog.

## Build & test

```bash
make generate   # xcodegen generate
make build      # builds both schemes (iOS Simulator + macOS), CODE_SIGNING_ALLOWED=NO
make test       # runs the complete Manifold + ManifoldMac UI-test targets
make device-test IOS_DEVICE_ID=... DEVELOPMENT_TEAM=... # real Foundation physical gate
make clean      # removes the generated project + build artifacts
```

No `-derivedDataPath` flag — default DerivedData lives outside the repo
deliberately; pointing it in-repo causes a package-resolution wedge (see
ManifoldKit's `scripts/clean-build.sh` history, #2475).

`IOS_DESTINATION` defaults to `iPhone 17` (matches `ci.yml`'s destination)
but is overridable for hosts without that simulator installed (e.g. an
iPhone-18-generation-only Mac): `make test IOS_DESTINATION='platform=iOS
Simulator,name=iPhone 18 Pro'`.

For a UI regression that must relaunch the same store, launch with `--uitesting`
and a fresh UUID in `MANIFOLD_UI_TEST_STORE_ID`. Reuse that UUID only within the
test: it selects a separate app-temporary SwiftData directory and session
preferences, never the production store. Ordinary `--uitesting` remains
in-memory. An invalid UUID fails startup; the environment key is ignored
outside `--uitesting`. Do not claim relaunch persistence from an in-memory run.

The full UI suite belongs to `make test` and runs on the simulator/macOS. The
physical gate builds signed products once, runs exactly one real Foundation
turn against an isolated UI-test store, then inspects the xcresult to prove that
one required test passed on the requested iOS device. It exercises the
production inference service and backend registration, not production
persistence; the TestFlight checklist separately proves fresh-install behavior.
Do not add simulator-oriented UI tests to that device invocation: Xcode 27 beta
can freeze the iPadOS 27 compositor after repeated XCTest launches and prevent
the device-only evidence from running.

## Constraints specific to this repo

- **Published-tag pins only, floating within `upToNextMinor`.** No
  `.package(path:)`, no local package symlink, no branch/main pin. The
  generated project is gitignored, so there is no `Package.resolved` to lock
  either — pins float on purpose; if you need an unreleased ManifoldKit API,
  report the gap rather than repointing at a branch.
- **Draft PRs show a red `test` / `macos` check by design.** The shared
  `swift-ci.yml` workflow (ManifoldKit/.github) fails drafts fast (a skipped
  required check otherwise counts as passing branch protection — the hazard
  that let manifold-llama#153 merge unverified). Not a bug; mark the PR
  ready to get a real verdict.
- **Never point DerivedData inside this repo.** A local package checkout
  (there is none here) plus an in-repo DerivedData path is what produces the
  "Resolve Package Graph" infinite loop documented across the ManifoldKit
  estate — `make build` deliberately omits `-derivedDataPath` for
  this reason.
- **Generated project is not committed.** `Manifold.xcodeproj/`,
  `DerivedData/`, `.build/`, and `Package.resolved` are all gitignored —
  regenerate locally with `make generate` after any `project.yml` change; CI
  regenerates it fresh on every run.
- **Mac shader staging happens before the app signature.** The Mac post-build
  phase signs the embedded source and stages byte-identical copies. Keep its
  real-Metal packaging regressions in both `make test` and the Mac UI-test
  target's pre-build phase, so hosted CI exercises the same guard.
- **A missing optional Metal toolchain fails before app compilation.** If
  `MLXMetallibPlugin` reports that the Metal toolchain is unavailable, reproduce
  against the unchanged baseline, then install the Xcode component with
  `xcodebuild -downloadComponent MetalToolchain`. That repaired the failure on
  Xcode 26.6; the subsequent full iOS and macOS build is the authoritative
  proof.
