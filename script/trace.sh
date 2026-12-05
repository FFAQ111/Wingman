#!/usr/bin/env bash
# Follows Wingman's loop on the testnets: the trade on Base Sepolia that set it off (the leader's buy, the leader's
# Transfer that moves a held token out, or any trade whose Sync reaches a take-profit or stop-loss line), the Reactive
# transaction on Lasna that reacted to it, and the executor's callback on Base Sepolia.
#
#   bash script/trace.sh <tx hash>  follow the trade in that Base Sepolia transaction to its callback, timed
#   bash script/trace.sh --recent N the last N trades WingmanReactive sent a callback for, with their latency
#   bash script/trace.sh --status   check what would stall the loop silently: subscriptions, following, wiring, fees,
#                                   WETH, and whether WingmanReactive tracks TOKEN's position (run 07 or 08 only then)
#
# The origin transaction hash links the hops: WingmanReactive puts it in the callback payload, so it appears in the
# system contract's CallbackRequest on Lasna, and the executor indexes it in CallbackHandled. A hop that has not
# appeared yet is polled for up to TRACE_WAIT_SECONDS (default 180). A transaction that sets off more than one callback
# (one that both buys and moves a held token out, say) shows only its first.
#
# Needs cast (Foundry) and jq, and .env with BASE_SEPOLIA_RPC_URL, LASNA_RPC_URL, REACTIVE and EXECUTOR (TOKEN too for
# its position in --status). Variables
# already in the environment win over .env, and the first line for a name wins, the way forge reads .env.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Network constants, as in script/Config.sol.
BASE_SEPOLIA_CHAIN_ID=84532
SYSTEM=0x8888888888888888888888888888888888888888 # Reactive system contract on Lasna
PROXY=0x476F44b11F5C942c58f4c8E3d0300E5710743585  # Reactive callback proxy on Base Sepolia
WETH=0x4200000000000000000000000000000000000006   # WETH9 predeploy on Base Sepolia
# eth_getLogs block ranges the public RPCs accept. sepolia.base.org: at most 200. lasna-rpc.rnk.dev: its nodes differ
# (50,000 passed and 30,000 was the stated maximum on the same day), so a window well below both.
BASE_LOG_RANGE=200
LASNA_LOG_RANGE=10000
BASESCAN=https://sepolia.basescan.org/tx/
REACTSCAN=https://lasna.reactscan.net/tx/
# IWingmanExecutor.Status, in order; the enum only grows at the end.
STATUS_NAMES=(Bought Duplicate NotFactoryPool NotWethPool NotLaunched NotBuy LeaderTooSmall LeaderSold Holding
  MaxPositions DailyCap NoFunds PriceDrift Exited NoPosition ExitSlippage TriggerNotMet)
Q112=5192296858534827628530496329220096 # 2^112: prices are UQ112x112, WETH per smallest token unit times 2^112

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
read_address() { # base|lasna, contract, signature, arguments...
  "$1" call "$2" "$3" "${@:4}" 2> /dev/null | tr '[:upper:]' '[:lower:]' || true
}

# rnk_getFilters lists every subscription on Lasna (about 4 MB), so --status fetches it once into this file.
FILTERS_FILE=""
cleanup() { [ -z "$FILTERS_FILE" ] || rm -f "$FILTERS_FILE"; }
trap cleanup EXIT

# Whether WingmanReactive holds the subscription with exactly these criteria on Base Sepolia, and whether it is active:
# active, inactive, absent, or unknown when rnk_getFilters could not be read. Each filter reads
# {Uid, ChainId, Contract, Topics[4], Configs[{Contract, RvmId, Active}]}, with null for "any".
filter_state() { # contract|null, topic0, topic1, topic2, topic3 (lowercase hex, or null)
  jq -r --arg r "$(lower "$REACTIVE")" --arg c "$1" --arg t0 "$2" --arg t1 "$3" --arg t2 "$4" --arg t3 "$5" \
    --argjson chain "$BASE_SEPOLIA_CHAIN_ID" '
    def matches($want; $got): if $want == "null" then $got == null else ($got // "" | ascii_downcase) == $want end;
    [.TopicFilters[]
      | select(.ChainId == $chain and matches($c; .Contract) and matches($t0; .Topics[0])
        and matches($t1; .Topics[1]) and matches($t2; .Topics[2]) and matches($t3; .Topics[3]))
      | .Configs[]? | select((.Contract | ascii_downcase) == $r) | .Active]
    | if length == 0 then "absent" elif all then "active" else "inactive" end' "$FILTERS_FILE" 2> /dev/null ||
    echo unknown
}

subscription_report() { # name, filter_state arguments...
  local name=$1
  shift
  case $(filter_state "$@") in
    active) report "$name" ok "subscribed and active on Lasna" ;;
    inactive) report "$name" problem "subscribed but inactive: WingmanReactive owes lREACT" ;;
    absent) report "$name" problem "not registered (deployed moments ago, setExecutor not run, or REACTIVE is wrong)" ;;
    *) report "$name" problem "could not read rnk_getFilters from $LASNA_RPC_URL" ;;
  esac
}

# TOKEN's position: held by the executor, tracked by WingmanReactive, and its pool's Sync subscription active. Step 07
# is followed only once all three hold; with no position (not bought yet, or already sold) there is nothing to follow.
position_report() {
  local tokens pool state recorded current
  tokens=$(number "$(base call "$EXECUTOR" "positionOf(address)(uint256,uint256,uint256)" "$TOKEN" 2> /dev/null || true)")
  if [ -z "$tokens" ]; then
    report "Position in TOKEN" problem "cannot read positionOf(TOKEN) on the executor"
    return 0
  fi
  if [ "$tokens" = 0 ]; then
    report "Position in TOKEN" ok "none (not bought yet, or already exited)"
    return 0
  fi
  pool=$(read_address lasna "$REACTIVE" "poolOf(address)(address)" "$TOKEN")
  if [ -z "$pool" ] || [ "$pool" = 0x0000000000000000000000000000000000000000 ]; then
    report "Position in TOKEN" problem \
      "the executor holds $tokens but WingmanReactive has not seen PositionOpened yet: wait a few seconds before step 07"
    return 0
  fi
  state=$(filter_state "$pool" "$SYNC" null null null)
  case $state in
    active)
      # The exit's benchmark is what WingmanReactive recorded; step 07's rehearsal uses the pool's reserves instead.
      recorded=$(lasna call "$REACTIVE" "reservesOf(address)(uint112,uint112)" "$pool" 2> /dev/null |
        awk '{ printf "%s ", $1 }') || recorded=""
      current=$(base call "$pool" "getReserves()(uint112,uint112,uint32)" 2> /dev/null |
        awk 'NR <= 2 { printf "%s ", $1 }') || current=""
      if [ -n "$recorded" ] && [ "$recorded" = "$current" ]; then
        report "Position in TOKEN" ok "executor holds $tokens; WingmanReactive tracks pool $pool (Sync active), benchmark = reserves now"
      else
        report "Position in TOKEN" problem "WingmanReactive's benchmark (${recorded:-?}) is not the pool's reserves now (${current:-?}): a Sync not seen yet, or missed; steps 07 and 08 rehearse with the reserves now"
      fi
      exit_report "$pool" "$current"
      ;;
    absent) report "Position in TOKEN" problem "WingmanReactive tracks pool $pool, but its Sync subscription is not active yet" ;;
    inactive) report "Position in TOKEN" problem "the Sync subscription on $pool is inactive: WingmanReactive owes lREACT" ;;
    *) report "Position in TOKEN" problem "could not read rnk_getFilters from $LASNA_RPC_URL" ;;
  esac
}

# How far the pool's price is from TOKEN's take-profit and stop-loss lines, and whether a leader exit is waiting for a
# retry. Ratios in floating point (jq): enough for a percentage.
exit_report() { # pool, "reserve0 reserve1 " of the pool now
  local lines take_profit stop_loss weth_side token_side reserves tracked away
  lines=$(base call "$EXECUTOR" "positionOf(address)(uint256,uint256,uint256)" "$TOKEN" 2> /dev/null |
    awk 'NR >= 2 { printf "%s ", $1 }') || lines=""
  read -r take_profit stop_loss <<< "$lines"
  read -r -a reserves <<< "$2"
  if [ -z "$take_profit" ] || [ "${#reserves[@]}" -ne 2 ]; then
    report "Exit lines" problem "cannot read the position's lines or the pool's reserves"
    return 0
  fi
  if [[ $(lower "$WETH") < $(lower "$TOKEN") ]]; then
    weth_side=${reserves[0]} token_side=${reserves[1]}
  else
    weth_side=${reserves[1]} token_side=${reserves[0]}
  fi
  away=$(jq -nr --argjson tp "$take_profit" --argjson sl "$stop_loss" --argjson w "$weth_side" --argjson t "$token_side" \
    --argjson q "$Q112" '($w * $q / $t) as $price
      | def pct: (. * 10 | round) / 10;
      (if $price >= $tp then "at or over take profit" else "take profit +\(($tp / $price - 1) * 100 | pct)% away" end)
      + ", " +
      (if $price <= $sl then "at or under stop loss" else "stop loss -\((1 - $sl / $price) * 100 | pct)% away" end)') ||
    away="?"
  report "Exit lines" ok "$away"
  tracked=$(lasna call "$REACTIVE" \
    "trackedOf(address)(address,uint32,uint32,uint32,uint256,uint256,(uint112,uint112),(uint112,uint112),(uint112,uint112),uint32)" \
    "$1" 2> /dev/null | sed -n 7p) || tracked=""
  case $tracked in
    "") report "Leader exit" problem "cannot read trackedOf on Lasna: a WingmanReactive from before 12/5?" ;;
    "(0, 0)") ;;
    *) report "Leader exit" ok "pending: retried once the price is back at its estimate $tracked" ;;
  esac
}

status_report() {
  local reactive executor leader leader_topic set_executor sender balance debt owner max_trade weth_balance allowance
  reactive=$(lower "$REACTIVE")
  executor=$(lower "$EXECUTOR")
  echo "Status (REACTIVE $REACTIVE on Lasna, EXECUTOR $EXECUTOR on Base Sepolia)"

  # The four subscriptions every run needs, each checked on its own: one missing would let buys work and exits never
  # happen, with nothing else to show it.
  FILTERS_FILE=$(mktemp)
  lasna rpc rnk_getFilters > "$FILTERS_FILE" 2> /dev/null || : > "$FILTERS_FILE"
  leader=$(read_address lasna "$REACTIVE" "LEADER()(address)")
  if [ -n "$leader" ]; then
    leader_topic=$(lower "$(cast to-uint256 "$leader")")
    subscription_report "Leader buys" null "$SWAP" null "$leader_topic" null
    subscription_report "Leader exits" null "$TRANSFER" "$leader_topic" null null
  else
    report "Leader buys and exits" problem "cannot read LEADER() on Lasna: is REACTIVE right?"
  fi
  subscription_report "Positions opened" "$executor" "$POSITION_OPENED" null null null
  subscription_report "Positions closed" "$executor" "$POSITION_CLOSED" null null null
  case $(lasna call "$REACTIVE" "following()(bool)" 2> /dev/null || true) in
    true) report "Following" ok "leader buys are copied" ;;
    false) report "Following" problem "stopped by stopFollowing(): leader buys are not copied; resumeFollowing() restarts" ;;
    *) report "Following" problem "cannot read following() on Lasna: a WingmanReactive from before 12/5, or REACTIVE is wrong" ;;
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
  max_trade=$(number "$(base call "$EXECUTOR" "limits()(uint256,uint256,uint256,uint256,uint256,uint256,uint256,uint256)" \
    2> /dev/null || true)")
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

  [ -z "${TOKEN:-}" ] || position_report

  [ "$PROBLEMS" -eq 0 ]
}

block_time() { "$1" block "$2" -f timestamp 2> /dev/null; } # base|lasna, block number
utc() { date -u -d "@$1" '+%Y-%m-%d %H:%M:%S UTC'; }

# eth_getLogs as a JSON array, retried: a load-balanced public RPC can refuse a range that ends at a head one of its
# nodes has not reached yet.
LAST_LOGS_ERROR=""
get_logs() { # base|lasna, cast logs arguments...
  local chain=$1 out _ error
  shift
  for _ in 1 2 3; do
    out=$("$chain" logs --json "$@" 2> /dev/null) || true
    if jq -e 'type == "array"' <<< "$out" > /dev/null 2>&1; then
      printf '%s' "$out"
      return 0
    fi
    sleep 2
  done
  # A failed query would otherwise look like "not found yet"; say why, once per distinct error.
  error=$(jq -r '.errors[0].message // empty' <<< "$out" 2> /dev/null | cut -c1-200) || true
  if [ "$error" != "$LAST_LOGS_ERROR" ]; then
    echo "trace.sh: eth_getLogs on $chain failed: ${error:-no answer}" >&2
    LAST_LOGS_ERROR=$error
  fi
  return 1
}

# The Reactive hop: the system contract's CallbackRequest from REACTIVE to EXECUTOR whose payload carries the origin
# hash, searched backwards from Lasna's head. A window that starts before the origin transaction ends the search.
# Sets REQUEST to "<tx hash> <block>" once found.
find_request() { # origin tx hash (lowercase), origin timestamp
  local to from found start_time
  to=$(lasna block-number 2> /dev/null) || return 0
  while [ "$to" -gt 0 ] && [ "$(date +%s)" -lt "$DEADLINE" ]; do
    from=$((to > LASNA_LOG_RANGE ? to - LASNA_LOG_RANGE + 1 : 1))
    found=$(get_logs lasna --address "$SYSTEM" --from-block "$from" --to-block "$to" "$CALLBACK_REQUEST" \
      "$(cast to-uint256 "$BASE_SEPOLIA_CHAIN_ID")" "$(cast to-uint256 "$REACTIVE")" "$(cast to-uint256 "$EXECUTOR")" |
      jq -r --arg hash "${1#0x}" \
        'map(select(.data | ascii_downcase | contains($hash)))[0] // empty | "\(.transactionHash) \(.blockNumber)"') ||
      return 0
    if [ -n "$found" ]; then
      REQUEST="${found% *} $(cast to-dec "${found#* }")"
      return 0
    fi
    start_time=$(block_time lasna "$from") || return 0
    [ "$start_time" -ge "$2" ] || return 0
    to=$((from - 1))
  done
}

# The callback hop: the executor's CallbackHandled whose txHash topic is the origin, searched forward from the origin's
# block in windows the public RPC accepts. NEXT_BASE_BLOCK keeps the position between polls. Sets CALLBACK to
# "<tx hash> <block> <status index>" once found.
find_callback() { # origin tx hash (lowercase)
  local head to found data
  head=$(base block-number 2> /dev/null) || return 0
  while [ "$NEXT_BASE_BLOCK" -le "$head" ] && [ "$(date +%s)" -lt "$DEADLINE" ]; do
    to=$((NEXT_BASE_BLOCK + BASE_LOG_RANGE - 1 < head ? NEXT_BASE_BLOCK + BASE_LOG_RANGE - 1 : head))
    found=$(get_logs base --address "$EXECUTOR" --from-block "$NEXT_BASE_BLOCK" --to-block "$to" "$CALLBACK_HANDLED" |
      jq -r --arg hash "$1" \
        'map(select(.topics[2] | ascii_downcase == $hash))[0] // empty | "\(.transactionHash) \(.blockNumber) \(.data)"') ||
      return 0
    if [ -n "$found" ]; then
      read -r -a found <<< "$found"
      data=${found[2]#0x}
      CALLBACK="${found[0]} $(cast to-dec "${found[1]}") $(cast to-dec "0x${data:64:64}")"
      return 0
    fi
    NEXT_BASE_BLOCK=$((to + 1))
  done
}

trace_one() { # origin tx hash
  local tx receipt origin_block origin_time hop shown_request="" shown_callback="" fields seconds
  tx=$(lower "$1")
  [[ $tx =~ ^0x[0-9a-f]{64}$ ]] || die "not a transaction hash: $1"
  receipt=$(base receipt "$tx" --async --json 2> /dev/null) || die "no receipt for $tx on Base Sepolia (yet?)"
  [ "$(jq -r .status <<< "$receipt")" = 0x1 ] || die "$tx reverted on Base Sepolia"
  origin_block=$(cast to-dec "$(jq -r .blockNumber <<< "$receipt")")
  origin_time=$(block_time base "$origin_block")
  if ! jq -e --arg swap "$SWAP" --arg transfer "$TRANSFER" \
    'any(.logs[]; .topics[0] == $swap or .topics[0] == $transfer)' <<< "$receipt" > /dev/null; then
    echo "note: this transaction emitted no Swap and no Transfer, so there is no trade in it to follow"
  fi
  printf '%-12s %-13s block %-10s %s\n%-12s %s%s\n' "Trade" "Base Sepolia" "$origin_block" \
    "$(utc "$origin_time")" "" "$BASESCAN" "$tx"

  REQUEST="" CALLBACK="" NEXT_BASE_BLOCK=$origin_block
  DEADLINE=$(($(date +%s) + ${TRACE_WAIT_SECONDS:-180}))
  while :; do
    [ -n "$REQUEST" ] || find_request "$tx" "$origin_time"
    [ -n "$CALLBACK" ] || find_callback "$tx"
    if [ -n "$REQUEST" ] && [ -z "$shown_request" ]; then
      read -r -a fields <<< "$REQUEST"
      seconds=$(($(block_time lasna "${fields[1]}") - origin_time))
      printf '%-12s %-13s block %-10s +%ss\n%-12s %s%s\n' "Reactive" "Lasna" "${fields[1]}" "$seconds" \
        "" "$REACTSCAN" "${fields[0]}"
      shown_request=1
    fi
    if [ -n "$CALLBACK" ] && [ -n "$shown_request" ] && [ -z "$shown_callback" ]; then
      read -r -a fields <<< "$CALLBACK"
      seconds=$(($(block_time base "${fields[1]}") - origin_time))
      printf '%-12s %-13s block %-10s +%ss  %s\n%-12s %s%s\n' "Callback" "Base Sepolia" "${fields[1]}" "$seconds" \
        "${STATUS_NAMES[${fields[2]}]:-status ${fields[2]}}" "" "$BASESCAN" "${fields[0]}"
      shown_callback=1
    fi
    [ -z "$shown_callback" ] || return 0
    [ "$(date +%s)" -lt "$DEADLINE" ] || break
    sleep 3
  done

  [ -n "$shown_request" ] || printf '%-12s %-13s not found after %ss\n' "Reactive" "Lasna" "${TRACE_WAIT_SECONDS:-180}"
  if [ -n "$CALLBACK" ]; then
    hop="found (${CALLBACK%% *}), but the Lasna hop above is missing"
  else
    hop="not found after ${TRACE_WAIT_SECONDS:-180}s"
  fi
  printf '%-12s %-13s %s\n\n' "Callback" "Base Sepolia" "$hop"
  status_report || true
  return 1
}

# The last N callback requests from WingmanReactive, newest first, each followed to its callback without waiting.
# CallbackRequest's data is abi.encode(version, abi.encode(config)), and the payload inside the config starts with
# the callback's selector (onLeaderSwap or onExit), address(0), eventId, txHash: LeaderSwap and Exit both begin with
# eventId and txHash, so the origin hash sits at hex characters 714-777 of the data (after "0x") for either, which
# the first testnet run confirmed for onLeaderSwap.
recent() { # n
  local n=$1 to from logs item origin lasna_tx lasna_block receipt origin_block origin_time reactive_s callback_s
  local -a items=() batch=() fields=() latencies=()
  [[ $n =~ ^[1-9][0-9]*$ ]] || die "--recent needs a positive number"
  to=$(lasna block-number) || die "cannot reach $LASNA_RPC_URL"
  while [ "${#items[@]}" -lt "$n" ] && [ "$to" -gt 0 ]; do
    from=$((to > LASNA_LOG_RANGE ? to - LASNA_LOG_RANGE + 1 : 1))
    logs=$(get_logs lasna --address "$SYSTEM" --from-block "$from" --to-block "$to" "$CALLBACK_REQUEST" \
      "$(cast to-uint256 "$BASE_SEPOLIA_CHAIN_ID")" "$(cast to-uint256 "$REACTIVE")" "$(cast to-uint256 "$EXECUTOR")") || break
    mapfile -t batch < <(jq -r 'reverse[] | "\(.transactionHash) \(.blockNumber) 0x\(.data[714:778])"' <<< "$logs")
    items+=("${batch[@]}")
    # Earlier windows cannot hold requests once this one starts before WingmanReactive existed.
    [ "$(lasna codesize "$REACTIVE" --block "$from" 2> /dev/null || echo 0)" -gt 0 ] || break
    to=$((from - 1))
  done
  [ "${#items[@]}" -gt 0 ] || {
    echo "No callback requests from WingmanReactive $REACTIVE yet."
    return 1
  }

  printf '%-68s %-10s %-10s %s\n' "Trade (Base Sepolia)" "Reactive" "Callback" "Status"
  for item in "${items[@]:0:n}"; do
    read -r lasna_tx lasna_block origin <<< "$item"
    origin=$(lower "$origin")
    receipt=$(base receipt "$origin" --async --json 2> /dev/null) || {
      printf '%-68s %s\n' "$origin" "(no receipt on Base Sepolia)"
      continue
    }
    origin_block=$(cast to-dec "$(jq -r .blockNumber <<< "$receipt")")
    origin_time=$(block_time base "$origin_block")
    reactive_s=$(($(block_time lasna "$(cast to-dec "$lasna_block")") - origin_time))
    CALLBACK="" NEXT_BASE_BLOCK=$origin_block DEADLINE=$(($(date +%s) + 20))
    find_callback "$origin"
    if [ -n "$CALLBACK" ]; then
      read -r -a fields <<< "$CALLBACK"
      callback_s=$(($(block_time base "${fields[1]}") - origin_time))
      latencies+=("$callback_s")
      printf '%-68s %-10s %-10s %s\n' "$origin" "+${reactive_s}s" "+${callback_s}s" \
        "${STATUS_NAMES[${fields[2]}]:-status ${fields[2]}}"
    else
      printf '%-68s %-10s %-10s %s\n' "$origin" "+${reactive_s}s" "-" "no callback found (Lasna: $lasna_tx)"
    fi
  done

  if [ "${#latencies[@]}" -gt 0 ]; then
    mapfile -t latencies < <(printf '%s\n' "${latencies[@]}" | sort -n)
    printf '\nTrade -> callback over %s trades: min %ss, median %ss, max %ss\n' "${#latencies[@]}" \
      "${latencies[0]}" "${latencies[$(((${#latencies[@]} - 1) / 2))]}" "${latencies[-1]}"
  fi
}

for tool in cast jq; do command -v "$tool" > /dev/null || die "$tool is required"; done
CALLBACK_REQUEST=$(cast sig-event "CallbackRequest(uint256,address,address,uint8,bytes)")
CALLBACK_HANDLED=$(cast sig-event "CallbackHandled(bytes32,bytes32,uint256,uint8)")
SWAP=$(cast sig-event "Swap(address,uint256,uint256,uint256,uint256,address)")
TRANSFER=$(cast sig-event "Transfer(address,address,uint256)")
SYNC=$(cast sig-event "Sync(uint112,uint112)")
POSITION_OPENED=$(cast sig-event "PositionOpened(address,address,uint256,uint256,uint112,uint112,uint256,uint256)")
POSITION_CLOSED=$(cast sig-event "PositionClosed(address,address,uint256,uint256)")
case "${1:-}" in
  --status)
    load_env
    status_report
    ;;
  0x*)
    load_env
    trace_one "$1"
    ;;
  --recent)
    load_env
    recent "${2:-}"
    ;;
  *) usage ;;
esac
