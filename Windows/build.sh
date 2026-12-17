#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
publish="$stage/publish"
mkdir -p "$publish" ../dist

dotnet publish MacBridge.Windows.csproj -c Release -r win-x64 --self-contained false -o "$publish"

ocr_version=5.5.8
ocr_archive="tesseractocr.$ocr_version.nupkg"
ocr_package="$PWD/packages/$ocr_archive"
if [[ ! -f "$ocr_package" ]]; then
    ocr_package="$stage/$ocr_archive"
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        "https://api.nuget.org/v3-flatcontainer/tesseractocr/$ocr_version/$ocr_archive" -o "$ocr_package"
fi
echo "a4818a9a865d5adb93d3ca00dc66409cb48045f41169947c2b89a5c666d158e3  $ocr_package" | shasum -a 256 -c -

mkdir -p "$publish/ocr" "$publish/tessdata"
unzip -q -j "$ocr_package" 'runtimes/win-x64/native/*' 'native-licenses/*.txt' -d "$publish/ocr"
cp tessdata/*.traineddata tessdata/LICENSE "$publish/tessdata/"

version="$(sed -n 's/.*<Version>\(.*\)<\/Version>.*/\1/p' MacBridge.Windows.csproj)"
installer="Power Bridge Windows 11 Setup.exe"
makensis -V2 "-DPUBLISH=$publish" \
    "-DVERSION=$version" "-DOUTPUT=$stage/$installer" Installer.nsi
mv "$stage/$installer" "../dist/$installer"
