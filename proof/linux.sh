set -uo pipefail
R="$PWD"; T="$(brew --repository amberframework/amber_cli)/scripts"; STD="$(brew --prefix crimson-knight/agent-crystal/agent-crystal)/share/agent-crystal/src"
case "$(uname -m)" in aarch64) FLOOR=armv8.0 MCPU=generic;; *) FLOOR=x86-64 MCPU=x86-64;; esac
gate() { ruby "$T/list_dispatched_functions.rb" "$STD" "${@:2}" > "$R/out/dispatched.txt"; ruby "$T/check_cpu_floor.rb" --floor $FLOOR --dispatched "$R/out/dispatched.txt" --reviewed "$T/cpu_floor_reviewed.txt" "$1"; echo "GATE exit $?"; }
# All of Mica, one program per version.
for v in before after; do
  mkdir -p w/$v/proof; { for f in "$R/w/$v"/src/mica/*.cr; do [ "$(basename $f)" = version.cr ] || echo "require \"../src/mica/$(basename $f .cr)\""; done; tail -n +2 proof/probe.cr; } > w/$v/proof/probe.cr
  (cd w/$v && crystal-alpha build --release --mcpu $MCPU proof/probe.cr -o "$R/w/probe_$v") && echo "== probe $v" && w/probe_$v && gate "$R/w/probe_$v" "$R/w/$v/src"
done
# amber 2.0.22 as the formula builds it, with each Mica.
curl -fsSL -o w/cli.tgz https://github.com/amberframework/amber_cli/releases/download/v2.0.22/amber_cli-source-2.0.22.tar.gz
echo "1a0c810ad1ee214a7a14292e2f5e5dcf3f9825fb8fd20bdbb99293ce29dd8f34  w/cli.tgz" | sha256sum -c - || exit 1
tar xzf w/cli.tgz -C w; cd w/amber_cli-2.0.22; minecart install --frozen --production --skip-ai-docs --skip-postinstall --skip-executables >/dev/null || exit 1
for v in locked after; do
  [ $v = after ] && { rm -rf lib/mica/src; cp -R "$R/w/after/src" lib/mica/src; }
  [ $v = after ] && [ $FLOOR = x86-64 ] && break
  CRYSTAL_OPTS="--mcpu $MCPU" AMBER_CLI_BUILD_COMMIT=994254882351 crystal-alpha build src/amber_cli.cr -Dwithout_openssl --release -o "$R/w/amber_$v" || exit 1
  echo "== amber, Mica $v"; gate "$R/w/amber_$v" "$PWD/src" "$PWD/lib" | cut -c1-400
done
cd "$R"
if [ $FLOOR = x86-64 ]; then
  objdump -d --no-show-raw-insn w/amber_locked > w/amber.s; gzip -c w/amber.s > out/amber.s.gz; nm w/amber_locked | grep -E 'CipherBlockChaining|AES_INSTR|ProcessorFeatures' > out/symbols.txt
  exit 0
fi
# qemu 8.2.2 whose Cortex-A53 has no CRC32 instructions (ID_AA64ISAR0 bits 19:16 cleared).
sudo apt-get update -q >/dev/null; sudo apt-get install -qy ninja-build pkg-config libglib2.0-dev python3-venv flex bison >/dev/null
curl -fsSL -o w/q.txz https://download.qemu.org/qemu-8.2.2.tar.xz
echo "847346c1b82c1a54b2c38f6edbd85549edeb17430b7d4d3da12620e2962bc4f3  w/q.txz" | sha256sum -c - || exit 1
tar xJf w/q.txz -C w; cd w/qemu-8.2.2; grep -n 'id_aa64isar0 = 0x00011120' target/arm/cpu64.c
sed -i 's/id_aa64isar0 = 0x00011120/id_aa64isar0 = 0x00001120/' target/arm/cpu64.c
(PATH=/usr/bin:/bin ./configure --target-list=aarch64-linux-user --disable-docs --disable-werror && PATH=/usr/bin:/bin make -j4) > "$R/out/qemu-build.log" 2>&1 || { tail -30 "$R/out/qemu-build.log"; exit 1; }
Q="$PWD/build/qemu-aarch64"; cd "$R"
for b in /bin/true w/probe_before w/probe_after "w/amber_locked --version" "w/amber_after --version"; do echo "== Cortex-A53 without CRC32: $b"; "$Q" -cpu cortex-a53 $b 2>&1 | tail -3; echo "exit ${PIPESTATUS[0]}"; done
bash proof/timing.sh
