#!/usr/bin/env bash
# Follows Wingman's loop on the testnets: the leader's Swap on Base Sepolia, the Reactive transaction on Lasna that
# reacted to it, and the executor's callback on Base Sepolia.
#
#   bash script/trace.sh --status   check what would stall the loop silently: subscription, wiring, fees, WETH
#
# Needs cast (Foundry) and jq, and .env with BASE_SEPOLIA_RPC_URL, LASNA_RPC_URL, REACTIVE and EXECUTOR. Variables
# already in the environment win over .env, and the first line for a name wins, the way forge reads .env.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Network constants, as in script/Config.sol.
SYSTEM=0x8888888888888888888888888888888888888888 # Reactive system contract on Lasna
PROXY=0x476F44b11F5C942c58f4c8E3d0300E5710743585  # Reactive callback proxy on Base Sepolia
WETH=0x4200000000000000000000000000000000000006   # WETH9 predeploy on Base Sepolia

usage() {
  sed -n 's/^#   //p' "${BASH_SOURCE[0]}" >&2
  exit 2
}

die() {
  echo "trace.sh: $*" >&2
  exit 2
}

load_env() {
  local line key
  local -A seen=()
  [ -f "$ROOT/.env" ] || die "no .env in $ROOT (copy .env.example)"
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    [[ $line =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    key=${BASH_REMATCH[1]}
    [ -z "${seen[$key]:-}" ] || continue
    seen[$key]=1
    [ -n "${!key+set}" ] || export "$key=${BASH_REMATCH[2]}"
  done < "$ROOT/.env"
  for key in BASE_SEPOLIA_RPC_URL LASNA_RPC_URL REACTIVE EXECUTOR; do
    [ -n "${!key:-}" ] || die "$key is empty: set it in .env"
  done
}

base() { cast "$@" --rpc-url "$BASE_SEPOLIA_RPC_URL"; }
lasna() { cast "$@" --rpc-url "$LASNA_RPC_URL"; }
lower() { tr '[:upper:]' '[:lower:]' <<< "$1"; }
# A decimal number from cast, without the "[1e18]" note it adds to large values.
number() { awk 'NR == 1 { print $1 }' <<< "$1"; }
# Whole-number comparison of decimal strings of any size: a >= b.
ge() { [ ${#1} -gt ${#2} ] || { [ ${#1} -eq ${#2} ] && [[ ! $1 < $2 ]]; }; }
ether() { cast from-wei "$1" | sed -E 's/(\.[0-9]*[1-9])0+$/\1/; s/\.0+$//'; }

PROBLEMS=0
report() { # name, ok|problem, detail
  if [ "$2" = ok ]; then
    printf '  %-28s OK       %s\n' "$1" "$3"
  else
    printf '  %-28s PROBLEM  %s\n' "$1" "$3"
    PROBLEMS=$((PROBLEMS + 1))
  fi
}

# Reads an address from a contract, lowercased; empty when the call fails (no contract there, or the wrong one).
read_address() { # base|lasna, contract, signature
  "$1" call "$2" "$3" 2> /dev/null | tr '[:upper:]' '[:lower:]' || true
}

status_report() {
  local reactive executor active set_executor sender balance debt owner max_trade weth_balance allowance
  reactive=$(lower "$REACTIVE")
  executor=$(lower "$EXECUTOR")
  echo "Status (REACTIVE $REACTIVE on Lasna, EXECUTOR $EXECUTOR on Base Sepolia)"

  active=$(lasna rpc rnk_getFilters 2> /dev/null | jq -r --arg r "$reactive" '
    [.TopicFilters[]?.Configs[]? | select((.Contract | ascii_downcase) == $r) | .Active]
    | if length == 0 then "absent" elif all then "active" else "inactive" end' 2> /dev/null) || active=unknown
  case $active in
    active) report "Subscription" ok "registered and active on Lasna" ;;
    inactive) report "Subscription" problem "registered but inactive: WingmanReactive owes lREACT" ;;
    absent) report "Subscription" problem "not registered on Lasna (deployed moments ago, or REACTIVE is wrong)" ;;
    *) report "Subscription" problem "could not read rnk_getFilters from $LASNA_RPC_URL" ;;
  esac

  set_executor=$(read_address lasna "$REACTIVE" "executor()(address)")
  if [ "$set_executor" = "$executor" ]; then
    report "WingmanReactive's executor" ok "EXECUTOR"
  elif [ -z "$set_executor" ]; then
    report "WingmanReactive's executor" problem "cannot read executor() on Lasna: is REACTIVE right?"
  elif [ "$set_executor" = 0x0000000000000000000000000000000000000000 ]; then
    report "WingmanReactive's executor" problem "not set yet: run script 04"
  else
    report "WingmanReactive's executor" problem "$set_executor, not EXECUTOR"
  fi

  sender=$(read_address base "$EXECUTOR" "_CALLBACK_SENDER()(address)")
  if [ "$sender" = "$reactive" ]; then
    report "Executor's callback sender" ok "REACTIVE"
  elif [ -z "$sender" ]; then
    report "Executor's callback sender" problem "cannot read the executor on Base Sepolia: is EXECUTOR right?"
  else
    report "Executor's callback sender" problem "$sender, not REACTIVE: the executor would refuse every callback"
  fi

  balance=$(lasna balance "$REACTIVE" 2> /dev/null) || balance=""
  debt=$(number "$(lasna call "$SYSTEM" "debt(address)(uint256)" "$REACTIVE" 2> /dev/null || true)")
  if [ -n "$balance" ] && [ "$balance" != 0 ] && [ "$debt" = 0 ]; then
    report "WingmanReactive fees" ok "$(ether "$balance") lREACT, no debt"
  else
    report "WingmanReactive fees" problem "balance ${balance:-?} wei, debt ${debt:-?} wei: fund it, then coverDebt()"
  fi

  balance=$(base balance "$EXECUTOR" 2> /dev/null) || balance=""
  debt=$(number "$(base call "$PROXY" "debt(address)(uint256)" "$EXECUTOR" 2> /dev/null || true)")
  if [ -n "$balance" ] && [ "$balance" != 0 ] && [ "$debt" = 0 ]; then
    report "Executor fees" ok "$(ether "$balance") ETH, no debt"
  else
    report "Executor fees" problem "balance ${balance:-?} wei, debt ${debt:-?} wei: fund it, then coverDebt()"
  fi

  owner=$(read_address base "$EXECUTOR" "OWNER()(address)")
  max_trade=$(number "$(base call "$EXECUTOR" "limits()(uint256,uint256,uint256,uint256,uint256)" 2> /dev/null || true)")
  if [ -z "$owner" ] || [ -z "$max_trade" ]; then
    report "Follower's WETH" problem "cannot read the executor's owner and limits"
  else
    weth_balance=$(number "$(base call "$WETH" "balanceOf(address)(uint256)" "$owner" 2> /dev/null || true)")
    allowance=$(number "$(base call "$WETH" "allowance(address,address)(uint256)" "$owner" "$EXECUTOR" 2> /dev/null || true)")
    if [ -n "$weth_balance" ] && [ -n "$allowance" ] && ge "$weth_balance" "$max_trade" && ge "$allowance" "$max_trade"; then
      report "Follower's WETH" ok "$(ether "$weth_balance") WETH, $(ether "$allowance") approved (a copy buy is at most $(ether "$max_trade"))"
    else
      report "Follower's WETH" problem "balance ${weth_balance:-?}, allowance ${allowance:-?}: both must be at least maxPerTrade $max_trade"
    fi
  fi

  [ "$PROBLEMS" -eq 0 ]
}

for tool in cast jq; do command -v "$tool" > /dev/null || die "$tool is required"; done
case "${1:-}" in
  --status)
    load_env
    status_report
    ;;
  *) usage ;;
esac
