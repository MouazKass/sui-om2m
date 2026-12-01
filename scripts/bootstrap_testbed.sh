#!/usr/bin/env bash
#
# bootstrap_testbed.sh - seed on-chain state for a set of CSE nodes on the live
# deployment (package v10), through the 3-of-5 council.
#
# For each node it registers the identity and adds the node to the trust
# registry; then it installs a policy and mints a CapToken for the sample
# resource and for the native dynamic-authorization target (C2). Since v9 every
# one of these is a council action (the council holds the identity, policy and
# issuer caps; the publisher's genesis trust cap is revoked), so each step is a
# council proposal: proposed by one member, approved by two others, executed.
#
#   scripts/bootstrap_testbed.sh <in-cse addr> <mn-cse-1 addr> <mn-cse-2 addr>
#
# Dry run by default: prints the council.sh calls and changes nothing.
#   RUN=1                 submit them (real testnet transactions, paid by the members)
#   PROPOSER=rpi1         member that proposes and executes
#   APPROVERS="rpi3 rpi5" members that approve (threshold 3 = proposer + 2)
#
# The five testbed nodes are already registered (ROLLOUT_V8.md / ROLLOUT_V9.md);
# use this for new nodes or a fresh deployment. For one-off actions, call
# scripts/v9/council.sh directly.

set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=env.sh
. "$REPO/scripts/env.sh"
COUNCIL_SH="$REPO/scripts/v9/council.sh"

[ $# -eq 3 ] || { sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
IN_CSE_ADDR=$1 MN1_ADDR=$2 MN2_ADDR=$3
for a in "$IN_CSE_ADDR" "$MN1_ADDR" "$MN2_ADDR"; do
  [[ "$a" =~ ^0x[0-9a-fA-F]{64}$ ]] || { echo "ERROR: '$a' is not a 0x Sui address (64 hex digits)" >&2; exit 2; }
done
PROPOSER="${PROPOSER:-rpi1}"
read -r -a APPROVERS <<< "${APPROVERS:-rpi3 rpi5}"
RUN="${RUN:-0}"

# OM2M-style resource path used in the demo flow.
SAMPLE_RES="/in-cse/AE-temp/cnt-readings"

# Resource governed by the NATIVE oneM2M dynamic-authorization path (C2).
#
# bench/provision_das.sh Part B creates an <AE> named sui-dac-ae carrying
# acpi=[acp_sui_dac] (grants nothing to the test originator) and
# daci=[sui-dac] (a <dynamicAuthorizationConsultation> pointing at the
# sui-das AE). An ordinary RETRIEVE of that AE therefore reaches the Sui DAS
# through OM2M itself rather than through a hand-crafted NOTIFY.
#
# NOTE the form of this key. DynamicAuthorizationSelector sends the DAS
# resourceEntity.getResourceID() -- the NON-hierarchical id -- not the
# hierarchical path, so the on-chain policy must be keyed by the id.
# provision_das.sh creates that AE with originator "Csui-dac-ae", which makes
# AEController set aeid = From and ri = "/" + CSE_ID + "/" + aeid. The id is
# therefore stable across reboots and this policy only has to be installed once.
# (Had the AE been created as admin:admin, OM2M would mint a random
# "/in-cse/CAE<random>" on every boot and this policy would miss.)
DAC_RES="/in-cse/Csui-dac-ae"

# council <action> [target] [text] [value] [value2] [value3]
# (argument meaning per action: see the header of scripts/v9/council.sh)
council() {
  local desc="$*"
  if [ "$RUN" != 1 ]; then
    echo "  [dry run] council.sh propose $PROPOSER $(printf "%q " "$@")"
    return 0
  fi
  local out pid s
  out=$(bash "$COUNCIL_SH" propose "$PROPOSER" "$@" 2>&1) || { echo "$out" >&2; exit 1; }
  pid=$(sed -n 's/^proposal_id //p' <<< "$out" | tail -1)
  [ -n "$pid" ] || { echo "$out" >&2; echo "ERROR: no proposal id for: $desc" >&2; exit 1; }
  for s in "${APPROVERS[@]}"; do
    bash "$COUNCIL_SH" approve "$s" "$pid" >/dev/null 2>&1 || { echo "ERROR: $s could not approve proposal $pid" >&2; exit 1; }
  done
  out=$(bash "$COUNCIL_SH" execute "$PROPOSER" "$pid" 2>&1) || { echo "$out" >&2; exit 1; }
  echo "  proposal $pid executed: $desc"
}

echo "Package $PKG (v10), council $COUNCIL; proposer $PROPOSER, approvers ${APPROVERS[*]}"
[ "$RUN" = 1 ] || echo "DRY RUN - nothing is submitted. Re-run with RUN=1 to submit."

echo "==> Register the nodes in identity (role 1 = IN-CSE, 2 = MN-CSE)"
council id-register "$IN_CSE_ADDR" in-cse   1
council id-register "$MN1_ADDR"    mn-cse-1 2
council id-register "$MN2_ADDR"    mn-cse-2 2

echo "==> Add the nodes to the trust registry (initial scores)"
council trust-add-node "$IN_CSE_ADDR" "" 100
council trust-add-node "$MN1_ADDR"    "" 75
council trust-add-node "$MN2_ADDR"    "" 60

echo "==> Install the policy for $SAMPLE_RES (min_trust 50, ops mask 3 = READ|WRITE)"
council policy-set 0x0 "$SAMPLE_RES" 50 3

echo "==> Mint a CapToken to MN-CSE-1 for $SAMPLE_RES (READ, 1 h, 1000 uses)"
EXPIRY=$(( $(date +%s) * 1000 + 3600000 ))
council token-mint "$MN1_ADDR" "$SAMPLE_RES" "$EXPIRY" 1000 1

echo "==> Install the policy for $DAC_RES (native dynamic-authorization target, C2)"
# Needed because the DAC path authorizes the AE resource itself, not the
# container used by the NOTIFY-based proof scripts.
council policy-set 0x0 "$DAC_RES" 50 3

echo "==> Mint a CapToken to the IN-CSE for $DAC_RES (READ, 1 h, 1000 uses)"
# The DAC probe originator resolves (via configuration/sui.mappings.properties)
# to a Sui address that must hold a CapToken for DAC_RES, else SuiDasService
# logs "No Sui mapping ..." and denies before ever touching the chain.
council token-mint "$IN_CSE_ADDR" "$DAC_RES" "$EXPIRY" 1000 1

echo ""
echo "==> Then map the DAC probe originator to that address + token in"
echo "    \$OM2M_HOME/configuration/sui.mappings.properties on the node:"
echo "      addr.Csensor-001=<sui address holding the CapToken>"
echo "      token.Csensor-001\\:\\:$DAC_RES=<CapToken object id>   (escape the colons: Properties splits on ':')"
echo "    and restart the CSE (SuiConfig reads that file at bundle start)."
