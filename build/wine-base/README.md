# Wine base for the Steam accounts 2 snapshot

The snapshot was built with Wine from `willfaust/wine` branch `test/wine-208`
(commit 50475f5ea5b7), which is not public. The `wine` submodule here is pinned to the
closest public commit, `codex/wine-11.20-mobile` (da527a195b1d), and
`wine-11.22-madeira.patch` turns that checkout into the snapshot's exact Wine 11.22 tree
(checked: the patched tree's Git tree hash equals the snapshot's, a041645a7bf4).

`tools/build/apply-wine-base.sh` applies it. It is idempotent and is run by CI after every
Wine checkout, by `tools/build-ipa.sh` and by `tools/build/build-runtime-component.sh`.
