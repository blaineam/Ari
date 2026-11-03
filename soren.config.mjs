// soren.config.mjs — QA suites for Ari.
//
// Run locally:   node ../../_shared/soren/soren.mjs run Ari
//                node ../../_shared/soren/soren.mjs run Ari unit
//                node ../../_shared/soren/soren.mjs doctor Ari
//
// Soren lives in _shared/soren and is pluggable per project via this file.
// See _shared/soren/docs/config.md for every field.
//
// LAYOUT NOTE: the git repo is NESTED — "Apps/Ari/Ari". Soren's discovery only
// scans one level (Apps/<Dir>/soren.config.mjs), so a one-line re-export shim
// lives at "Apps/Ari/soren.config.mjs" and points here. Because that shim makes
// the resolved config path the OUTER directory, `root` is pinned explicitly to
// this file's own directory rather than left to default.
//
// SIMULATOR NOTE: `OS=latest` is not decoration. This machine carries several
// iOS runtimes exposing identically-named devices; an unpinned `name=…`
// destination is ambiguous and can die with "Mach error -308" before a test runs.
//
// HERMETICITY: AriTests never reaches the real keychain (KeychainManager,
// GitCredentialStore and LocalAPITokenStore switch to in-memory stores inside an
// XCTest host) and the unit suite runs UNSIGNED on a simulator, so there is no
// iCloud container either. Never point these suites at a physical device: the
// AriTests host replaces the installed app.

import { fileURLToPath } from 'node:url';

const PROJECT = 'Ari.xcodeproj';
// ARI_SOREN_SIM overrides the iOS destination for one run — e.g.
// 'platform=iOS Simulator,id=<udid>' of a dedicated device — so a release gate
// never shares the named iPhone 17 Pro with another session's UI tests.
const IOS_SIM = process.env.ARI_SOREN_SIM || 'platform=iOS Simulator,name=iPhone 17 Pro,OS=latest';

// Xcode 16+ refuses to build an SPM macro or build-tool plugin it has not been told
// to trust, and no suite has anyone at a keyboard to click Trust: MLX brings
// MLXHuggingFaceMacros and SwiftTerm brings SwiftTermBuildInfoPlugin. Every other
// Ari lane already handles this — Xcode Cloud through ci_post_clone.sh's
// IDESkipMacroFingerprintValidation / IDESkipPackagePluginFingerprintValidatation
// defaults, local archives through local-ci-archive.sh, which passes these same two
// flags. Soren was the only one without them, so all four suites started dying in
// ~30s with "Plugin SwiftTermBuildInfoPlugin must be enabled before it can be used"
// the moment SwiftTerm landed in 7.1.6, and the release gate went quietly useless.
const TRUST_PLUGINS = ['-skipMacroValidation', '-skipPackagePluginValidation'];

export default {
  name: 'Ari',
  root: fileURLToPath(new URL('.', import.meta.url)),

  suites: {
    // ── The unit/integration suite (AriTests, ~1000 cases): encryption and the
    //    passphrase nil-vs-absent rule, conversation storage + migrations, the
    //    remote-dispatch queue on disk, remote tool approval, cross-device sync
    //    payloads, the local inference API (auth, peer gate, routes over
    //    loopback), Code Session workspace confinement / undo / memory, MCP over
    //    a stubbed transport, Fortress Mode, SigV4, provider clients, Tessera
    //    licensing, Photo/Film Studio stores, Spotlight, sensitive content, the
    //    watch relay protocol, App Intents.
    //
    //    Building the Ari scheme for iOS also compiles every embedded target —
    //    AriWatch, AriWatchWidgetExtension, AriControls, AriPhotoEditor — so a
    //    break in any of them fails this suite too.
    //
    //    CustomOpenAIEndpointLiveTests talk to a real endpoint and are excluded.
    //    MLX inference SIGABRTs in the simulator; nothing here loads a model.
    unit: {
      buildGroup: 'unit',   // one compile shared by unit, ui (same scheme, platform, signing)
      type: 'xcodebuild-test',
      project: PROJECT,
      scheme: 'Ari',
      destination: IOS_SIM,
      extraArgs: [
        ...TRUST_PLUGINS,
        '-only-testing:AriTests',
        '-skip-testing:AriTests/CustomOpenAIEndpointLiveTests',
        '-parallel-testing-enabled', 'NO',
      ],
      tags: ['migration'],
      // Ari's own targets only, as the ui suite does: the local Swift packages have suites of their own and only
      // sometimes appear in this report (whichever products the incremental build touched). On 2026-10-24 they did,
      // StableDiffusionKit (3,274 lines, 5%) and MLXDiffusionKit (1,680 lines, 0%), and pulled 75.1% down to 72.7%
      // with no change in Ari's own coverage.
      coverageExclude: [/^(StableDiffusionKit|MLXDiffusionKit|CheckpointKit)$/],
      // Line-coverage floor (Soren headline, Ari.app + extensions). Own code measured 75.1% on 2026-10-24
      // (109301/145618, 2796 tests; was 74.4% with MLXDiffusionKit counted on 2026-10-13, 40.9% on
      // 2026-10-11). Raise it as tests land.
      coverageFloor: 74,
      description: 'AriTests on the iOS simulator (unsigned, hermetic) + compiles watch/widget/extensions',
    },

    // ── The UI suite: sensitive-content covers (navigation, bypass, verify-age,
    //    gallery dismiss, conversation cover), conversation jump/scroll stability,
    //    launch smoke. Slow (~10 min), so tagged 'ui'.
    //    Unsigned is fine: the tests seed their own conversations in the
    //    simulator's container (ARI_TEST_SANDBOX=1) and never need iCloud.
    //    Two tests are non-strict XCTExpectFailure pending triage — see the
    //    comments in SensitiveGalleryBypassUITests / SensitiveGalleryVerifyAgeUITests.
    ui: {
      buildGroup: 'unit',   // one compile shared by unit, ui (same scheme, platform, signing)
      type: 'xcodebuild-test',
      project: PROJECT,
      scheme: 'Ari',
      destination: IOS_SIM,
      // AriUITestsLaunchTests is Xcode's template (launch + screenshot, no
      // assertions) with runsForEachTargetApplicationUIConfiguration — it
      // re-launches once per language × appearance × orientation, hundreds of
      // runs, which took the suite past an hour. testExample keeps a launch smoke.
      extraArgs: [...TRUST_PLUGINS, '-only-testing:AriUITests',
                  '-skip-testing:AriUITests/AriUITestsLaunchTests',
                  '-parallel-testing-enabled', 'NO'],
      tags: ['ui'],
      // The local Swift packages (StableDiffusionKit, MLXDiffusionKit, CheckpointKit) have suites of their own and
      // only sometimes appear in this run's coverage report (whichever products the incremental build touched), which
      // swung the figure between 18.3% and 17.8% with Ari's own code at 18.8% both times. Ari's own targets only.
      coverageExclude: [/^(StableDiffusionKit|MLXDiffusionKit|CheckpointKit)$/],
      coverageFloor: 18, // measured 18.3% on 2026-10-13; 18.6% on 2026-10-22 with the packages excluded
      description: 'AriUITests on the iOS simulator',
    },

    // ── The Mac: the Developer ID variant (Ari-Direct — Tessera licensing, the
    //    seatbelt-sandboxed Code Session shell, LSP, stdio MCP, the macOS
    //    AriPhotoEditor) compiled for macOS, unsigned. Build-only: running the
    //    AriTests host on this Mac would launch a second Ari on the owner's
    //    desktop, so macOS-only logic is covered by the cross-platform unit
    //    tests where it is cross-platform, and compile-checked here.
    'direct-build': {
      type: 'xcodebuild-test',
      action: 'build',
      platform: 'macos',
      project: PROJECT,
      scheme: 'Ari-Direct',
      destination: 'platform=macOS',
      // The scheme's Run action is Debug, which is NOT the Developer ID
      // variant: without this, `build` never compiles DIRECT_DISTRIBUTION code.
      extraArgs: [...TRUST_PLUGINS, '-configuration', 'Release-Direct', 'ARCHS=arm64'],
      description: 'Ari-Direct (Developer ID) macOS build, unsigned',
    },

    // ── The Mac App Store build: the same multiplatform `Ari` scheme compiled for
    //    macOS (no DIRECT_DISTRIBUTION — no Tessera gate). It ships from Xcode
    //    Cloud and nothing above compiles it: `unit` builds the scheme for iOS
    //    and `direct-build` builds the Release-Direct configuration.
    //    Build-only for the same reason as above.
    'mac-build': {
      type: 'xcodebuild-test',
      action: 'build',
      platform: 'macos',
      project: PROJECT,
      scheme: 'Ari',
      destination: 'platform=macOS',
      extraArgs: [...TRUST_PLUGINS],
      description: 'Ari (Mac App Store variant) macOS build, unsigned',
    },
  },

  // Conversation storage migrations (V1/V3 → per-file), the passphrase move to
  // the iCloud Keychain, and the dispatch queue's legacy-file fold-in all live
  // in the unit target.
  migration: ['unit'],

  release: { requireGreen: ['unit', 'ui', 'direct-build', 'mac-build'] },
};
