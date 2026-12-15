#!/bin/bash
# Run from the repository root. Build and inspect only. Never launch or install.
set -euo pipefail
derived=build/HierarchyChecks
name='MDA · 跟进预览 03'
app="$derived/Build/Products/HierarchyPreview/$name.app"
xcodegen generate
xcodebuild -scheme MyDailyAttention -configuration HierarchyPreview \
  -derivedDataPath "$derived" CODE_SIGN_IDENTITY=- build
plist="$app/Contents/Info.plist"
for key in CFBundleDisplayName CFBundleName CFBundleExecutable; do
  test "$(plutil -extract "$key" raw "$plist")" = "$name"
done
test "$(plutil -extract CFBundleIdentifier raw "$plist")" = dev.tonglin.MyDailyAttention.FollowUpPreview03
codesign --verify --strict --deep "$app"
echo "Preview identity and signature verified: $app"
