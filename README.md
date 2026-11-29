# runner-toolchain

The tools baked into our self-hosted GitHub Actions runner image: one pinned version per line in
[`toolchain/toolchain.env`](toolchain/toolchain.env), and [`toolchain/toolchain.sh`](toolchain/toolchain.sh), which
installs them (every download is checksum- or GPG-verified; vendor keys are in [`toolchain/keys`](toolchain/keys)).

## Deploying a change

A merge to `main` changes nothing on the runners by itself. **A signed tag is the deploy request.**

1. **Merge** the change to `main` (usually Renovate's weekly PR; Terraform and Playwright come as separate PRs
   because they must match what our repos pin).
2. **Tag** the commit you want live, signed with the maintainer signing key, and push the tag:
   ```bash
   git switch main && git pull
   git tag -s toolchain-2026.12.06 -m "toolchain: node 26.14, aws-cli 2.43"
   git push origin toolchain-2026.12.06
   ```
   - Name tags `toolchain-YYYY.MM.DD`; add `.2`, `.3` for a second tag on the same day. Tags are ordered by
     version sort, and a tag that is not newer than the one already live is ignored.
   - It must be an **annotated, signed** tag (`-s`). Lightweight, unsigned and wrongly signed tags are ignored.
3. **Wait.** The runner host checks for new tags every 30 minutes. For a valid new tag it builds a fresh image from
   that tag's `toolchain/` directory, tests it on a throwaway VM, and switches the runners over once they are idle.
   If the build or the tests fail, the runners keep running the previous image; nothing is half-applied.

To go back to an older release, a maintainer forces an earlier tag on the host (`toolchain-reconcile --force-tag`).

### One-time maintainer setup (signing key)

Tags are signed with SSH signing, so no GPG is needed. Use a dedicated key, kept off the runners:

```bash
ssh-keygen -t ed25519 -C "toolchain tag signing" -f ~/.ssh/toolchain_signing
ssh-add --apple-use-keychain ~/.ssh/toolchain_signing     # macOS; plain `ssh-add` elsewhere
git config gpg.format ssh                                  # in this repo only, not --global
git config user.signingkey ~/.ssh/toolchain_signing.pub
```

The public key must be in the runner host's list of trusted signers; a tag signed by any other key is ignored.
The signature is checked by the host, not by GitHub, so a compromised GitHub account cannot deploy.

## Layout

| Path | What |
|---|---|
| `toolchain/toolchain.env` | pinned versions, one per line, each with a `# renovate:` comment |
| `toolchain/toolchain.sh` | installs everything into the image, verifying every download |
| `toolchain/keys/` | vendor signing keys and the CA certificate for our HashiCorp download cache |
| `renovate.json` | Renovate rules for `toolchain.env` |
