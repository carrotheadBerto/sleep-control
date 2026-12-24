#!/bin/zsh
set -euo pipefail

project_dir=${0:A:h:h}
app_path="$project_dir/outputs/Sleep Control.app"
mkdir -p "$app_path/Contents/MacOS"
mkdir -p "$app_path/Contents/Resources"
cp "$project_dir/work/Info.plist" "$app_path/Contents/Info.plist"
cp "$project_dir/work/icons/AppIcon.icns" "$app_path/Contents/Resources/AppIcon.icns"
mkdir -p "$app_path/Contents/Resources/en.lproj" "$app_path/Contents/Resources/ko.lproj"
cp "$project_dir/work/en.lproj/Localizable.strings" "$app_path/Contents/Resources/en.lproj/Localizable.strings"
cp "$project_dir/work/ko.lproj/Localizable.strings" "$app_path/Contents/Resources/ko.lproj/Localizable.strings"
xcrun swiftc -O -target arm64-apple-macos15.0 "$project_dir/work/SleepControlHelper.swift" -o "$app_path/Contents/Resources/SleepControlHelper"
helper_hash=$(/usr/bin/shasum -a 256 "$app_path/Contents/Resources/SleepControlHelper" | /usr/bin/awk '{print $1}')
build_info="$project_dir/work/HelperBuildInfo.swift"
print "let helperExpectedSHA256 = \"$helper_hash\"" > "$build_info"
xcrun swiftc -O -target arm64-apple-macos15.0 "$project_dir/work/main.swift" "$build_info" -o "$app_path/Contents/MacOS/SleepControl"
codesign --force --sign - "$app_path"
print "$app_path"
