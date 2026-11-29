#!/usr/bin/env bash
# Toolchain layer. Runs as root INSIDE a full clone of an OS-layer template (Packer, 90xx),
# driven by bake-toolchain.sh through the guest agent. Installs the runtimes CI jobs use, in
# the places the setup-* actions look first, so a job downloads nothing it doesn't have to.
#
# Every download is verified: Node against SHASUMS256.txt, Go against go.dev's published
# sha256, Terraform and the AWS CLI against their vendors' GPG signatures (keys in ./keys).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=toolchain.env
. "$HERE/toolchain.env"

RUNNER_USER=runner
TOOLCACHE=/opt/hostedtoolcache
BROWSERS=/opt/ms-playwright
RUNNER_ENV=/opt/actions-runner/.env
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

log() { printf '[toolchain] %s\n' "$*"; }
fetch() { curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 --retry 3 -o "$2" "$1"; }

# Mark a tool-cache entry complete: actions/tool-cache ignores a version dir without it.
mark() { touch "$1.complete"; }

install -d -m 0755 "$TOOLCACHE" "$BROWSERS"

# --- Distro packages ----------------------------------------------------------
# From the Ubuntu archive (apt verifies the signatures). gcc + libc6-dev: without a
# C compiler Go turns cgo off, and `go test -race` refuses to run.
log "apt: $APT_PACKAGES"
export DEBIAN_FRONTEND=noninteractive
apt-get -o DPkg::Lock::Timeout=300 update -q
# shellcheck disable=SC2086 # word splitting is the point
apt-get -o DPkg::Lock::Timeout=300 install -y -q --no-install-recommends $APT_PACKAGES

# --- Node -------------------------------------------------------------------
for v in "$NODE_26" "$NODE_24"; do
  log "node $v"
  f="node-v$v-linux-x64.tar.xz"
  fetch "https://nodejs.org/dist/v$v/$f" "$WORK/$f"
  fetch "https://nodejs.org/dist/v$v/SHASUMS256.txt" "$WORK/node-$v.sums"
  (cd "$WORK" && grep " $f\$" "node-$v.sums" | sha256sum -c -)
  d="$TOOLCACHE/node/$v/x64"
  rm -rf "$d" && install -d "$d"
  tar -xJf "$WORK/$f" -C "$d" --strip-components=1
  mark "$d"
done
# Default node on PATH (and the npx used below).
ln -sf "$TOOLCACHE/node/$NODE_26/x64/bin/"{node,npm,npx} /usr/local/bin/

# --- Go ---------------------------------------------------------------------
fetch 'https://go.dev/dl/?mode=json&include=all' "$WORK/go.json"
for v in "$GO_127" "$GO_126"; do
  log "go $v"
  f="go$v.linux-amd64.tar.gz"
  sum=$(python3 -I -c '
import json,sys
for r in json.load(open(sys.argv[1])):
    for x in r["files"]:
        if x["filename"] == sys.argv[2]: print(x["sha256"]); sys.exit()
sys.exit("no published checksum for " + sys.argv[2])' "$WORK/go.json" "$f")
  fetch "https://go.dev/dl/$f" "$WORK/$f"
  echo "$sum  $WORK/$f" | sha256sum -c -
  d="$TOOLCACHE/go/$v/x64"
  rm -rf "$d" && install -d "$d"
  tar -xzf "$WORK/$f" -C "$d" --strip-components=1
  mark "$d"
done

# --- Terraform --------------------------------------------------------------
log "terraform $TERRAFORM"
base="https://releases.hashicorp.com/terraform/$TERRAFORM"
fetch "$base/terraform_${TERRAFORM}_linux_amd64.zip" "$WORK/tf.zip"
fetch "$base/terraform_${TERRAFORM}_SHA256SUMS" "$WORK/tf.sums"
fetch "$base/terraform_${TERRAFORM}_SHA256SUMS.sig" "$WORK/tf.sums.sig"
gpg --batch --dearmor -o "$WORK/hashicorp.gpg" < "$HERE/keys/hashicorp.asc"
gpgv --keyring "$WORK/hashicorp.gpg" "$WORK/tf.sums.sig" "$WORK/tf.sums"
(cd "$WORK" && grep "_linux_amd64.zip\$" tf.sums | sed 's/ terraform_.*/ tf.zip/' | sha256sum -c -)
# Tool-cache layout (terraform/<version>/x64 + .complete) plus a PATH symlink. NOTE: hashicorp/setup-terraform@v3
# does NOT consult the tool cache (tested 2026-11-29: it downloads and unzips every run), so the layout only
# matters to steps that call `terraform` directly. Fast setup-terraform runs come from the hc-cache proxy below.
d="$TOOLCACHE/terraform/$TERRAFORM/x64"
rm -rf "$d" && install -d "$d"
unzip -o -q "$WORK/tf.zip" terraform -d "$d"
chmod 0755 "$d/terraform"
mark "$d"
ln -sf "$d/terraform" /usr/local/bin/terraform

# --- AWS CLI v2 -------------------------------------------------------------
log "aws cli $AWSCLI"
fetch "https://awscli.amazonaws.com/awscli-exe-linux-x86_64-$AWSCLI.zip" "$WORK/aws.zip"
fetch "https://awscli.amazonaws.com/awscli-exe-linux-x86_64-$AWSCLI.zip.sig" "$WORK/aws.zip.sig"
gpg --batch --dearmor -o "$WORK/aws.gpg" < "$HERE/keys/aws-cli.asc"
gpgv --keyring "$WORK/aws.gpg" "$WORK/aws.zip.sig" "$WORK/aws.zip"
unzip -q "$WORK/aws.zip" -d "$WORK"
"$WORK/aws/install" --update --install-dir /usr/local/aws-cli --bin-dir /usr/local/bin

# --- Playwright browsers ----------------------------------------------------
# Chromium's OS libraries come from the OS layer (provision.sh); this adds the browser builds.
# Installs through the LAN npm cache (/etc/npmrc).
log "playwright $PLAYWRIGHT browsers"
PLAYWRIGHT_BROWSERS_PATH="$BROWSERS" HOME="$WORK" \
  npx -y "playwright@$PLAYWRIGHT" install chromium

# --- GitHub Actions runner ----------------------------------------------------
# The OS layer ships a runner too; this replaces its program files with the pinned release so a runner bump is
# an ordinary tagged deploy instead of a Packer rebuild. The checksum comes from the release notes (same
# approach as Go above): it catches a corrupt or truncated download, not a compromised release.
log "actions runner $RUNNER"
RUNNER_DIR=/opt/actions-runner
[ -f "$RUNNER_DIR/run.sh" ] || { echo "no runner in the OS layer at $RUNNER_DIR" >&2; exit 1; }
fetch "https://api.github.com/repos/actions/runner/releases/tags/v$RUNNER" "$WORK/runner-release.json"
sum=$(python3 -I -c '
import json, re, sys
body = json.load(open(sys.argv[1])).get("body") or ""
m = re.search(r"<!-- BEGIN SHA linux-x64 -->([0-9a-f]{64})<!-- END SHA linux-x64 -->", body)
if not m: sys.exit("no published linux-x64 checksum in the v" + sys.argv[2] + " release notes")
print(m[1])' "$WORK/runner-release.json" "$RUNNER")
f="actions-runner-linux-x64-$RUNNER.tar.gz"
fetch "https://github.com/actions/runner/releases/download/v$RUNNER/$f" "$WORK/$f"
echo "$sum  $WORK/$f" | sha256sum -c -
# Program files only: .env (npm cache, tool cache) and the systemd units live outside the tarball.
rm -rf "$RUNNER_DIR/bin" "$RUNNER_DIR/externals"
tar -xzf "$WORK/$f" -C "$RUNNER_DIR"
"$RUNNER_DIR/bin/installdependencies.sh" >/dev/null   # libraries the runner's .NET needs (apt, idempotent)
chown -R "$RUNNER_USER:$RUNNER_USER" "$RUNNER_DIR"
# As the runner user, never as root: the listener writes log files under _diag/, and root-owned ones there make the
# service crash at startup (the VM then powers off before taking a job).
got=$(runuser -u "$RUNNER_USER" -- "$RUNNER_DIR/bin/Runner.Listener" --version)
[ "$got" = "$RUNNER" ] || { echo "runner reports '$got', expected '$RUNNER'" >&2; exit 1; }

# --- LAN cache for releases.hashicorp.com ----------------------------------------
# The CA is name-constrained to releases.hashicorp.com (hc-cache/setup.sh). The hosts entry is NOT
# baked: the job-start hook adds it only while the proxy answers, so a proxy outage degrades to a
# direct download instead of failing jobs. Nothing here is visible to workflows, which keeps them
# identical on these runners and on GitHub-hosted ubuntu-latest.
log "hc-cache CA + job-start hook ($HC_CACHE_IP)"
install -m 0644 "$HERE/keys/hc-cache-ca.crt" /usr/local/share/ca-certificates/hc-cache-ca.crt
update-ca-certificates >/dev/null
install -m 0755 /dev/stdin /usr/local/sbin/hc-cache-hook.sh <<HOOK
#!/bin/sh
# ACTIONS_RUNNER_HOOK_JOB_STARTED: never fails the job.
TAG='# hc-cache'
if curl -fsS --max-time 2 -o /dev/null "http://$HC_CACHE_IP:8080/healthz" 2>/dev/null; then
  grep -q "\$TAG" /etc/hosts || echo "$HC_CACHE_IP releases.hashicorp.com \$TAG" | sudo -n tee -a /etc/hosts >/dev/null
else
  sudo -n sed -i "/\$TAG/d" /etc/hosts
fi
exit 0
HOOK

# --- Hand everything to the runner user -------------------------------------
chown -R "$RUNNER_USER:$RUNNER_USER" "$TOOLCACHE" "$BROWSERS"

# --- Runner environment -----------------------------------------------------
# The runner reads .env at startup and passes it to every step. Replace only our own block so the
# lines the OS layer wrote (the npm registry) stay.
log "runner .env"
sed -i '/^# >>> toolchain/,/^# <<< toolchain/d' "$RUNNER_ENV"
cat >> "$RUNNER_ENV" <<ENV
# >>> toolchain (bake-toolchain.sh)
AGENT_TOOLSDIRECTORY=$TOOLCACHE
RUNNER_TOOL_CACHE=$TOOLCACHE
PLAYWRIGHT_BROWSERS_PATH=$BROWSERS
RUNNER_EPHEMERAL_IMAGE=1
NODE_EXTRA_CA_CERTS=/usr/local/share/ca-certificates/hc-cache-ca.crt
ACTIONS_RUNNER_HOOK_JOB_STARTED=/usr/local/sbin/hc-cache-hook.sh
# <<< toolchain
ENV
chown "$RUNNER_USER:$RUNNER_USER" "$RUNNER_ENV"

# --- Report -----------------------------------------------------------------
log "installed:"
ls "$TOOLCACHE/node" "$TOOLCACHE/go" "$BROWSERS"
terraform version | head -1
aws --version
runuser -u "$RUNNER_USER" -- "$RUNNER_DIR/bin/Runner.Listener" --version | sed "s/^/actions runner /"
node --version
gcc --version | head -1
# Guard: the runner service runs as $RUNNER_USER and must be able to write everywhere under its directory.
chown -R "$RUNNER_USER:$RUNNER_USER" "$RUNNER_DIR"
stray=$(find "$RUNNER_DIR" ! -user "$RUNNER_USER" -print -quit)
[ -z "$stray" ] || { echo "not owned by $RUNNER_USER: $stray" >&2; exit 1; }
log "done"
