#!/usr/bin/env bash
# Refresh the pinned template derivation hashes in tests/template-*-drv.expected.
#
# Each template-*-drv check pins the hash of a template's x86_64-linux dev
# shell, so ANY change that alters it (a nixpkgs bump, a lock update, an edit
# to a template) turns the check red until the .expected file is updated. This
# script asks Nix for each check; a check that still passes is left alone, and
# for one that fails we copy the "actual:" hash out of its error message into
# the .expected file.
#
# Run it from the repo root after deliberately changing a template or its
# inputs, then review `git diff tests/` before committing: a hash you did not
# expect to move is a regression, not something to paper over.
#
# Usage: ci/update-template-drv-hashes.sh

set -euo pipefail

repo_root=$(git rev-parse --show-toplevel)
cd "$repo_root"

nix_command=(nix --extra-experimental-features 'nix-command flakes')
templates=(claude-code nvim-dev pi-agent opencode)
changed=0

for template in "${templates[@]}"; do
  check="template-${template}-drv"
  expected_file="tests/${check}.expected"

  # Evaluating the check's drvPath is enough: the hash comparison happens at
  # eval time, so nothing gets built. Running it as the `if` condition keeps
  # a mismatch (which makes nix exit non-zero) from stopping the script under
  # `set -e`; we read the hash out of the error output instead.
  if eval_output=$("${nix_command[@]}" eval --raw ".#checks.x86_64-linux.${check}.drvPath" 2>&1); then
    echo "unchanged: ${check}"
    continue
  fi

  actual_hash=$(sed -n 's/^[[:space:]]*actual:[[:space:]]*//p' <<<"$eval_output" | head -n 1)
  if [ -z "$actual_hash" ]; then
    # Failed for some other reason (a real eval error, no network, …): show
    # it rather than writing a bogus hash.
    echo "error: ${check} failed without reporting a new hash:" >&2
    echo "$eval_output" >&2
    exit 1
  fi

  printf '%s\n' "$actual_hash" >"$expected_file"
  echo "updated:   ${check} -> ${actual_hash}"
  changed=1
done

if [ "$changed" -eq 1 ]; then
  echo
  echo "Review with: git diff tests/*.expected"
fi
