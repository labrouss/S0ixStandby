#!/bin/bash
# wex-csb-failure.sh — decode WhateverXe's first-hang CSB capture (TGLCSBFailure0,
# schema 307) from the registry root, printing only redacted values.
# Run after a natural GPU hang, while the machine is still responsive, before reboot.
#   ./wex-csb-failure.sh            # all six engines (index 0 = RCS)
#   IOREG_FILE=dump.txt ./wex-csb-failure.sh   # decode a saved "ioreg -lw0 -d 1" text
set -u
src() { if [ -n "${IOREG_FILE:-}" ]; then cat "$IOREG_FILE"; else ioreg -lw0 -d 1; fi; }
OUT=$(src)

echo "== presence =="
for k in TGLCSB12Live TGLCSBFailure0 TGLHangPreStop0 TGLSubmitHistory0 TGLHangPreStopReady TGLHangBatchCaptureReady; do
  v=$(printf '%s\n' "$OUT" | grep -m1 "\"$k\" = " | sed -E 's/.*" = //')
  case "$k" in
    TGLCSBFailure0|TGLCSB12Live|TGLHangPreStop0|TGLSubmitHistory0) [ -n "$v" ] && echo "$k: present" || echo "$k: absent";;
    *) echo "$k: ${v:-absent}";;
  esac
done

HEX=$(printf '%s\n' "$OUT" | grep -m1 '"TGLCSBFailure0" = <' | sed -E 's/.*= <([0-9a-fA-F]*)>.*/\1/')
[ -z "$HEX" ] && exit 0

perl -e '
my $b = pack("H*", $ARGV[0]);
my $len = length $b;
my ($schema, $count) = unpack("Q<Q<", $b);
print "\n== TGLCSBFailure0 ==\nbytes $len, schema $schema, engines $count\n";
my $E = 1456;                                  # sizeof(Engine)
sub red { my $v = shift; (($v >> 47) == 0x1FFFF) ? "<kptr>" : sprintf("0x%x", $v) }
for my $i (0 .. $count - 1) {
  my $o = 16 + $i * $E;
  last if $o + $E > $len;
  my @q = unpack("Q<28", substr($b, $o, 224));
  my $nh = substr($b, $o + 352, 16);
  my $hw = substr($b, $o + 496, 192);
  my $tail = $q[26] & 0xFFFFFFFF;
  my $complete = ($q[10] == 0x80 && $q[11] == 16 && $q[13] == 0xC0 && $q[27] == 4) ? "yes" : "NO";
  printf "\n-- engine %d%s --\n", $i, $i == 0 ? " (RCS)" : "";
  printf "q[1] sw head %s  q[2] error %s  q[3] consumed %s  q[4] retries %s  q[5] fallback %s\n",
    map { red($_) } @q[1,2,3,4,5];
  printf "q[6] resets %s  q[7] lastRaw %s  q[9] hwReady %s\n", map { red($_) } @q[6,7,9];
  printf "read lengths: streamer q[10]=%d nativeHead q[11]=%d hwsp q[13]=%d tail q[27]=%d -> complete: %s\n",
    @q[10,11,13,27], $complete;
  printf "q[26] HWSP tail (dword 0x2f) 0x%x\n", $tail;
  print  "native head: ", join(" ", map { red($_) } unpack("Q<2", $nh)), "\n";
  print  "HWSP CSB entries (0x40..0x9f):\n";
  my @e = unpack("Q<12", substr($hw, 0x40, 96));
  for my $n (0 .. 11) { printf "  [%2d] %s\n", $n, red($e[$n]) }
}
' "$HEX"
