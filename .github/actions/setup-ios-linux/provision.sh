#!/usr/bin/env bash
# Copyright © The Daybrite Project
# SPDX-License-Identifier: MPL-2.0
#
# What an Ubuntu runner needs to build, run and test ios-uikit apps through x86Sim. The large parts
# are made once by .github/workflows/ios-linux-package.yml and kept in a container package that
# every repository's jobs download, so a job provisions nothing itself. One step per argument:
#
#     provision.sh setup [dev] [simulator]   a job's own setup: `host`, and the parts it names
#     provision.sh translate             the runtime's most used code, translated for this CPU
#     provision.sh cargo-env             the iOS cross-compile environment, for $GITHUB_ENV
#
# and for the package:
#
#     provision.sh missing               which parts the registry lacks, for $GITHUB_OUTPUT
#     provision.sh xcode                 (macOS) the parts of Xcode a Linux build uses
#     provision.sh host [apt-package…]   packages, user namespaces and x86Sim itself
#     provision.sh dev                   Swift, the iOS SDK and Swift Build, from `xcode`
#     provision.sh runtime               Apple's iOS runtime, cut down
#     provision.sh devices               the devices the tests use, each booted once
#     provision.sh push PART… | pull PART…

set -euo pipefail

# The container package on ghcr.io. ios-linux-package.yml publishes it, and jobs read it without
# signing in.
PACKAGE=marcprux/ios-linux

X86SIM_VERSION=0.18.0
X86SIM_SHA256=64bc07a8d1a887876b0814e8fee9350ed1f80aa4d06b5284c179dc64f74247bc
XCODE_BUILD=27C47     # Xcode 27.3
RUNTIME_BUILD=24B8117 # iOS 27.2
# The models a Mac's CI drives (`iPhone * Pro Max`, `iPad Pro 13-inch`), under their own names, so
# `day devices boot --device` finds them by the same patterns.
DEVICES=("iPhone 18 Pro Max" "iPad Pro 13-inch (M5)")
# Raise to make a part again after changing its step: the devices', and all the others.
DEVICES_REVISION=2
REVISION=1

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
data="$HOME/.local/share/x86sim"
# SwiftPM keeps its SDKs here because hosted runners set XDG_CONFIG_HOME.
sdk="$HOME/.config/swiftpm/swift-sdks/darwin.artifactbundle"

die() {
  echo "::error::$*" >&2
  exit 1
}

step() {
  local start=$SECONDS
  echo "::group::$*"
  "$@"
  echo "::endgroup::"
  echo "$((SECONDS - start)) s: $*"
}

sha() {
  if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi | cut -d' ' -f1
}

# ---- the package: one tag for each part, named after everything that decides its content ----

PARTS=(xcode dev helpers runtime devices)

tag() {
  local trim
  trim="$(sha "$here/trim-runtime.py" | cut -c1-12)"
  case "$1" in
    xcode) echo "xcode-$XCODE_BUILD-r$REVISION" ;;
    dev | helpers) echo "$1-$X86SIM_VERSION-$XCODE_BUILD-r$REVISION" ;;
    runtime) echo "runtime-$RUNTIME_BUILD-$trim-r$REVISION" ;;
    devices) echo "devices-$X86SIM_VERSION-$RUNTIME_BUILD-$trim-r$DEVICES_REVISION" ;;
    *) die "the package has no part named $1" ;;
  esac
}

# What a part holds, relative to $HOME.
paths() {
  case "$1" in
    xcode) echo xcode-apple-sdk-src ;;
    dev) printf '%s\n' .local/share/x86sim-dev .local/share/omarchy-apple-dev/swiftbuild \
      .local/lib/omarchy-apple-dev .local/bin/xtool .local/bin/rcodesign .config/omarchy-apple-dev \
      .config/swiftpm/swift-sdks .cache/omarchy-apple-dev/actool-build .cache/xtool ;;
    helpers) printf '%s\n' .local/share/x86sim/applesim .local/share/x86sim/xcrt ;;
    runtime) echo .local/share/x86sim/runtimes ;;
    devices) printf '%s\n' ".cache/x86sim/jc-$RUNTIME_BUILD" .local/share/x86sim/var ;;
  esac
}

registry="https://ghcr.io/v2/$PACKAGE"

# A registry token: the workflow's own when REGISTRY_TOKEN is set, which a push needs, and
# otherwise the one anybody gets for a public package.
authorize() {
  local actions="$1" login=()
  if [ -n "${REGISTRY_TOKEN:-}" ]; then login=(-u "${GITHUB_ACTOR:-x}:$REGISTRY_TOKEN"); fi
  bearer="$(curl -fsS --retry 3 ${login[@]+"${login[@]}"} \
    "https://ghcr.io/token?service=ghcr.io&scope=repository:$PACKAGE:$actions" | jq -r .token)"
}

manifest_type=application/vnd.oci.image.manifest.v1+json

missing() {
  local part status
  authorize pull
  for part in "${PARTS[@]}"; do
    status="$(curl -sS --retry 3 -o /dev/null -w '%{http_code}' -I -H "Authorization: Bearer $bearer" \
      -H "Accept: $manifest_type" "$registry/manifests/$(tag "$part")")"
    echo "$(tag "$part"): $status" >&2
    case "$status" in
      200) echo "$part=false" ;;
      # A package nobody has pushed to yet is denied, not missing.
      401 | 403 | 404) echo "$part=true" ;;
      *) die "ghcr.io answered $status for $(tag "$part")" ;;
    esac
  done
}

upload_blob() {
  local file="$1" digest="$2" location
  location="$(curl -fsS --retry 3 -X POST -H "Authorization: Bearer $bearer" -H 'Content-Length: 0' \
    -D - -o /dev/null "$registry/blobs/uploads/" | tr -d '\r' | awk 'tolower($1) == "location:" { print $2 }')"
  case "$location" in /*) location="https://ghcr.io$location" ;; esac
  case "$location" in *\?*) location+="&digest=$digest" ;; *) location+="?digest=$digest" ;; esac
  curl -fsS -X PUT -H "Authorization: Bearer $bearer" -H 'Content-Type: application/octet-stream' \
    -T "$file" -o /dev/null "$location"
}

# A part is one compressed tar, cut into layers that upload and download side by side.
push_part() {
  local part="$1" work file digest layers=() uploads=() pid paths=()
  work="$(mktemp -d "${RUNNER_TEMP:-/tmp}/push.XXXXXX")"
  while read -r file; do paths+=("$file"); done < <(paths "$part")
  COPYFILE_DISABLE=1 tar --no-xattrs -C "$HOME" -cf - "${paths[@]}" | zstd -T0 -10 --long=27 -q | split -b 512m - "$work/layer."
  ls -l "$work"
  for file in "$work"/layer.*; do
    digest="sha256:$(sha "$file")"
    layers+=("{\"mediaType\":\"application/octet-stream\",\"digest\":\"$digest\",\"size\":$(wc -c <"$file")}")
    upload_blob "$file" "$digest" &
    uploads+=($!)
  done
  printf '{}' >"$work/config"
  digest="sha256:$(sha "$work/config")"
  upload_blob "$work/config" "$digest"
  for pid in "${uploads[@]}"; do wait "$pid" || die "a layer of $part did not upload"; done
  printf '%s\n' "${layers[@]}" | jq -s --arg type "$manifest_type" --arg config "$digest" \
    --arg source "https://github.com/${GITHUB_REPOSITORY:-}" --arg title "$(tag "$part")" \
    '{schemaVersion: 2, mediaType: $type, artifactType: "application/vnd.daybrite.ios-linux",
      config: {mediaType: "application/vnd.oci.empty.v1+json", digest: $config, size: 2}, layers: .,
      annotations: {"org.opencontainers.image.source": $source, "org.opencontainers.image.title": $title,
        "org.opencontainers.image.description": "What an Ubuntu runner needs to build and test Day apps for iOS"}}' \
    >"$work/manifest"
  curl -fsS --retry 3 -X PUT -H "Authorization: Bearer $bearer" -H "Content-Type: $manifest_type" \
    --data-binary "@$work/manifest" -o /dev/null "$registry/manifests/$(tag "$part")"
  rm -rf "$work"
}

push() {
  local part
  authorize pull,push
  for part in "$@"; do step push_part "$part"; done
}

# The layers of the manifest in folder $1, in order, each as soon as it and those before it are here.
layers() {
  local work="$1" digest digests=() downloads=() i
  while read -r digest; do
    curl -fsSL --retry 3 -H "Authorization: Bearer $bearer" -o "$work/$digest" "$registry/blobs/$digest" &
    digests+=("$digest")
    downloads+=($!)
  done < <(jq -r '.layers[].digest' "$work/manifest")
  for i in "${!digests[@]}"; do
    digest="${digests[$i]}"
    wait "${downloads[$i]}" || die "$digest did not download"
    [ "sha256:$(sha "$work/$digest")" = "$digest" ] || die "$digest is not what the registry lists"
    cat "$work/$digest"
    rm "$work/$digest"
  done
}

pull_part() {
  local part="$1" work start=$SECONDS
  work="$(mktemp -d "${RUNNER_TEMP:-/tmp}/pull.XXXXXX")"
  curl -fsS --retry 3 -H "Authorization: Bearer $bearer" -H "Accept: $manifest_type" \
    -o "$work/manifest" "$registry/manifests/$(tag "$part")" ||
    die "ghcr.io/$PACKAGE has no $(tag "$part"): run ios-linux-package.yml"
  layers "$work" | zstd -dc --long=27 | tar -C "$HOME" -xf -
  echo "$((SECONDS - start)) s: $(tag "$part"), $(jq '[.layers[].size] | "\(add / 1e6 | floor) MB in \(length) layers"' -r "$work/manifest")"
  rm -rf "$work"
}

# Several parts at once: the network carries more than one, and each unpacks on its own core.
together() {
  local pids=() pid failed=0 command
  for command in "$@"; do
    # shellcheck disable=SC2086 # a command and its words
    $command &
    pids+=($!)
  done
  for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
  return "$failed"
}

pull() {
  authorize pull
  together "${@/#/pull_part }"
}

setup() {
  local kind commands=(host)
  for kind in "$@"; do
    case "$kind" in
      dev) commands+=("pull_part dev") ;;
      simulator) commands+=("pull_part helpers" "pull_part runtime" "pull_part devices") ;;
      *) die "setup knows dev and simulator, not $kind" ;;
    esac
  done
  authorize pull
  together "${commands[@]}"
}

# ---- making the parts ----

# Xcode.app is 5 GB and most of it is macOS programs. These parts are what `x86sim dev setup`
# reads: the SDKs and Swift libraries, the simulator's helper programs, and the package that
# holds Apple's SimulatorHID and CoreSimulatorBridge.
xcode() {
  local out="$HOME/xcode-apple-sdk-src" app="" candidate
  for candidate in /Applications/Xcode*.app; do
    if [ "$(plutil -extract ProductBuildVersion raw "$candidate/Contents/version.plist")" = "$XCODE_BUILD" ]; then
      app="$(cd "$candidate" && pwd -P)"
    fi
  done
  [ -n "$app" ] || die "no Xcode $XCODE_BUILD on this image: $(echo /Applications/Xcode*.app)"

  local name parts=() platform part
  name="$(basename "$app")"
  parts=(Info.plist version.plist Resources/Packages/XcodeSystemResources.pkg
    Frameworks/SiriSSUKitModel.framework Developer/usr/bin/xcresulttool)
  for part in swift swift_static clang; do
    parts+=("Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/$part")
  done
  # x86Sim's setup wants a test agent of every simulator platform; `dev` drops the three that
  # are not iOS once it has them.
  for platform in MacOSX iPhoneOS iPhoneSimulator AppleTVSimulator WatchSimulator XRSimulator; do
    for part in Info.plist Developer/SDKs Developer/Library/Frameworks Developer/Library/PrivateFrameworks \
      Developer/Library/Xcode/Agents Developer/usr/lib "Library/Application Support"; do
      part="Developer/Platforms/$platform.platform/$part"
      if [ -e "$app/Contents/$part" ]; then parts+=("$part"); fi
    done
  done
  mkdir -p "$out"
  COPYFILE_DISABLE=1 tar --no-xattrs --no-mac-metadata --exclude prebuilt-modules \
    -C "$(dirname "$app")" -cf - "${parts[@]/#/$name/Contents/}" | tar -C "$out" -xf -
  [ "$name" = Xcode.app ] || mv "$out/$name" "$out/Xcode.app"
  du -sh "$out"
}

host() {
  # Ubuntu blocks unprivileged user namespaces, which x86Sim runs its simulators in.
  sudo sysctl -q -w kernel.apparmor_restrict_unprivileged_userns=0
  # Vulkan on the CPU for the screen, and the converters x86Sim's `actool` runs on images.
  "$here/../setup-day-deps/apt-install.sh" --no-install-recommends \
    mesa-vulkan-drivers librsvg2-bin poppler-utils libheif-examples "$@"

  local app="$HOME/.local/opt/x86sim-$X86SIM_VERSION"
  mkdir -p "$HOME/.local/bin" "$HOME/.local/opt"
  local image="$HOME/.local/opt/x86sim.AppImage"
  curl -fsSL --retry 3 -o "$image" \
    "https://github.com/x86sim/x86sim/releases/download/v$X86SIM_VERSION/x86sim-$X86SIM_VERSION-x86_64.AppImage"
  echo "$X86SIM_SHA256  $image" | sha256sum -c -
  chmod +x "$image"
  # Unpacked, because a hosted runner has no FUSE to mount it with.
  (cd "$HOME/.local/opt" && "$image" --appimage-extract >/dev/null && mv squashfs-root "$app")
  rm "$image"
  printf '#!/bin/sh\nexec "%s/AppRun" x86sim "$@"\n' "$app" >"$HOME/.local/bin/x86sim"
  chmod +x "$HOME/.local/bin/x86sim"
  if [ -n "${GITHUB_PATH:-}" ]; then echo "$HOME/.local/bin" >>"$GITHUB_PATH"; fi
  # Pre-translation is the `translate` step's, never in the background of a test: an installed
  # app would queue one that rewrites the whole image, and a debug build of an app this size does
  # not fit in it anyway. That step also leaves a load average behind that a boot would otherwise
  # wait out.
  if [ -n "${GITHUB_ENV:-}" ]; then
    printf '%s\n' X86SIM_NO_AUTO_AOT=1 X86SIM_APP_AOT=0 X86SIM_MAX_LOAD=0 >>"$GITHUB_ENV"
  fi
  "$HOME/.local/bin/x86sim" version
}

dev() {
  local source="$HOME/xcode-apple-sdk-src" platform
  step x86sim dev setup swift
  step x86sim dev setup toolchain
  step x86sim dev setup swiftbuild
  for platform in AppleTVSimulator WatchSimulator XRSimulator; do
    rm -rf "$sdk/Developer/Platforms/$platform.platform"
  done
  rm -rf "$source"
  # Of the setup's own work folders, a build reads `actool` and the SDK's version stamp.
  local work="$HOME/.cache/omarchy-apple-dev"
  cp -L "$work/actool-build/release/actool" "$HOME/actool"
  rm -rf "$work" "$HOME/.cache/xtool"/*.xtoolsdk
  mkdir -p "$work/actool-build/release"
  mv "$HOME/actool" "$work/actool-build/release/actool"
  du -shc "$work" "$HOME/.cache/xtool" "$HOME/.local/share/x86sim-dev"/* "$sdk" "$HOME/.local/share/omarchy-apple-dev"/* \
    "$HOME/.local/lib/omarchy-apple-dev" "$data/applesim" "$data/xcrt"
}

runtime() {
  step x86sim runtime fetch "$RUNTIME_BUILD"
  step python3 -I "$here/trim-runtime.py" "$(echo "$data"/runtimes/*-"$RUNTIME_BUILD"-arm64)"
}

# Translate the runtime's most used code ahead of time. The result only fits this CPU model, and
# hosted runners have several, so each job makes its own (40 s) from the packaged profiles.
translate() {
  step x86sim aot --jc "$HOME/.cache/x86sim/jc-$RUNTIME_BUILD" update
}

devices() {
  local device profiles="$HOME/.cache/x86sim/jc-$RUNTIME_BUILD"
  translate
  for device in "${DEVICES[@]}"; do
    step x86sim device create --model "$device" "$device"
    # These runners draw on the CPU, so a 3x phone is drawn at 2x. `fast` also turns motion and
    # transparency down. Those stay on, so transitions and blurs are the ones a Mac draws.
    step x86sim fidelity "$device" fast
    step x86sim --phone "$device" ui reduce_motion disabled
    step x86sim --phone "$device" ui reduce_transparency disabled
    step x86sim start "$device" --wait 120
    step x86sim --phone "$device" wait home 900
    step x86sim stop "$device"
  done
  x86sim check || true
  # Keep what the programs ran, for `translate`, and not the translation.
  rm -rf "$profiles"/*.aot "$profiles"/*.aot.* "$profiles"/aot/{chunks,hot.bin,manifest.json,progress.json}
  du -shc "$profiles" "$data/var"/*
}

# What Xcode hands a build script on a Mac, for a cargo that runs outside `day build`.
cargo_env() {
  local dev="$HOME/.local/share/x86sim-dev" root cc target key arch
  local swift="$dev/swift/usr/bin"
  # Build scripts also run `xcrun` by name.
  if [ -n "${GITHUB_PATH:-}" ]; then printf '%s\n' "$dev/bin" "$dev/shims/rust" >>"$GITHUB_PATH"; fi
  while read -r target sdk_name arch; do
    root="$("$dev/bin/xcrun" --sdk "$sdk_name" --show-sdk-path)"
    cc="$dev/shims/rust/$target-cc"
    [ -x "$cc" ] || die "x86Sim's toolchain has no $cc"
    key="${target//-/_}"
    cat <<ENV
CARGO_TARGET_$(tr '[:lower:]' '[:upper:]' <<<"$key")_LINKER=$cc
CC_$key=$cc
CXX_$key=$cc
AR_$key=$swift/llvm-ar
CFLAGS_$key=-isysroot $root
CXXFLAGS_$key=-isysroot $root
BINDGEN_EXTRA_CLANG_ARGS_$key=--target=$arch -isysroot $root
ENV
  done <<'TARGETS'
aarch64-apple-ios-sim iphonesimulator arm64-apple-ios-simulator
aarch64-apple-ios iphoneos arm64-apple-ios
TARGETS
}

command="${1:?usage: provision.sh <setup|translate|cargo-env|missing|xcode|host|dev|runtime|devices|push|pull> […]}"
shift
case "$command" in
  setup | translate | missing | xcode | host | dev | runtime | devices | push | pull) "$command" "$@" ;;
  cargo-env) cargo_env ;;
  *) die "provision.sh: no step named $command" ;;
esac
