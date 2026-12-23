#!/usr/bin/env bash
set -euo pipefail

echo "Testing bundled preset switching..."

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
preset_src_dir="${script_dir}/Sources/Resources/Presets"
preset_dest_dir="${HOME}/Library/Application Support/Radioform"
preset_dest_file="${preset_dest_dir}/preset.json"

mkdir -p "${preset_dest_dir}"

# Back up the live preset and restore it on exit so the test is non-destructive.
backup_file=""
if [[ -f "${preset_dest_file}" ]]; then
  backup_file="$(mktemp "${TMPDIR:-/tmp}/radioform-preset-backup.XXXXXX")"
  cp -p "${preset_dest_file}" "${backup_file}"
fi

post_preset_notification() {
  if command -v notifyutil >/dev/null 2>&1; then
    notifyutil -p com.radioform.preset.changed >/dev/null 2>&1 || true
  fi
}

cleanup() {
  if [[ -n "${backup_file}" && -f "${backup_file}" ]]; then
    local restore_tmp
    restore_tmp="$(mktemp "${preset_dest_dir}/.preset.restore.XXXXXX")"
    cp "${backup_file}" "${restore_tmp}"
    mv -f "${restore_tmp}" "${preset_dest_file}"
    rm -f "${backup_file}"
  else
    rm -f "${preset_dest_file}"
  fi
  post_preset_notification
}
# Restore exactly once, on exit; signals only trigger the exit.
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

shopt -s nullglob
preset_files=("${preset_src_dir}"/*.json)
if (( ${#preset_files[@]} == 0 )); then
  echo "No preset files found in ${preset_src_dir}" >&2
  exit 1
fi

for src in "${preset_files[@]}"; do
  preset="$(basename "${src}" .json)"
  echo "Applying ${preset}..."

  # Atomic write: temp file in the same directory, then rename over destination.
  tmp_file="$(mktemp "${preset_dest_dir}/.preset.test.XXXXXX")"
  cp "${src}" "${tmp_file}"
  mv -f "${tmp_file}" "${preset_dest_file}"
  post_preset_notification
  sleep 1.5
done

echo "Preset switch test complete."
