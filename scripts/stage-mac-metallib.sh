#!/bin/bash
# Runs in ManifoldMac's post-build phase, before Xcode seals the outer app.
# MLX's runtime shim compares file sizes, so all three copies must have the
# same bytes after the embedded source is signed.
set -euo pipefail

fail() {
  echo "error: MLX metallib staging: $*" >&2
  exit 1
}

[[ "$(/usr/bin/uname -s)" == Darwin ]] || fail "requires a macOS build host"
[[ "${PLATFORM_NAME:-}" == macosx && "${TARGET_NAME:-}" == ManifoldMac ]] || fail "requires the ManifoldMac macOS target"
[[ "${WRAPPER_NAME:-}" == Manifold.app ]] || fail "unexpected app wrapper"
[[ "${TARGET_BUILD_DIR:-}" == /* && "${TARGET_BUILD_DIR:-}" != / && -d "$TARGET_BUILD_DIR" ]] || fail "invalid TARGET_BUILD_DIR"
[[ "${UNLOCALIZED_RESOURCES_FOLDER_PATH:-}" == "$WRAPPER_NAME/Contents/Resources" ]] || fail "invalid resource folder path"
[[ "${EXECUTABLE_FOLDER_PATH:-}" == "$WRAPPER_NAME/Contents/MacOS" ]] || fail "invalid executable folder path"

app="$TARGET_BUILD_DIR/$WRAPPER_NAME"
resources="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
executables="$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH"
bundle="$resources/manifold-mlx_ManifoldMLX.bundle"
source="$bundle/Contents/Resources/mlx.metallib"
[[ -d "$app" && ! -L "$app" && -d "$resources" && ! -L "$resources" && -d "$executables" && ! -L "$executables" ]] || fail "app layout is missing or uses a symlink"
[[ -d "$bundle" && ! -L "$bundle" && -d "$bundle/Contents" && ! -L "$bundle/Contents" && -d "$bundle/Contents/Resources" && ! -L "$bundle/Contents/Resources" ]] || fail "MLX resource bundle layout is missing or uses a symlink"
[[ -f "$source" && -s "$source" && ! -L "$source" ]] || fail "bundled mlx.metallib is missing or empty"

case "${CODE_SIGNING_ALLOWED:-}" in
  YES)
    identity="${EXPANDED_CODE_SIGN_IDENTITY:-}"
    [[ -n "$identity" ]] || fail "CODE_SIGNING_ALLOWED=YES but EXPANDED_CODE_SIGN_IDENTITY is empty"
    sign_args=(--force --sign "$identity")
    if [[ "$identity" == - ]]; then
      sign_args+=(--timestamp=none)
    fi
    case "${ENABLE_HARDENED_RUNTIME:-NO}" in
      YES) sign_args+=(--options runtime) ;;
      NO) ;;
      *) fail "invalid ENABLE_HARDENED_RUNTIME" ;;
    esac
    /usr/bin/codesign "${sign_args[@]}" "$source" || fail "could not sign bundled mlx.metallib"
    /usr/bin/codesign --verify "$source" || fail "bundled mlx.metallib signature did not verify"
    ;;
  NO) ;;
  *) fail "CODE_SIGNING_ALLOWED must be YES or NO" ;;
esac

stage() {
  local destination="$1/mlx.metallib"
  local source_mode
  local temporary
  [[ ! -L "$destination" && ( ! -e "$destination" || -f "$destination" ) ]] || fail "unsafe existing destination: $destination"
  source_mode="$(/usr/bin/stat -f '%Lp' "$source")" || fail "could not read source mode"
  # Generic metallib signatures live in extended attributes. Equal bytes and
  # modes can still describe an unsigned copy left by make build, so restage
  # after signing even when the payload did not change.
  temporary="$(/usr/bin/mktemp "$1/.mlx.metallib.XXXXXX")" || fail "could not prepare $destination"
  if ! /bin/cp -p "$source" "$temporary" || ! /bin/mv -f "$temporary" "$destination"; then
    /bin/rm -f "$temporary"
    fail "could not stage $destination"
  fi
  /usr/bin/cmp -s "$source" "$destination" || fail "staged bytes differ at $destination"
  [[ "$(/usr/bin/stat -f '%Lp' "$destination")" == "$source_mode" ]] || fail "staged mode differs at $destination"
  if [[ "$CODE_SIGNING_ALLOWED" == YES ]]; then
    /usr/bin/codesign --verify "$destination" || fail "staged signature did not verify at $destination"
  fi
}

stage "$resources"
stage "$executables"
