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
// SIMULATOR NOTE: the destination is resolved to a concrete device UDID, because
// neither half of `name=iPhone 17 Pro,OS=latest` survives this machine on its own.
// Several iOS runtimes expose identically-named devices, so an unpinned `name=…`
// is ambiguous and can die with "Mach error -308" before a test runs — but pinning
// `OS=latest` is just as fragile: installing iOS 27.1 and 27.2 moved "latest" to a
// runtime with no "iPhone 17 Pro" on it at all, and all four suites began failing
// in ~80s with "Unable to find a device matching the provided destination
// specifier". A UDID is ambiguous to nobody and cannot be moved by the next
// runtime install. See simDestination() below.
//
// HERMETICITY: AriTests never reaches the real keychain (KeychainManager,
// GitCredentialStore and LocalAPITokenStore switch to in-memory stores inside an
// XCTest host) and the unit suite runs UNSIGNED on a simulator, so there is no
// iCloud container either. Never point these suites at a physical device: the
// AriTests host replaces the installed app.

import { fileURLToPath } from 'node:url';

export default {
  name: 'Ari',
  root: fileURLToPath(new URL('.', import.meta.url)),

  // Every suite runs in the silent QA guest (never on the host): scripts/guest-suite.sh hands itself to gate-in-guest.
  // The unit and ui coverage floors (74% and 17%, Ari's own targets) are enforced by that script.
  suites: {
    unit: {
      type: 'cmd', cmd: './scripts/guest-suite.sh', args: ['unit'], tags: ['migration'],
      description: 'AriTests on the iOS simulator (in the guest)',
    },
    ui: {
      type: 'cmd', cmd: './scripts/guest-suite.sh', args: ['ui'], tags: ['ui'],
      description: 'AriUITests on the iOS simulator (in the guest)',
    },
    'direct-build': {
      type: 'cmd', cmd: './scripts/guest-suite.sh', args: ['direct-build'],
      description: 'Ari-Direct (Developer ID) macOS build, unsigned (in the guest)',
    },
    'mac-build': {
      type: 'cmd', cmd: './scripts/guest-suite.sh', args: ['mac-build'],
      description: 'Ari (Mac App Store variant) macOS build, unsigned (in the guest)',
    },
  },

  // Conversation storage migrations (V1/V3 → per-file), the passphrase move to
  // the iCloud Keychain, and the dispatch queue's legacy-file fold-in all live
  // in the unit target.
  migration: ['unit'],

  release: { requireGreen: ['unit', 'ui', 'direct-build', 'mac-build'] },
};
