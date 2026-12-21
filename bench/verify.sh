#!/bin/bash
# Every local check for a PR, on a throwaway instance: CI can't boot a VM.
# Usage: make verify (ORBIT_VERIFY_MIN_FREE sets the memory floor, 25%).
# Builds the checkout, boots it, runs devflow, reverts each imagegc.sh guard and
# requires the test to fail, then runs the low-disk path through the supervisor.
# The shared VM isn't touched, and the instance is removed however this ends.
# Free swap says little (macOS keeps it full long after memory is back), so the
# floor goes by memory_pressure.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1
INST=verify
X="$HOME/.orbit-$INST"
D="$HOME/.orbit/vmm-$INST"
MIN_FREE=${ORBIT_VERIFY_MIN_FREE:-25}
OUT="$ROOT/bench/devflow/results-verify-summary.txt"
export ORBIT_INSTANCE=$INST ORBIT_GUEST="$X/guest" ORBIT_MEM_MIB=4096 ORBIT_CPUS=4 ORBIT_DISK_GB=20 ORBIT_WARN_FREE_GB=1 ORBIT_VM_WARN_FREE_GB=1 ORBIT_NOTIFY=0
# (Both warning levels at 1 GB: a Mac that is low already would clean up on its
# own in the middle of the checks.)
export DOCKER_HOST="unix://$D/docker.sock"
GUEST=(docker run --rm -i --privileged --pid=host alpine:3.22 nsenter -t 1 -m --)
failed=0

free_pct() { memory_pressure | awk '/free percentage/ { print int($NF) }'; }
say() { echo "$*" | tee -a "$OUT"; }
result() { # result <PASS|FAIL> <what>
  say "$1  $2"
  [ "$1" = PASS ] || failed=1
}
up() { "$X/bin/vmm-up.sh" >/dev/null 2>&1 || { result FAIL "VM didn't start"; exit 1; }; }
stop() { "$X/bin/vmm-up.sh" --stop >/dev/null 2>&1; }
# The guard stopped the VM: don't start it again for the next step.
enough_memory() {
  [ -e "$X/out-of-memory" ] || return 0
  result FAIL "stopped early: memory ran out"
  say "== verify: FAIL"
  exit 1
}

now=$(free_pct)
[ "$now" -ge "$MIN_FREE" ] || { echo "only ${now}% of memory free (need ${MIN_FREE}%+); not starting" >&2; exit 1; }
[ ! -e "$D" ] && [ ! -e "$X" ] || { echo "$D or $X exists: is another run going?" >&2; exit 1; }

guard=
cleanup() {
  [ -z "$guard" ] || kill "$guard" 2>/dev/null
  local sup vm
  sup=$(cat "$D/run.pid" 2>/dev/null)
  vm=$(cat "$D/vmm.pid" 2>/dev/null)
  [ ! -x "$X/bin/vmm-up.sh" ] || stop
  # A guest that hangs ignores the shutdown. Left running, it would write into
  # the next run's records.
  case "$(ps -o command= -p "${vm:-0}" 2>/dev/null)" in "$X/bin/orbit-vmm "*) kill -KILL "$vm" ;; esac
  # After Ctrl-C it may still be writing a crash record there.
  for _ in $(seq 1 60); do [ -n "$sup" ] && kill -0 "$sup" 2>/dev/null || break; sleep 0.5; done
  rm -rf "$X" "$D"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

: > "$OUT"
say "commit $(git rev-parse --short HEAD)$(git diff --quiet HEAD -- . || echo ' (with uncommitted changes)')"
if lint=$(make lint test 2>&1); then result PASS "make lint test"
else
  echo "$lint" | tail -20
  result FAIL "make lint test"
  exit 1
fi

mkdir -p "$X/cache"
cp "$HOME"/.orbit/cache/* "$X/cache/" 2>/dev/null # Alpine drops old packages, so a pinned kernel can 404
make build >/dev/null 2>&1 || { result FAIL "make build"; exit 1; }
ORBIT_BIN="$X/bin" ./scripts/install.sh >/dev/null 2>&1 || { result FAIL "install"; exit 1; }
ORBIT_HOME="$X" ./scripts/fetch-guest.sh >/dev/null 2>&1 || { result FAIL "guest build"; exit 1; }
up

( while sleep 15; do
    pct=$(free_pct)
    [ "$pct" -lt "$MIN_FREE" ] || continue
    echo "memory free fell to ${pct}%; stopping the VM" >&2
    touch "$X/out-of-memory"
    stop
    exit
  done ) &
guard=$!

# devflow: its own lines go to the terminal, the total to the summary.
bench/devflow/devflow.sh "$INST" -H "$DOCKER_HOST" | tee "$X/devflow.out"
total=$(tail -1 "$X/devflow.out" | sed 's/.*: //')
case $total in *" 0 fail") result PASS "devflow: $total" ;; *) result FAIL "devflow: $total" ;; esac
grep '^FAIL' "$X/devflow.out" >> "$OUT"
enough_memory

# Each guard must be what keeps the test green.
mutant() { # mutant <what> <sed expression>
  "${GUEST[@]}" sh -c "sed '$2' /etc/orbit/imagegc.sh > /run/gc-m; chmod +x /run/gc-m
    ! cmp -s /etc/orbit/imagegc.sh /run/gc-m" || { result FAIL "mutant has no effect: $1"; return; }
  if "${GUEST[@]}" sh -s /run/gc-m < bench/devflow/imagegc-test.sh >/dev/null 2>&1; then
    result FAIL "imagegc-test misses: $1"
  else result PASS "imagegc-test catches: $1"; fi
}
mutant "no in-use check" '/grep -qxF/d'
mutant "no stopped-age check" '/-lt "$stopped_before"/d'
mutant "no restart: always check" 's/\[ "$2" != always \] && //'
mutant "no kind check" 's/ && \[ -z "${3:-}" \]//'
mutant "containers outside the reference" '/if \[ -n "$ref" \]; then case/d'
mutant "no build date check" '/digits "$created"/d'
mutant "no arrival date check" 's/--filter "until=${hours}h" \${ref/${ref/'
mutant "no argument check" '/^case /d'

enough_memory

[ -f "$X/bin/update-state" ] && result PASS "supervisor looked up the latest release" ||
  result FAIL "supervisor didn't look up the latest release"

report=$("$X/bin/orbit" report --no-open </dev/null)
rm -f "$HOME/$(sed -n 's/^Saved ~\/\([^,]*\),.*/\1/p' <<< "$report")"
grep -q 'VM: running' <<< "$report" && result PASS "orbit report on a running VM" ||
  result FAIL "orbit report on a running VM"

# The low-disk path, through the real supervisor. Its first disk check is 30 s
# after the guest answers. The level is well above the Mac's free space, which
# grows once the VM stops. A stand-in osascript records notifications.
mkdir -p "$X/shim"
printf '#!/bin/sh\ntouch "%s"\n' "$X/notified" > "$X/shim/osascript"
chmod +x "$X/shim/osascript"
export PATH="$X/shim:$PATH"
old_image() {
  printf 'FROM scratch\nCOPY <<EOF /gc\nverify\nEOF\n' |
    docker build -q --no-cache --build-arg SOURCE_DATE_EPOCH=1000000000 -t orbittest/verify:old - >/dev/null
}
has_old() { docker image inspect orbittest/verify:old >/dev/null 2>&1; }
logged() { grep -c "$1" "$D/watchdog.log"; }
low=$(( $(df -g "$D" | awk 'NR == 2 { print $4 }') + 50 ))
old_image
stop
ORBIT_WARN_FREE_GB=$low ORBIT_IMAGE_GC_DAYS=0 ORBIT_NOTIFY=1 up
for _ in $(seq 1 30); do [ "$(logged 'Mac disk has')" = 0 ] || break; sleep 2; done
sleep 2
if [ "$(logged 'Mac disk has')" = 0 ]; then result FAIL "low disk: the supervisor never noticed"
elif has_old && [ "$(logged 'removing unused images')" = 0 ]; then result PASS "low disk, ORBIT_IMAGE_GC_DAYS=0: nothing removed"
else result FAIL "low disk, ORBIT_IMAGE_GC_DAYS=0: something ran"; fi
[ -e "$X/notified" ] && result PASS "low disk: notifies" || result FAIL "low disk: no notification"
stop
rm -f "$X/notified"
ORBIT_WARN_FREE_GB=$low up
for _ in $(seq 1 30); do has_old || break; sleep 2; done
if has_old; then result FAIL "low disk: old image still there after 60 s"
else result PASS "low disk: old image removed by the supervisor"; fi
[ ! -e "$X/notified" ] && result PASS "ORBIT_NOTIFY=0: no notification" || result FAIL "ORBIT_NOTIFY=0: notified"
sleep 35 # one more disk check
[ "$(logged 'removing unused images')" = 1 ] && result PASS "low disk: ran once, not on the next check" ||
  result FAIL "low disk: ran $(logged 'removing unused images') times"
grep -aq 'fstrim' "$D/console.log" && result PASS "low disk: trimmed" || result FAIL "low disk: no trim"

enough_memory

# The data disk filling up with room on the Mac: this one grows too, keeping
# what's on it. Runs every 20 s here, to see the age limit come down.
old_image
stop
before=$(logged 'removing unused images')
rm -f "$X/notified"
ORBIT_DISK_GB=30 ORBIT_WARN_FREE_GB=1 ORBIT_VM_WARN_FREE_GB=100 ORBIT_IMAGE_GC_EVERY_S=20 ORBIT_NOTIFY=1 up
size=$("${GUEST[@]}" df -m /data | awk 'NR == 2 { print $2 }')
[ "$size" -gt 28000 ] && result PASS "data disk grew to ${size} MiB" || result FAIL "data disk is ${size} MiB"
reserved=$("${GUEST[@]}" tune2fs -l /dev/vda | awk '/^Reserved block count/ { print $NF }')
[ "$reserved" = 131072 ] && result PASS "512 MiB reserved for root" || result FAIL "$reserved blocks reserved for root"
for _ in $(seq 1 45); do has_old || break; sleep 2; done
has_old && result FAIL "low data disk: old image still there" || result PASS "low data disk: old image removed"
[ -e "$X/notified" ] && result PASS "low data disk: notifies" || result FAIL "low data disk: no notification"
for _ in $(seq 1 45); do [ "$(logged 'older than 3 days')" = 0 ] || break; sleep 2; done
[ "$(logged 'older than 3 days')" != 0 ] && result PASS "still low: age limit comes down" ||
  result FAIL "still low: age limit stayed"
stop
ORBIT_DISK_GB=25 up
size2=$("${GUEST[@]}" df -m /data | awk 'NR == 2 { print $2 }')
[ "$size2" = "$size" ] && result PASS "data disk never shrinks" || result FAIL "data disk went from $size to $size2 MiB"

enough_memory

# A hung guest: its control agent stops answering pings. The crash record
# says what the Mac was doing, and gets the crash report even when macOS
# writes it minutes later (the next run copies it in).
stop
ORBIT_PING_SECS=5 up
sleep 10 # hangs count from the supervisor's first answered ping, tried every 5 s
"${GUEST[@]}" sh -c 'kill -STOP $(pgrep -f "^/usr/bin/socat VSOCK-LISTEN:1025")'
for _ in $(seq 1 60); do [ "$(logged 'unexpected stop')" = 0 ] || break; sleep 2; done
crash=$(find "$D/crashes" -mindepth 1 -maxdepth 1 -type d | sort | tail -1)
if [ "$(logged 'guest hung')" = 0 ] || [ -z "$crash" ]; then result FAIL "hang: not detected"
elif grep -q 'memory free percentage' "$crash/host.txt" && grep -q 'VMM threads' "$crash/host.txt"; then
  result PASS "hang: the record says what the Mac was doing"
else result FAIL "hang: no Mac state in the record"; fi
ORBIT_PING_SECS=5 up
for _ in $(seq 1 120); do ls "$crash"/*.ips >/dev/null 2>&1 && break; sleep 5; done
ls "$crash"/*.ips >/dev/null 2>&1 && result PASS "hang: crash report in the record" ||
  result FAIL "hang: no crash report in the record after 10 min"

enough_memory
[ "$failed" = 0 ] && say "== verify: pass" || say "== verify: FAIL"
echo "paste into the PR: $OUT"
exit "$failed"
