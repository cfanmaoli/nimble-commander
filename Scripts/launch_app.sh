#!/bin/sh
# Starts a macOS app the way the Dock or Finder would, without inheriting the calling shell's environment.
# Usage: Scripts/launch_app.sh <path/to/App.app> [open arguments...]
set -eu

if [ $# -lt 1 ] || [ -z "$1" ]; then
    echo "usage: $0 <path/to/App.app> [open arguments]" >&2
    exit 64
fi

app=$1
shift
user=${USER:-$(/usr/bin/id -un)}
home=${HOME:-}
if [ -z "$home" ]; then
    home=$(unset HOME; printf '%s' ~)
fi
exec /usr/bin/env -i HOME="$home" USER="$user" LOGNAME="${LOGNAME:-$user}" \
    PATH=/usr/bin:/bin:/usr/sbin:/sbin /usr/bin/open -a "$app" "$@"
