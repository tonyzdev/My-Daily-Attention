#!/bin/bash
# Run from the repository root. Build and inspect only. Never launch or install.
set -euo pipefail
derived=build/HierarchyChecks
name='MDA · 现状预览 02'
app="$derived/Build/Products/HierarchyPreview/$name.app"
xcodegen generate
xcodebuild -scheme MyDailyAttention -configuration HierarchyPreview \
  -derivedDataPath "$derived" CODE_SIGN_IDENTITY=- build
plist="$app/Contents/Info.plist"
for key in CFBundleDisplayName CFBundleName CFBundleExecutable; do
  test "$(plutil -extract "$key" raw "$plist")" = "$name"
done
test "$(plutil -extract CFBundleIdentifier raw "$plist")" = dev.tonglin.MyDailyAttention.ProjectStatusPreview02
codesign --verify --strict --deep "$app"
echo "Preview identity and signature verified: $app"
