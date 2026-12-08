set -euo pipefail
crystal-alpha build --release --no-debug proof/tables_bench.cr -o w/tables && w/tables
for v in before after; do (cd w/$v && crystal-alpha build --release --no-debug bench/kernels/kernels_bench.cr -o ../bench_$v); done
for r in 1 2 3; do for v in before after; do echo "== $v run $r"; w/bench_$v 8 2>/dev/null | grep '"armv8-crc"'| grep median; done; done
