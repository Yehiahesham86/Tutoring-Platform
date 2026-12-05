#!/usr/bin/env bash
# Usage: plan-fingerprint.sh <tfplan>   (run in the Terraform root)
# Fingerprint of what a saved plan would change: address + actions + new values
# of every changed resource, keys sorted -> sha256. Two plans made from the same
# code against the same AWS give the same fingerprint, so an apply job can
# prove it applies the plan the reviewer saw without copying the plan file.
# Fails if the plan deletes or replaces anything (adopt must only create/update).
# Writes fingerprint.txt and, in GitHub Actions, output `fingerprint`.
set -euo pipefail
plan="${1:?usage: plan-fingerprint.sh <tfplan>}"

terraform show -json "$plan" \
  | jq -S -c '[.resource_changes[]?
                | select(.change.actions != ["no-op"])
                | {address, actions: .change.actions, after: .change.after}]
              | sort_by(.address)' > plan-changes.json

if jq -e 'any(.[]; .actions | index("delete"))' plan-changes.json > /dev/null; then
  echo "::error::Plan deletes or replaces resources:"
  jq -r '.[] | select(.actions | index("delete")) | "  \(.address) \(.actions)"' plan-changes.json
  echo "Not adopting automatically. Check docs/STATE.md scenario 9."
  exit 1
fi

sha256sum plan-changes.json | cut -c1-64 > fingerprint.txt
rm -f plan-changes.json
echo "plan fingerprint: $(cat fingerprint.txt)"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "fingerprint=$(cat fingerprint.txt)" >> "$GITHUB_OUTPUT"
fi
