# Security

Please report a security problem privately, not in a public issue: open the
repository's **Security** tab and choose **Report a vulnerability**
(<https://github.com/ramsrib/temple/security/advisories/new>).

Say what you found, how to reproduce it, and which version of Temple you
ran (Temple → About Temple). You'll get a reply there; a fix ships in a new
release, and the advisory is published once it is out.

Only the latest release is supported.

## Verifying a download

Releases are built, signed and notarized by this repository's release
workflow. Releases published after 2026-12-15 cannot be changed afterwards,
and GitHub can check that a DMG you downloaded is the one it published:

```sh
gh release verify-asset vX.Y.Z Temple-vX.Y.Z-arm64.dmg -R ramsrib/temple
```
