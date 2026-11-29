# runner-toolchain

The tools baked into our self-hosted GitHub Actions runner image: one pinned version per line in
[`toolchain/toolchain.env`](toolchain/toolchain.env), and [`toolchain/toolchain.sh`](toolchain/toolchain.sh), which
installs them (every download is checksum- or GPG-verified; vendor keys are in [`toolchain/keys`](toolchain/keys)).

## How a change reaches the runners

1. A change to `toolchain/` merges to `main`, usually a Renovate PR (one grouped PR a week; Terraform and
   Playwright get their own because they must match what our repos pin).
2. A maintainer cuts a **signed, annotated tag** named `toolchain-YYYY.MM.DD` when it should go live.
3. The runner host fetches tags over anonymous HTTPS, accepts only tags signed by a key it already trusts, builds
   and tests a new image from that tag's `toolchain/` directory, and switches over when idle.

Nothing here is applied until a trusted signature says so, and the host never pushes or stores credentials for
this repo.

## Layout

| Path | What |
|---|---|
| `toolchain/toolchain.env` | pinned versions, one per line, each with a `# renovate:` comment |
| `toolchain/toolchain.sh` | installs everything into the image, verifying every download |
| `toolchain/keys/` | vendor signing keys and the CA certificate for our HashiCorp download cache |
| `renovate.json` | Renovate rules for `toolchain.env` |
