#!/bin/bash
# Launcher for Claude Desktop.
#
# Electron does not pick a display backend on its own: without an Ozone
# switch it runs under X11, which on a Wayland compositor means XWayland
# and a blurry window on any scaled display. When a Wayland session is
# detected, request the Wayland backend explicitly. A platform switch
# given by the user (on the command line or in the flags file) wins.
#
# Extra flags can be placed in $XDG_CONFIG_HOME/claude-desktop-flags.conf
# (default ~/.config/claude-desktop-flags.conf), one or more per line,
# with '#' starting a comment.
#
# Profiles: the app is signed in to one account per Electron user data
# directory, so --profile=NAME runs another account side by side, in
# $XDG_CONFIG_HOME/claude-desktop-NAME, with its own window class
# (com.anthropic.Claude.NAME) so docks keep the windows apart.
#
# claude:// links (the "Open desktop app" step of a connector or MCP
# sign-in, desktop actions) reach this launcher through the system desktop
# entry, without a profile. When profiles exist, the link goes to the one
# that started the flow: a UUID in the link's path (the connector id in
# claude://claude.ai/mcp-auth-callback/<id>) is looked up in each profile's
# Session Storage and Local Storage. If no single profile matches, the user
# picks one with zenity or kdialog when either is installed; otherwise the
# default profile opens the link, as before.
set -euo pipefail

config_home="${XDG_CONFIG_HOME:-${HOME:-}/.config}"

flags=()
conf="$config_home/claude-desktop-flags.conf"
if [[ -r $conf ]]; then
  while IFS= read -r line || [[ -n $line ]]; do
    line="${line%%#*}"
    [[ -n ${line//[[:space:]]/} ]] || continue
    read -r -a words <<<"$line"
    flags+=("${words[@]}")
  done <"$conf"
fi

profile=
args=()
for f in "$@"; do
  case $f in
    --profile=*) profile=${f#--profile=} ;;
    *) args+=("$f") ;;
  esac
done
if [[ -n $profile && ! $profile =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "claude-desktop: invalid profile name '$profile' (use letters, digits, '.', '_' or '-')" >&2
  exit 2
fi

# The extra profiles on disk: a claude-desktop-NAME directory that Electron
# has initialised (it writes "Local State" on first start).
profiles=()
for dir in "$config_home"/claude-desktop-*/; do
  dir=${dir%/}
  [[ -f $dir/Local\ State ]] && profiles+=("${dir##*/claude-desktop-}")
done

profile_dir() {
  if [[ -n $1 ]]; then
    printf '%s\n' "$config_home/claude-desktop-$1"
  else
    printf '%s\n' "$config_home/Claude"
  fi
}

profile_running() {
  local lock
  lock=$(readlink "$(profile_dir "$1")/SingletonLock" 2>/dev/null) || return 1
  [[ ${lock##*-} =~ ^[0-9]+$ ]] && kill -0 "${lock##*-}" 2>/dev/null
}

# Prints the profile chosen for a claude:// link ("" is the default
# profile); returns 1 if the user cancelled the choice.
route_link() {
  local candidates=("" "${profiles[@]}") matches=() ids=() f name place
  for f in "${args[@]}"; do
    [[ $f == claude://* ]] || continue
    f=${f%%\?*}
    while read -r name; do
      ids+=("$name")
    done < <(grep -oiE '[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}' <<<"$f" || true)
  done
  if ((${#ids[@]})); then
    for name in "${candidates[@]}"; do
      local places=()
      for place in "$(profile_dir "$name")"/{"Session Storage","Local Storage"}; do
        [[ -d $place ]] && places+=("$place")
      done
      ((${#places[@]})) || continue
      for f in "${ids[@]}"; do
        if grep -rqaiF -- "$f" "${places[@]}" 2>/dev/null; then
          matches+=("$name")
          break
        fi
      done
    done
  fi
  if ((${#matches[@]} == 1)); then
    printf '%s\n' "${matches[0]}"
    return 0
  fi
  ((${#matches[@]} > 1)) && candidates=("${matches[@]}")

  # Running profiles first; the first one is preselected.
  local ordered=() rest=()
  for name in "${candidates[@]}"; do
    if profile_running "$name"; then ordered+=("$name"); else rest+=("$name"); fi
  done
  ordered+=("${rest[@]}")

  local link=${args[0]%%\?*} rows=() choice on=TRUE label state
  for f in "${args[@]}"; do
    [[ $f == claude://* ]] && link=${f%%\?*} && break
  done
  # Both dialogs read the text as markup.
  link=${link//&/&amp;}
  link=${link//</&lt;}
  link=${link//>/&gt;}
  if command -v zenity >/dev/null; then
    for name in "${ordered[@]}"; do
      label=${name:-default}
      state=; profile_running "$name" && state=running
      rows+=("$on" "@$name" "$label" "$state")
      on=FALSE
    done
    choice=$(zenity --list --radiolist --title=Claude \
      --text="Open this link with which profile?\n<small>$link</small>" \
      --column= --column=key --column=Profile --column=Status \
      --hide-column=2 --print-column=2 --width=420 --height=320 \
      "${rows[@]}" 2>/dev/null) || return 1
  elif command -v kdialog >/dev/null; then
    on=on
    for name in "${ordered[@]}"; do
      label=${name:-default}
      profile_running "$name" && label+=" (running)"
      rows+=("@$name" "$label" "$on")
      on=off
    done
    choice=$(kdialog --title Claude \
      --radiolist "Open this link with which profile?<br><small>$link</small>" \
      "${rows[@]}" 2>/dev/null) || return 1
  else
    choice=@
  fi
  printf '%s\n' "${choice#@}"
}

explicit_dir=false
for f in "${flags[@]}" "${args[@]}"; do
  [[ $f == --user-data-dir=* ]] && explicit_dir=true
done
if [[ -z $profile && $explicit_dir == false ]] && ((${#profiles[@]})); then
  for f in "${args[@]}"; do
    if [[ $f == claude://* ]]; then
      profile=$(route_link) || exit 0
      break
    fi
  done
fi

profile_flags=()
if [[ -n $profile ]]; then
  profile_flags=(--user-data-dir="$(profile_dir "$profile")" --class="com.anthropic.Claude.$profile")
fi

platform=()
if [[ -n ${WAYLAND_DISPLAY:-} || ${XDG_SESSION_TYPE:-} == wayland ]]; then
  platform=(--ozone-platform=wayland)
  for f in "${flags[@]}" "${args[@]}"; do
    case $f in
      --ozone-platform=* | --ozone-platform-hint=*) platform=() ;;
    esac
  done
fi

exec /usr/lib/claude-desktop/claude-desktop "${platform[@]}" "${flags[@]}" "${profile_flags[@]}" "${args[@]}"
