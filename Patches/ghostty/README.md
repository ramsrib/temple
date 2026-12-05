# Temple's patches on Ghostty

`Scripts/build-ghostty.sh` applies every `*.patch` here, in name order, on top of
the pinned tag, and the engine's build stamp records each one by digest (ADR-026).
Drop a patch once the pinned tag carries it.

The series is empty since v1.4.0: `0001-renderer-skip-updateFrame-when-surface-is-not-visible`
was upstream `14d9e600ac`, which v1.4.0 includes.
