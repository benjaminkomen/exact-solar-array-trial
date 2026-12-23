#!/usr/bin/env bash
# Idempotent web toolchain for Cursor cloud agents on Linux and macOS.
# The Exact commit comes from .exact-ref.
# Bun, Rust, Hermes, wasm-bindgen and Binaryen versions are read from that Exact checkout.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

log() { printf '==> %s %s\n' "$(date -u +%H:%M:%S)" "$*"; }

OS="$(uname -s)"

EXACT_REF="$(tr -d '[:space:]' < .exact-ref)"
if [[ ! "$EXACT_REF" =~ ^[0-9a-f]{40}$ ]]; then
  echo "Could not read a 40-character commit from .exact-ref (got '${EXACT_REF:-}')" >&2
  exit 1
fi

export EXACT_FEEDBACK=0

find_chrome() {
  local candidate
  if [[ -n "${CHROME:-}" && -x "$CHROME" ]]; then
    printf '%s\n' "$CHROME"
    return 0
  fi
  for candidate in \
    /usr/bin/google-chrome \
    /usr/bin/google-chrome-stable \
    /usr/local/bin/google-chrome \
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
    "${HOME}/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
    "/Applications/Chromium.app/Contents/MacOS/Chromium" \
    /usr/bin/chromium \
    /usr/bin/chromium-browser
  do
    if [[ -x "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

install_chrome() {
  if [[ "$OS" == "Linux" ]]; then
    log "installing Google Chrome"
    sudo install -d -m 0755 /usr/share/keyrings
    curl -fsSL https://dl.google.com/linux/linux_signing_key.pub | sudo gpg --dearmor -o /usr/share/keyrings/google-chrome.gpg
    echo "deb [arch=amd64 signed-by=/usr/share/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main" | sudo tee /etc/apt/sources.list.d/google-chrome.list >/dev/null
    sudo apt-get update
    sudo apt-get install -y google-chrome-stable
    return 0
  fi
  if [[ "$OS" == "Darwin" ]]; then
    if command -v brew >/dev/null 2>&1; then
      log "installing Google Chrome with Homebrew"
      brew install --cask google-chrome
      return 0
    fi
    echo "Google Chrome is required for the web tests. Install it from https://www.google.com/chrome/ or with Homebrew." >&2
    return 1
  fi
  echo "Unsupported OS for Chrome install: ${OS}" >&2
  return 1
}

if ! CHROME_BIN="$(find_chrome)"; then
  install_chrome
  CHROME_BIN="$(find_chrome)" || {
    echo "Google Chrome is still missing after the install attempt." >&2
    exit 1
  }
fi
export CHROME="$CHROME_BIN"

# Login shells on Linux cloud agents do not read ~/.bashrc.
if [[ "$OS" == "Linux" ]]; then
  sudo tee /etc/profile.d/exact-solar-trial.sh >/dev/null <<EOF
export EXACT_FEEDBACK=0
export CHROME=${CHROME_BIN}
EOF
  sudo chmod 644 /etc/profile.d/exact-solar-trial.sh
fi

need_pkg_config() {
  if command -v pkg-config >/dev/null 2>&1; then
    return 1
  fi
  if [[ "$OS" == "Linux" ]] && dpkg -s pkg-config >/dev/null 2>&1; then
    return 1
  fi
  return 0
}

if need_pkg_config; then
  log "installing pkg-config"
  if [[ "$OS" == "Linux" ]]; then
    sudo apt-get update
    sudo apt-get install -y pkg-config
  elif [[ "$OS" == "Darwin" ]]; then
    if ! command -v brew >/dev/null 2>&1; then
      echo "pkg-config is missing and Homebrew is not installed." >&2
      exit 1
    fi
    brew install pkg-config
  else
    echo "pkg-config is missing on ${OS}." >&2
    exit 1
  fi
fi

PARENT="$(cd "$ROOT/.." && pwd -P)"
PARENT="${PARENT%/}"
EXACT="${PARENT}/exact"
log "Exact checkout ${EXACT} @ ${EXACT_REF}"
if [[ ! -d "$EXACT" ]]; then
  if ! mkdir -p "$EXACT" 2>/dev/null; then
    sudo mkdir -p "$EXACT"
    sudo chown "$(id -u):$(id -g)" "$EXACT"
  fi
fi
# A restored CI cache may already hold target/ and node_modules/ there.
if [[ -e "$EXACT" && ! -d "$EXACT/.git" && -n "$(ls -A "$EXACT" 2>/dev/null | grep -v -x -e target -e node_modules || true)" ]]; then
  echo "Refusing to replace ${EXACT}: it exists and is not a git checkout" >&2
  exit 1
fi
if [[ ! -d "$EXACT/.git" ]]; then
  git -C "$EXACT" init -q
  git -C "$EXACT" remote add origin https://github.com/expo/exact.git
fi
if [[ "$(git -C "$EXACT" rev-parse HEAD 2>/dev/null || true)" != "$EXACT_REF" ]]; then
  log "fetching Exact ${EXACT_REF}"
  git -C "$EXACT" fetch --depth 1 origin "$EXACT_REF"
  git -C "$EXACT" -c advice.detachedHead=false checkout --force --detach FETCH_HEAD
fi
if [[ "$(git -C "$EXACT" rev-parse HEAD)" != "$EXACT_REF" ]]; then
  echo "Exact checkout is $(git -C "$EXACT" rev-parse HEAD), wanted ${EXACT_REF}" >&2
  exit 1
fi
bash "$ROOT/scripts/normalize-mtimes.sh" "$EXACT"

# The Bun version is Exact's own pin (packageManager in its package.json).
BUN_VERSION="$(sed -n -E 's/.*"packageManager"[[:space:]]*:[[:space:]]*"bun@([0-9]+\.[0-9]+\.[0-9]+)".*/\1/p' "$EXACT/package.json" | head -n 1)"
if [[ -z "$BUN_VERSION" ]]; then
  echo "Could not read the Bun version from ${EXACT}/package.json (packageManager)" >&2
  exit 1
fi
BUN_HOME="${HOME}/.bun-${BUN_VERSION}"
if [[ ! -x "${BUN_HOME}/bin/bun" ]] || [[ "$("${BUN_HOME}/bin/bun" --version)" != "$BUN_VERSION" ]]; then
  log "installing Bun ${BUN_VERSION}"
  curl -fsSL https://bun.sh/install | BUN_INSTALL="$BUN_HOME" bash -s "bun-v${BUN_VERSION}"
fi
if [[ -d /usr/local/bin ]]; then
  if [[ -w /usr/local/bin ]]; then
    ln -sfn "${BUN_HOME}/bin/bun" /usr/local/bin/bun
  else
    sudo ln -sfn "${BUN_HOME}/bin/bun" /usr/local/bin/bun
  fi
fi
export PATH="${BUN_HOME}/bin:${PATH}"
hash -r

if [[ ! -d "$EXACT/node_modules" ]]; then
  log "bun install in Exact"
  (cd "$EXACT" && bun install --frozen-lockfile)
else
  log "Exact node_modules present; refreshing lockfile install"
  (cd "$EXACT" && bun install --frozen-lockfile)
fi

log "Rust toolchains from the Exact checkout"
bun -e '
  const exact = process.argv[1];
  const toolchain = Bun.TOML.parse(await Bun.file(`${exact}/rust-toolchain.toml`).text()).toolchain;
  const marker = "export const WEB_TOOLCHAIN = ";
  // The pin lives in scripts/cargo-check.mjs and is re-exported from scripts/app.mjs.
  let nightly = "";
  for (const file of ["scripts/cargo-check.mjs", "scripts/app.mjs"]) {
    const app = await Bun.file(`${exact}/${file}`).text();
    const at = app.indexOf(marker);
    if (at < 0) continue;
    const quote = app[at + marker.length];
    const end = app.indexOf(quote + ";", at + marker.length + 1);
    nightly = app.slice(at + marker.length + 1, end);
    if (nightly) break;
  }
  if (!nightly) throw new Error("WEB_TOOLCHAIN missing from scripts/cargo-check.mjs and scripts/app.mjs");
  const stable = [
    "toolchain", "install", toolchain.channel, "--profile", toolchain.profile ?? "minimal",
    ...(toolchain.components ?? []).flatMap((c) => ["--component", c]),
    ...(toolchain.targets ?? []).flatMap((t) => ["--target", t]),
  ];
  const night = ["toolchain", "install", nightly, "--profile", "minimal", "--component", "rust-src", "--component", "llvm-tools", "--component", "clippy", "--target", "wasm32-unknown-unknown"];
  for (const args of [stable, night]) {
    const result = Bun.spawnSync(["rustup", ...args], { stdout: "inherit", stderr: "inherit" });
    if (result.exitCode !== 0) process.exit(result.exitCode ?? 1);
  }
  const sysroot = Bun.spawnSync(["rustc", `+${nightly}`, "--print", "sysroot"], { stdout: "pipe", stderr: "inherit" });
  if (sysroot.exitCode !== 0) process.exit(sysroot.exitCode ?? 1);
  const library = `${sysroot.stdout.toString().trim()}/lib/rustlib/src/rust/library/Cargo.toml`;
  const fetched = Bun.spawnSync(["cargo", `+${nightly}`, "fetch", "--locked", "--manifest-path", library], { stdout: "inherit", stderr: "inherit" });
  if (fetched.exitCode !== 0) process.exit(fetched.exitCode ?? 1);
' "$EXACT"

log "wasm-bindgen"
bun -e '
  const exact = process.argv[1];
  const pin = Bun.TOML.parse(await Bun.file(`${exact}/rust-toolchain.toml`).text()).toolchain.channel;
  const workspace = Bun.TOML.parse(await Bun.file(`${exact}/game/Cargo.toml`).text()).workspace;
  const raw = workspace?.metadata?.["sdk-dependencies"]?.["wasm-bindgen"]
    ?? workspace?.dependencies?.["wasm-bindgen"];
  if (typeof raw !== "string") throw new Error("wasm-bindgen pin missing");
  const version = raw.replace(/^=/, "");
  const located = Bun.spawnSync(["bash", "-lc", "command -v wasm-bindgen"], { stdout: "pipe" });
  if (located.exitCode === 0) {
    const have = Bun.spawnSync(["wasm-bindgen", "--version"], { stdout: "pipe" });
    if (have.exitCode === 0 && have.stdout.toString().trim() === `wasm-bindgen ${version}`) {
      console.log(`wasm-bindgen ${version} already installed`);
      process.exit(0);
    }
  }
  const result = Bun.spawnSync(["cargo", `+${pin}`, "install", "wasm-bindgen-cli", "--version", version, "--locked", "--force"], { stdout: "inherit", stderr: "inherit" });
  process.exit(result.exitCode ?? 1);
' "$EXACT"

log "Binaryen"
bun -e '
  import { createHash } from "node:crypto";
  import { spawnSync } from "node:child_process";
  import { mkdtempSync, readFileSync, rmSync, mkdirSync } from "node:fs";
  import { tmpdir, homedir } from "node:os";
  import { resolve } from "node:path";
  const exact = process.argv[1];
  const source = await Bun.file(`${exact}/host/web/stages.mjs`).text();
  const marker = "export const BINARYEN = ";
  const at = source.indexOf(marker);
  if (at < 0) throw new Error("BINARYEN pin missing");
  const quote = source[at + marker.length];
  const end = source.indexOf(quote + ";", at + marker.length + 1);
  const pinned = source.slice(at + marker.length + 1, end);
  if (!pinned) throw new Error("BINARYEN pin missing");
  const tag = pinned.replace(" ", "_");
  const platform = process.platform === "linux" ? "linux" : process.platform === "darwin" ? "macos" : null;
  const cpu = process.arch === "x64" ? "x86_64" : process.arch === "arm64" && process.platform === "linux" ? "aarch64" : process.arch === "arm64" ? "arm64" : null;
  if (!platform || !cpu) throw new Error(`no Binaryen archive for ${process.platform}/${process.arch}`);
  const dest = resolve(homedir(), ".cache/exact/binaryen", tag);
  const have = spawnSync(resolve(dest, "bin/wasm-opt"), ["--version"], { encoding: "utf8" });
  if (have.status === 0 && have.stdout.includes(pinned)) {
    console.log(`wasm-opt ${pinned} already installed`);
    process.exit(0);
  }
  const name = `binaryen-${tag}-${cpu}-${platform}.tar.gz`;
  const url = `https://github.com/WebAssembly/binaryen/releases/download/${tag}/${name}`;
  const stage = mkdtempSync(resolve(tmpdir(), "exact-binaryen-"));
  try {
    const archive = resolve(stage, name);
    const sum = `${archive}.sha256`;
    for (const [out, from] of [[archive, url], [sum, `${url}.sha256`]]) {
      const curl = spawnSync("curl", ["-fL", "--retry", "3", "-o", out, from], { stdio: "inherit" });
      if (curl.status !== 0) process.exit(curl.status ?? 1);
    }
    const expected = readFileSync(sum, "utf8").trim().split(/\s+/)[0];
    const actual = createHash("sha256").update(readFileSync(archive)).digest("hex");
    if (actual !== expected) throw new Error("Binaryen checksum mismatch");
    mkdirSync(dest, { recursive: true });
    const tar = spawnSync("tar", ["-xzf", archive, "--strip-components=1", "-C", dest], { stdio: "inherit" });
    if (tar.status !== 0) process.exit(tar.status ?? 1);
  } finally {
    rmSync(stage, { recursive: true, force: true });
  }
' "$EXACT"

# The Hermes installer builds --offline against Exact's lock. Fetch that lock
# first, or a clean registry fails with "no matching package named sha2".
log "cargo fetch (Exact)"
(cd "$EXACT" && cargo fetch --locked)

INSTALLER="$EXACT/vendor/ibex/crates/hermes-lean-sys-installer/Cargo.toml"
log "Hermes bundles"
if ! (cd "$EXACT" && cargo run --locked --offline --manifest-path "$INSTALLER" -- --check); then
  log "installing attested Hermes bundles"
  (cd "$EXACT" && cargo run --locked --manifest-path "$INSTALLER" --)
fi

# macOS agents also build and boot the iOS Simulator app, which needs the
# simulator Hermes bundle and the matching Rust target. Linux CI stays on the
# host bundle that the web tests already use.
if [[ "$OS" == "Darwin" ]]; then
  PIN="$(sed -n 's/^channel = "\([^"]*\)"/\1/p' "$EXACT/rust-toolchain.toml")"
  log "iOS Simulator Rust target and Hermes bundle"
  rustup target add aarch64-apple-ios-sim --toolchain "$PIN"
  if ! (cd "$EXACT" && cargo run --locked --offline --manifest-path "$INSTALLER" -- --check --target aarch64-apple-ios-sim); then
    (cd "$EXACT" && cargo run --locked --manifest-path "$INSTALLER" -- --target aarch64-apple-ios-sim)
  fi
fi

# Cargo.toml's [patch.crates-io] paths are .exact/checkout/vendor/... . That
# symlink is created by bun exact.mjs, which has not run yet. Without it,
# cargo fetch says the patch location does not contain accesskit_windows.
log "link .exact/checkout"
mkdir -p "$ROOT/.exact"
ln -sfn "$EXACT" "$ROOT/.exact/checkout"

log "cargo fetch (this app)"
(cd "$ROOT" && cargo fetch --locked)

# The Photo step imports @exact/camera, @exact/media-capture and @exact/photos.
# Those are file: dependencies on the Exact checkout above. The contract compiler
# refuses a declared package that is not installed.
log "app dependencies"
(cd "$ROOT" && bun install --frozen-lockfile)

log "warm bun exact.mjs test web"
test_started=$SECONDS
(cd "$ROOT" && bun exact.mjs test web)
echo "TIMING test_web $((SECONDS - test_started))s"
log "install complete"
