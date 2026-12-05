# Temple's patches on Ghostty

`Scripts/build-ghostty.sh` applies every `*.patch` here, in name order, on top of
the pinned tag, and the engine's build stamp records each one by digest (ADR-026).
Drop a patch once the pinned tag carries it.

Patches are upstream commits, verbatim, with one exception:
`0001-temple-forward-program-status.patch` is Temple's own (ADR-052). It
answers the OSC 7501 support query and forwards program status reports to the
embedder, which upstream's app runtime doesn't do. Drop it when upstream does.

`0001-renderer-skip-updateFrame-when-surface-is-not-visible` was upstream
`14d9e600ac`, which v1.4.0 includes.
