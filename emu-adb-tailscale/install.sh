#!/usr/bin/env bash
# Installs or removes emu-adb-tailscale for the current WSL/Linux user. No sudo.
# The installed command is a symlink to this folder, so `git pull` updates it.
set -euo pipefail

usage() { printf 'Usage: install.sh [--target user@host] [--uninstall]\n'; }

target=""
uninstall=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --target) [ "$#" -ge 2 ] || { usage >&2; exit 1; }; target="$2"; shift 2 ;;
    --uninstall) uninstall=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 1 ;;
  esac
done

source_file="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/emu-adb-tailscale"
bin_dir="$HOME/.local/bin"
link="$bin_dir/emu-adb-tailscale"
config_dir="${XDG_CONFIG_HOME:-$HOME/.config}/emu-adb-tailscale"
config="$config_dir/config"
backup_dir="${XDG_STATE_HOME:-$HOME/.local/state}/emu-adb-tailscale"
marker="# added by emu-adb-tailscale"
case "${SHELL:-}" in
  */zsh) profile="$HOME/.zprofile" ;;
  *) profile="$HOME/.profile" ;;
esac

if [ "$uninstall" -eq 1 ]; then
  if [ -L "$link" ]; then
    rm "$link"
    printf 'Removed %s\n' "$link"
  elif [ -e "$link" ]; then
    printf '%s is not a link made by this installer; leaving it alone\n' "$link" >&2
    exit 1
  else
    printf 'emu-adb-tailscale was not installed\n'
  fi
  if [ -f "$profile" ] && grep -qF "$marker" "$profile"; then
    sed -i "/$marker\$/d" "$profile"
    printf 'Removed the PATH line from %s\n' "$profile"
  fi
  if [ -f "$config" ]; then printf 'Kept your settings in %s\n' "$config"; fi
  exit 0
fi

mkdir -p "$bin_dir" "$config_dir"
if [ -e "$link" ] && [ ! -L "$link" ]; then
  mkdir -p "$backup_dir"
  backup="$backup_dir/emu-adb-tailscale.$(date +%Y%m%d-%H%M%S).bak"
  mv "$link" "$backup"
  printf 'Moved the existing script to %s\n' "$backup"
fi
chmod +x "$source_file"
ln -sfn "$source_file" "$link"
printf 'Installed %s -> %s\n' "$link" "$source_file"

# Ask a login shell: many distros already add this folder once it exists.
login_path="$("${SHELL:-/bin/bash}" -lc 'printf "%s" "$PATH"' 2>/dev/null || true)"
case ":$login_path:" in
  *":$bin_dir:"*) ;;
  *)
    if ! grep -qF "$marker" "$profile" 2>/dev/null; then
      if [ -s "$profile" ] && [ -n "$(tail -c1 "$profile")" ]; then printf '\n' >> "$profile"; fi
      printf 'export PATH="$HOME/.local/bin:$PATH" %s\n' "$marker" >> "$profile"
      printf 'Added %s to PATH in %s; open a new terminal to use it\n' "$bin_dir" "$profile"
    fi ;;
esac

if [ -n "$target" ]; then
  touch "$config"
  { grep -v '^EMU_ADB_TUNNEL_TARGET=' "$config" || true; } > "$config.new"
  printf 'EMU_ADB_TUNNEL_TARGET=%s\n' "$target" >> "$config.new"
  mv "$config.new" "$config"
  printf 'Tunnel target set to %s in %s\n' "$target" "$config"
elif [ ! -f "$config" ]; then
  printf 'No tunnel target yet; run: ./install.sh --target user@host\n'
fi
