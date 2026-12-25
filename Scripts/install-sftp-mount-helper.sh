#!/bin/bash
# Install the Finder mount helper only when the user mounts an SFTP connection.
set -euo pipefail

version=1.76.1
destination="$1"
case "$(uname -m)" in
  arm64) arch=arm64; sha=f8a11796fca19cf93e8f2ea9975c63ce976b48975af3f3ccf734441479eac292 ;;
  x86_64) arch=amd64; sha=e87e6578a46f1f4fc6c47f06cc998b738c6ef4499ead8409f1a85fef63386213 ;;
  *) exit 1 ;;
esac

/bin/mkdir -p "$(dirname "$destination")"
work="$(mktemp -d "$(dirname "$destination")/.rclone.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
cd "$work"
archive="rclone-v$version-osx-$arch"
/usr/bin/curl --fail --silent --show-error --location --connect-timeout 10 --max-time 120 \
  "https://downloads.rclone.org/v$version/$archive.zip" -o "$archive.zip"
printf '%s  %s\n' "$sha" "$archive.zip" | /usr/bin/shasum -a 256 -c -
/usr/bin/unzip -q "$archive.zip" "$archive/rclone"
/bin/chmod 700 "$archive/rclone"
/bin/mv -f "$archive/rclone" "$destination"
