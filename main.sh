#!/usr/bin/env bash
set -euo pipefail

GRUB_CFG="/boot/grub/grub.cfg"
GRUB_DEFAULT_FILE="/etc/default/grub"
NEED_UPDATE=true

die() { echo "Error: $*" >&2; exit 1; }
info() { echo "$*" >&2; }

require_root() {
  if [[ $EUID -ne 0 ]]; then
    die "This script must be run as root."
  fi
}

backup_grub_default() {
  local ts
  ts=$(date +%Y%m%d-%H%M%S)
  cp -a "$GRUB_DEFAULT_FILE" "${GRUB_DEFAULT_FILE}.bak-${ts}"
}

# Return list of full entry paths usable by grub-set-default
# e.g. "Advanced options for Ubuntu>Ubuntu, with Linux 6.8.0-31-generic"
list_entries() {
  [[ -r "$GRUB_CFG" ]] || die "Cannot read $GRUB_CFG"
  awk '
    BEGIN {
      in_sub=0; subname="";
    }
    # submenu "Advanced options for Ubuntu" { ... }
    $0 ~ /^[[:space:]]*submenu[[:space:]]+\'"'"'[^'"'"']+\'"'"'/ {
      # capture submenu name
      match($0, /submenu[[:space:]]+\'"'"'([^'"'"']+)\'"'"'/, m)
      if (m[1] ~ /Advanced options for Ubuntu/) {
        in_sub=1; subname=m[1];
      } else {
        in_sub=0; subname="";
      }
    }
    # close brace may end submenu; track roughly
    /^{/ { if (in_sub) depth++ }
    /}/ { if (in_sub) { depth--; if (depth<=0) {in_sub=0; subname=""} } }

    # menuentry "Ubuntu, with Linux 6.8.0-31-generic" ...
    $0 ~ /^[[:space:]]*menuentry[[:space:]]+\'"'"'[^'"'"']+\'"'"'/ {
      match($0, /menuentry[[:space:]]+\'"'"'([^'"'"']+)\'"'"'/, t)
      title=t[1]
      if (in_sub && subname!="") {
        print subname ">" title
      } else {
        print title
      }
    }
  ' "$GRUB_CFG"
}

# Show kernels similar to grubby --info=ALL
cmd_info_all() {
  local i=0
  while IFS= read -r line; do
    echo "index=$i title=$line"
    ((i++))
  done < <(list_entries | grep -E "with Linux [0-9]")
}

# Resolve entry by version string (substring match against "with Linux <ver>")
resolve_entry_by_version() {
  local ver="$1"
  list_entries | grep -E "with Linux .*${ver}" | head -n1 || true
}

# Resolve entry by index
resolve_entry_by_index() {
  local idx="$1"
  list_entries | nl -v0 -ba | awk -v i="$idx" '$1==i { $1=""; sub(/^[ \t]+/,""); print; }'
}

# Set default entry via grub-set-default
set_default_entry() {
  local entry="$1"
  [[ -n "$entry" ]] || die "Kernel entry not found."
  info "Setting default GRUB entry to: $entry"
  grub-set-default "$entry"
  grub-editenv list || true
}

# Print current default (best-effort)
cmd_default_kernel() {
  # Try saved_entry
  local saved
  saved=$(grub-editenv list 2>/dev/null | sed -n 's/^saved_entry=//p' || true)
  if [[ -n "$saved" ]]; then
    echo "saved_entry=$saved"
  else
    echo "saved_entry=(not set; GRUB will boot first entry)"
  fi

  # Try to extract kernel version from running system as a hint
  echo "running_kernel=$(uname -r)"
}

# Add args to GRUB_CMDLINE_LINUX_DEFAULT (idempotent)
cmd_add_args() {
  local add="$1"
  [[ -f "$GRUB_DEFAULT_FILE" ]] || die "Missing $GRUB_DEFAULT_FILE"
  backup_grub_default

  # Extract current value
  local cur
  cur=$(sed -n -E 's/^GRUB_CMDLINE_LINUX_DEFAULT="(.*)"/\1/p' "$GRUB_DEFAULT_FILE")
  # Tokenize existing and new
  # Build a set (assoc array requires bash >=4)
  declare -A S=()
  for tok in $cur; do S["$tok"]=1; done
  for tok in $add; do S["$tok"]=1; done

  local out=""
  for k in "${!S[@]}"; do
    # Preserve order roughly by appending; order not critical for kernel
    out+=" $k"
  done
  out="${out# }"

  # Replace line
  sed -i -E "s|^GRUB_CMDLINE_LINUX_DEFAULT=\".*\"|GRUB_CMDLINE_LINUX_DEFAULT=\"${out}\"|" "$GRUB_DEFAULT_FILE"
  echo "GRUB_CMDLINE_LINUX_DEFAULT=\"${out}\""
}

# Remove args from GRUB_CMDLINE_LINUX_DEFAULT
cmd_remove_args() {
  local rm="$1"
  [[ -f "$GRUB_DEFAULT_FILE" ]] || die "Missing $GRUB_DEFAULT_FILE"
  backup_grub_default

  local cur
  cur=$(sed -n -E 's/^GRUB_CMDLINE_LINUX_DEFAULT="(.*)"/\1/p' "$GRUB_DEFAULT_FILE")

  # Build removal set
  declare -A R=()
  for tok in $rm; do R["$tok"]=1; done

  local out=""
  for tok in $cur; do
    if [[ -z "${R[$tok]+x}" ]]; then
      out+=" $tok"
    fi
  done
  out="${out# }"

  sed -i -E "s|^GRUB_CMDLINE_LINUX_DEFAULT=\".*\"|GRUB_CMDLINE_LINUX_DEFAULT=\"${out}\"|" "$GRUB_DEFAULT_FILE"
  echo "GRUB_CMDLINE_LINUX_DEFAULT=\"${out}\""
}

usage() {
cat <<'EOF'
ugrubby - grubby-like helper for Ubuntu (GRUB2)

USAGE:
  ugrubby --default-kernel
  ugrubby --info=ALL
  ugrubby --set-default <kernel-version>
  ugrubby --set-default-index <n>
  ugrubby --args "<arg1 arg2 ...>"
  ugrubby --remove-args "<arg1 arg2 ...>"
  ugrubby --no-update  (place before other flags to skip update-grub)

NOTES:
  * --set-default takes a version substring (e.g. 6.8.0-31-generic).
    It selects the first GRUB menuentry containing "with Linux <version>".
  * --set-default-index uses the order shown in --info=ALL (0-based).
  * --args / --remove-args edit GRUB_CMDLINE_LINUX_DEFAULT and back up the file.
  * By default, after changes this runs 'update-grub' unless --no-update is used.
EOF
}

main() {
  require_root

  # Parse --no-update first
  if [[ "${1-}" == "--no-update" ]]; then
    NEED_UPDATE=false
    shift
  fi

  case "${1-}" in
    --default-kernel)
      cmd_default_kernel
      ;;
    --info=ALL)
      cmd_info_all
      ;;
    --set-default)
      shift || die "Missing version"
      ver="$1"
      entry=$(resolve_entry_by_version "$ver")
      [[ -n "$entry" ]] || die "No GRUB entry matched version: $ver"
      set_default_entry "$entry"
      ;;
    --set-default-index)
      shift || die "Missing index"
      idx="$1"
      [[ "$idx" =~ ^[0-9]+$ ]] || die "Index must be a non-negative integer"
      entry=$(resolve_entry_by_index "$idx")
      [[ -n "$entry" ]] || die "No entry at index $idx"
      set_default_entry "$entry"
      ;;
    --args)
      shift || die "Missing args"
      cmd_add_args "$1"
      CHANGED=1
      ;;
    --remove-args)
      shift || die "Missing args"
      cmd_remove_args "$1"
      CHANGED=1
      ;;
    -h|--help|"")
      usage
      exit 0
      ;;
    *)
      usage
      die "Unknown option: $1"
      ;;
  esac

  # Run update-grub if we edited /etc/default/grub and not suppressed
  if [[ "${CHANGED-0}" == "1" && "$NEED_UPDATE" == true ]]; then
    info "Running update-grub..."
    update-grub
  fi
}

main "$@"