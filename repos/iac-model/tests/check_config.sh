#!/usr/bin/env bash
# ansible-config validate doesn't know plugin options, so assert the effective values instead.
set -euo pipefail
out=$(ansible-config dump -t callback --only-changed 2>/dev/null)
grep -q 'result_format(.*ansible.cfg) = yaml' <<<"$out" \
  || { echo "FAIL: callback result_format is not yaml - is the ansible.cfg key spelled right?"; exit 1; }
echo "ok: result_format = yaml"
