#!/bin/sh
# Turns an unpacked KOReader into the Bindery reader: the plugin installed, and the parts
# of KOReader that Bindery replaces or that a reading-only device never uses taken out.
#
#   tools/lean.sh <path to an unpacked koreader folder> [extra .koplugin folders to add…]
#
# Fewer plugins is less to load every time a book is opened, less memory held, and fewer
# menus. Everything removed is a whole plugin folder; KOReader itself is not edited, so a
# newer KOReader can be put through this again unchanged.
set -eu

here="$(cd "$(dirname "$0")/.." && pwd)"
target="${1:?usage: lean.sh <koreader folder> [extra plugins…]}"
shift
[ -f "$target/reader.lua" ] || { echo "not a KOReader folder: $target" >&2; exit 1; }

# What stays. Everything else under plugins/ goes.
#   coverbrowser  covers and the shelf's grid and list views
#   gestures      taps and swipes
#   statistics    reading time and progress (ZenOS's Home reads it)
#   autosuspend, autostandby   sleep and standby: the battery
#   autowarmth, autodim        frontlight on a schedule and when idle
keep="coverbrowser gestures statistics autosuspend autostandby autowarmth autodim"

removed=""
for plugin in "$target"/plugins/*.koplugin; do
    name="$(basename "$plugin" .koplugin)"
    case " $keep " in
        *" $name "*) ;;
        *) rm -rf "$plugin"; removed="$removed $name" ;;
    esac
done

rm -rf "$target/plugins/bindery.koplugin"
cp -R "$here/bindery.koplugin" "$target/plugins/bindery.koplugin"
# Tells the plugin it is the whole library here: no question at pairing.
: > "$target/plugins/bindery.koplugin/lean"

for extra in "$@"; do
    [ -f "$extra/main.lua" ] || { echo "not a plugin folder: $extra" >&2; exit 1; }
    rm -rf "$target/plugins/$(basename "$extra")"
    cp -R "$extra" "$target/plugins/$(basename "$extra")"
done

echo "removed:$removed"
echo "plugins now: $(ls "$target/plugins" | tr '\n' ' ')"
