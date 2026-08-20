#!/bin/zsh
set -euo pipefail

project_dir=${0:A:h}
build_dir="$project_dir/build"
app_dir="$build_dir/Trackpad Vibe.app"
contents_dir="$app_dir/Contents"
macos_dir="$contents_dir/MacOS"

mkdir -p "$macos_dir"
cp "$project_dir/Info.plist" "$contents_dir/Info.plist"

CLANG_MODULE_CACHE_PATH="$build_dir/ModuleCache" clang \
  -fobjc-arc \
  -O2 \
  -framework AppKit \
  -framework CoreGraphics \
  -framework IOKit \
  -F /System/Library/PrivateFrameworks \
  -framework MultitouchSupport \
  "$project_dir/Sources/main.m" \
  -o "$macos_dir/TrackpadVibe"

codesign --force --sign - --identifier com.sigh2083.TrackpadVibe "$app_dir"
echo "$app_dir"
