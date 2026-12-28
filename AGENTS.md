# Repository contract

V340L-Enablement covers Windows driver preparation and device, operator and
transfer verification for the AMD Radeon Pro V340L. It is also the home of
cross-device work, described below. It is not an inference runtime.

## Rules

- Scripts never install or sign drivers, change boot or test-signing policy,
  or reboot. Driver installation stays an explicit operator action.
- Use explicit executable paths; do not rely on PATH.
- Report measured values with their conditions. A transfer rate states whether
  it counts one leg or both.
- The shared host aperture is a hairpin through host memory, not a
  peer-to-peer link between dies. Describe it that way.
- Multi-device tests order work on the GPUs (fences, queue waits). A host wait
  is allowed only once, after all GPU work, for diagnostic readback.
- Work is done when it is committed and pushed. Commit and push as you go. A
  file in a chat, a zip or a local folder doesn't count, and Scott doesn't carry
  files between agents. If you can't push, say so at once and name what is
  unpushed. Don't call it finished.
- Anything built from something else says how: the source and its exact version,
  the SHA-256 of what went in and what came out, and a script here that makes it
  again. A new agent should be able to pull, run one command and get the same
  result.
- Generated output goes to `output/` and is not committed. Neither are weights,
  pictures or recordings. Commit the script that fetches or makes them, with the
  SHA-256 to check.
- Before every commit, stage the files and run `./Verify.ps1 -FilesOnly`. It
  fails on weights, pictures, video and face-swap names. GitHub runs it too, but
  only after a push, when the file is already public.

## Cross-device work

For now, cross-device work lives only in this repository: Direct3D 12 between
adapters, and WinUSB between a PC and attached devices. Nothing here uses
WinUSB yet. The work is meant to move into PSC and PowerML later, when Scott
says so. Until then, don't start that move or a second copy elsewhere.

Documentation and recorded results live at
https://learn.mansfieldplumbing.dev/V340L-Enablement/.