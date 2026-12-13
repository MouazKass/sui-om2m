# scripts/env.sh - the LIVE deployment (package v10), for scripts and shells.
#
#   . scripts/env.sh        (from any directory; it finds the repo itself)
#
# Nothing is hard-coded here: every id comes from the generated deployment files,
#   deploy/v8/deployment.env   registries, cluster, caps, tokens (v8 = the type root)
#   deploy/v9/deployment.env   PKG_V9, PKG_V10, COUNCIL, upgrade txs
#   deploy/inventory.tsv       the nodes and their addresses
# so a new deployment only has to regenerate those files.
#
# Package ids after the compatible upgrades v8 -> v9 -> v10:
#   PKG          = PKG_V10, the CALL target (newest code);
#   PKG_ORIGINAL = PKG_V8,  the TYPE root: Move types, event types and dynamic-field
#                  keys keep the v8 id (e.g. "$PKG_ORIGINAL::failover::Cluster").
#
# Admin caps (identity, policy, token issuer, cluster) are held by the 3-of-5
# council, and the publisher's genesis trust cap is revoked, so admin actions go
# through scripts/v9/council.sh; the *_ADMIN_CAP / ISSUER_CAP ids below are for
# reading only. The retired v1..v7 ids are in scripts/env.legacy.sh.

_SUI_OM2M_REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

for _f in deploy/v8/deployment.env deploy/v9/deployment.env; do
  if [ -f "$_SUI_OM2M_REPO/$_f" ]; then
    # shellcheck disable=SC1090
    . "$_SUI_OM2M_REPO/$_f"
  else
    echo "ERROR: scripts/env.sh: missing $_f" >&2
    return 1 2>/dev/null || exit 1
  fi
done
[ -n "${PKG_V10:-}" ] || { echo "ERROR: scripts/env.sh: PKG_V10 not in deploy/v9/deployment.env" >&2; return 1 2>/dev/null || exit 1; }

export PKG="${PKG_V11:-$PKG_V10}"   # newest package
export PKG_ORIGINAL="$PKG_V8"

# Names used by older scripts and docs, mapped onto the generated ones.
export IDENTITY_REG="$ID_REG"
export IDENTITY_REG_ISV="$ID_REG_ISV"
export TR_ADMIN_CAP="$TRUST_ADMIN_CAP"            # revoked (council proposal 5); history only
export CLUSTER_CAP="$CLUSTER_ADMIN_CAP"           # held by the council
export CAP_TOKEN_RPI3="$TOKEN_SUI_PROTECTED_CNT"  # rpi3's token for sui-protected-cnt
export TOKEN="$TOKEN_SUI_PROTECTED_CNT"
export CAP_TOKEN_RPI3_DAC="$TOKEN_SUI_DAC_AE"     # rpi3's token for the DAC-protected AE

export CLOCK=0x6
export GAS="${GAS:-20000000}"
export ME=0xb87fb2af21e29dd292d5b557b92d95a544794a589620f4b437f2247f075d6a1e   # the publisher

# Node addresses (RPI1..RPIn) and their own trust AdminCaps (ADMINCAP_RPI1..), from
# the inventory, so a rebuilt node only has to be updated there.
# shellcheck source=lib/inventory.sh
INVENTORY="${INVENTORY:-$_SUI_OM2M_REPO/deploy/inventory.tsv}"
. "$_SUI_OM2M_REPO/scripts/lib/inventory.sh"
inv_load
for _n in "${INV_ALL[@]}"; do
  _u=$(printf '%s' "$_n" | tr '[:lower:]' '[:upper:]')
  [ -n "${INV_ADDR[$_n]:-}" ] && export "$_u=${INV_ADDR[$_n]}"
  _cv=$(inv_cap_var "$_n")
  [ -n "${!_cv:-}" ] && export "ADMINCAP_$_u=${!_cv}"
done
unset _f _n _u _cv
