# CodeGraff on the Harness Leaderboard

The [Space](https://huggingface.co/spaces/harness-hub/harness-leaderboard)
runs its own evaluations. Start with a
[Community discussion](https://huggingface.co/spaces/harness-hub/harness-leaderboard/discussions/new)
to confirm the current review process and licensing. The
[manifest template](../../community/codegraff/manifest.template.json) describes
one headless run with the shipped prompt and native tools. The Space renders
the same configuration with different routing, effort and token limits.

## Run the local check

From the repository root, use Zig 0.17, Docker with Linux amd64 support and
`uv`. The build uses a separate prefix so the host CLI remains runnable.

```sh
zig build graff -Dtarget=x86_64-linux -Doptimize=ReleaseSafe -p zig-out/leaderboard
python3 -m unittest discover -s graff-evals/leaderboard
uv run --python 3.12 graff-evals/leaderboard/smoke.py --binary zig-out/leaderboard/bin/graff
```

The first run may download build dependencies, the Python environment and
container image. The trial runs as an unprivileged user with Docker networking
disabled. A loopback fixture checks credentials, model selection, reasoning
effort, context size, reply limit, task quoting, a real file write and its
result. Harbor validates the exported ATIF. No model account is needed. A pass
confirms the integration and gives no estimate of benchmark performance.

To exercise every active public model and effort, supply a **trusted checkout**
of the [Space source](https://huggingface.co/spaces/harness-hub/harness-leaderboard/tree/main).
Both scripts import Python from that checkout. Review it before using it.
The following revision was used for the initial integration.

```sh
SPACE="$PWD/.zig-cache/leaderboard-source"
GIT_LFS_SKIP_SMUDGE=1 git clone https://huggingface.co/spaces/harness-hub/harness-leaderboard "$SPACE"
git -C "$SPACE" checkout f2cc898bd7f57349ccec658a279f0f65c45f753f
uv run --python 3.12 graff-evals/leaderboard/smoke.py \
  --binary zig-out/leaderboard/bin/graff --space "$SPACE" --all-setups
```

This uses the Space's renderer and config with a local proxy. It mounts the
compiled executable at the release layout. It does not contact a real model,
download a release inside the sandbox or launch a paid evaluation.

## Runtime settings

- `GRAFF_ROUTER_CONFIG` selects an absolute JSON file instead of the workspace
  router. It must exist. The configuration uses `env_key` to name the
  credential variable. Never put a key in the file.
- `context_window` and `max_output_tokens` are optional positive integer token
  counts for the router's `default_model`. Output may equal the window.
  Explicit limits survive catalog refresh and apply only to that model.
- `GRAFF_REASONING_EFFORT` sets the initial level without changing user
  preferences. `reasoning_effort_only` selects the standard Chat Completions
  field and suppresses vendor-specific thinking switches on that router.
- `-p -- "$task"` passes literal task text, including leading dashes. One-shot
  mode permits file and shell actions. Run only in an isolated task sandbox.
- `GRAFF_ATIF_PATH` enables ATIF v1.7. Use a **new absolute file** in an
  existing directory. Each completed step replaces the file atomically.
  Task text, visible responses, tool arguments and results, reported chat
  token counts and embedded worker turns can appear there. Credentials can
  occur in arbitrary tool output. Use only synthetic credentials and public
  fixtures for shareable trials. Keep private workspaces, session data and
  traces out of the submission.

## Prepare a submission

1. Confirm that the evaluation operator can run the binary and publish
   results. The [license](../../LICENSE) includes additional terms for covered
   companies. Covered use requires a separate grant from both licensors.
   The Space checker currently rejects `LicenseRef-Codegraff`. Ask maintainers
   to review these terms and confirm the accepted submission route. Keep the
   license identifier accurate.
2. Use a stable public release containing these changes. Releases through
   `v0.302.74.115` lack the required settings and export. Set `TAG` to the
   exact new tag and `SPACE` to the reviewed checkout. Run the following
   from the repository root with a fresh output directory.

```sh
uv run --python 3.12 --with pyyaml graff-evals/leaderboard/prepare.py \
  --release "${TAG:?set the released tag}" --space "${SPACE:?set the Space checkout}" \
  --out "zig-out/submission/$TAG/community"
```

The script downloads the pinned Linux archive, verifies its checksum against
the published sums and available release digest, and checks the executable
and integration markers. It stages `community/codegraff/manifest.json` and
`logo.svg`. With `--space` it exits nonzero on any upstream error, including
license review. Review the generated pair and follow the maintainers'
instructions. Nothing here posts, publishes or spends evaluation credits.

For a packaging rehearsal, replace `--release "$TAG"` with `--local ARCHIVE`
and select a fresh output directory. Rehearsal manifests deliberately use
`local.invalid` and must stay local.
