#!/usr/bin/env bash
# End-to-end tests for the silica CLI. Runs against a real compiler: the one in
# $SILICA_HOME/bin (downloaded on first use) or $SILICA_COMPILER.
#
#   tests/run.sh
#
# Build output goes to a temporary folder, which is removed afterwards.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
root="$(dirname "$here")"
cli="$root/silica"
work="$(mktemp -d "${TMPDIR:-/tmp}/silica-cli-tests.XXXXXX")"
trap 'rm -rf "$work"' EXIT

passed=0
failed=0
pass() { passed=$((passed + 1)); printf 'ok   %s\n' "$1"; }
fail() { failed=$((failed + 1)); printf 'FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/     /'; }

# expect <name> <expected-exit> <expected-stdout-or-empty> -- <command...>
expect() {
  local name="$1" want_ec="$2" want_out="$3"; shift 4
  local out ec
  out="$("$@" 2>"$work/stderr")"; ec=$?
  if [ "$ec" != "$want_ec" ]; then
    fail "$name" "exit $ec, wanted $want_ec; stderr:
$(cat "$work/stderr")"
  elif [ -n "$want_out" ] && [ "$out" != "$want_out" ]; then
    fail "$name" "stdout: $out
wanted: $want_out"
  else
    pass "$name"
  fi
}

# --- fixtures -------------------------------------------------------------

mkdir -p "$work/hello-world"
cat > "$work/hello-world/main.silica" <<'EOF'
fn main() -> atom {
    sequence proc[device_io]
        _: atom <- println("Hello, world!")
    produces
        pure :ok
    end
}
EOF

mkdir -p "$work/single"
cat > "$work/single/greet.silica" <<'EOF'
fn main() -> atom {
    sequence proc[device_io]
        _: atom <- println("greetings")
    produces
        pure :ok
    end
}
EOF

mkdir -p "$work/broken"
cat > "$work/broken/main.silica" <<'EOF'
fn main() -> atom {
    this is not silica
}
EOF

# A program on the standard library's FFI wrappers: its sidecar and C archive come from the
# library, not the project. The (:tcp) carrier binds a free loopback port and the program ends.
mkdir -p "$work/ffi-stdlib"
cat > "$work/ffi-stdlib/dangerous_listen.silica" <<'EOF'
module dangerous_listen;

use dangerous_tcp_carrier;

fn region_dump_limit() -> int64 {
    0
}

fn reporter(_report: string, state: { seen: int64 }) -> (:no_reply, { seen: int64 }) {
    (:no_reply, { seen: state.seen + 1 })
}

fn owner(msg: (:link_up, string) | (:accepted, dangerous_actor_ref, string) | (:rx, string) | (:tx_credit, int64) | (:tx_failed, atom) | (:link_down, atom),
         state: { up: int64 }) -> (:no_reply, { up: int64 }) {
    case msg of {
        (:link_up, _info: string) -> {
            sequence proc[concurrency, device_io]
                _: atom <- println("listening");
                _: boolean <- cast_exit(0)
            produces
                pure (:no_reply, { up: state.up + 1 })
            end
        };
        (:accepted, _conn: dangerous_actor_ref, _peer: string) -> (:no_reply, state);
        (:rx, _bytes: string) -> (:no_reply, state);
        (:tx_credit, _n: int64) -> (:no_reply, state);
        (:tx_failed, _why: atom) -> (:no_reply, state);
        (:link_down, _why2: atom) -> (:no_reply, state)
    }
}

fn main() -> int64 {
    sequence proc[concurrency, device_io]
        rep: actor_ref <- spawn({ seen: 0 }, reporter, stack_policy(0, :keep_last_message), state_policy(:keep_state_area));
        _: atom <- register_failure_reporter(rep);
        car: dangerous_actor_ref <- spawn_dangerous({ owner: actor_ref_of_word(0), fd: 0 - 1, rx_credit: 0, up: false, listening: false, link_spec: "" }, dangerous_tcp_carrier@carrier, stack_policy(0, :keep_last_message), state_policy(:keep_state_area));
        own: actor_ref <- spawn({ up: 0 }, owner, stack_policy(0, :keep_last_message), state_policy(:keep_state_area));
        _: boolean <- cast(car, (:open, own, "listen:0") impl ActorMessage {});
        code: int64 <- wait_for_exit()
    produces
        pure code
    end
}
EOF

echo "not a program" > "$work/notes.txt"

mkdir -p "$work/no-entry"
printf 'fn helper() -> atom {\n    :ok\n}\n' > "$work/no-entry/helper.silica"

# --- tests ----------------------------------------------------------------

expect "version"                        0 "" -- "$cli" version
expect "help"                           0 "" -- "$cli" help
expect "unknown command fails"          1 "" -- "$cli" frobnicate

# Pack a text file into a store backing. Checked here, without a compiler: the
# on-medium form is the one storelog.silica reads (4096-byte blocks, CRC-32C).
printf 'alpha\n\nbeta \r\n  \n' > "$work/lines.txt"
expect "sildat packs lines" 0 "wrote 2 lines in 1 block to $work/lines.sildat (capacity 4096)" \
  -- "$cli" sildat "$work/lines.txt" "$work/lines.sildat"
python3 - "$work/lines.sildat" <<'PY'
import struct, sys
path = sys.argv[1]
data = open(path, "rb").read()
assert len(data) == 4096, len(data)

def crc32c(buf):
    c = 0xFFFFFFFF
    for b in buf:
        c ^= b
        for _ in range(8):
            c = (c >> 1) ^ 0x82F63B78 if c & 1 else c >> 1
    return c ^ 0xFFFFFFFF

body = data[:12]
assert struct.unpack(">QI", body) == (0, 1), struct.unpack(">QI", body)
assert struct.unpack(">I", data[12:16])[0] == crc32c(body)
# record 0: length, seq 0, crc, then one :storage frame of the ETF string "alpha"
length, seq = struct.unpack(">IQ", data[16:28])
payload = data[32:32 + length]
assert seq == 0 and crc32c(data[16:28] + payload) == struct.unpack(">I", data[28:32])[0]
assert payload[:4] == b"\x00\x00\x80\x00"          # frame_seq 0, index 0 | last
assert payload[4:7] == b"\x01\x00\x01"              # :etf, schema 1
assert payload[7:9] == bytes([131, 109])            # ETF BINARY_EXT
assert struct.unpack(">I", payload[9:13])[0] == 5 and payload[13:18] == b"alpha"
# The next record is "beta " with its trailing space kept, and the blank lines gone.
nxt = 32 + length
nlen, nseq = struct.unpack(">IQ", data[nxt:nxt + 12])
npayload = data[nxt + 16:nxt + 16 + nlen]
assert nseq == 1 and crc32c(data[nxt:nxt + 12] + npayload) == struct.unpack(">I", data[nxt + 12:nxt + 16])[0]
assert npayload[13:] == b"beta "
assert data[nxt + 16 + nlen:].strip(b"\x00") == b""
PY
if [ $? -eq 0 ]; then pass "sildat backing layout"; else fail "sildat backing layout" "header, crc or payload mismatch"; fi

expect "sildat needs two paths" 1 "" -- "$cli" sildat "$work/lines.txt"
"$cli" sildat --capacity 1000 "$work/lines.txt" "$work/bad.sildat" >/dev/null 2>"$work/stderr"
if [ $? -eq 1 ] && grep -q "multiple of 4096" "$work/stderr"; then pass "sildat rejects a bad capacity"; else fail "sildat rejects a bad capacity" "$(cat "$work/stderr")"; fi
# Each short record is 34 bytes. 200 of them need a second block.
python3 -c 'open("'"$work"'/many.txt","wb").write(b"x\n"*200)'
"$cli" sildat --capacity 4096 "$work/many.txt" "$work/many.sildat" >/dev/null 2>"$work/stderr"
if [ $? -eq 1 ] && grep -q "does not fit" "$work/stderr"; then pass "sildat rejects an undersized capacity"; else fail "sildat rejects an undersized capacity" "$(cat "$work/stderr")"; fi
python3 -c 'open("'"$work"'/long.txt","wb").write(b"a"*4052 + b"\n")'
"$cli" sildat "$work/long.txt" "$work/long.sildat" >/dev/null 2>"$work/stderr"
if [ $? -eq 1 ] && grep -q "at most 4051" "$work/stderr"; then pass "sildat rejects a long line"; else fail "sildat rejects a long line" "$(cat "$work/stderr")"; fi
# A file into an existing directory takes the input's name with .sildat.
mkdir -p "$work/sd-one"
expect "sildat file into a directory" 0 "wrote 2 lines in 1 block to $work/sd-one/lines.sildat (capacity 4096)" \
  -- "$cli" sildat "$work/lines.txt" "$work/sd-one"
if cmp -s "$work/lines.sildat" "$work/sd-one/lines.sildat"; then pass "sildat file into a directory matches file to file"; else fail "sildat file into a directory matches file to file" "bytes differ"; fi
# A directory is packed file by file, subfolders kept; hidden and *.sildat inputs skipped.
mkdir -p "$work/sd-in/sub" "$work/sd-in/.hidden"
printf 'one\n' > "$work/sd-in/a.log"
printf 'two\nthree\n' > "$work/sd-in/sub/b.csv"
printf 'skip\n' > "$work/sd-in/.dot.txt"
printf 'skip\n' > "$work/sd-in/.hidden/c.txt"
cp "$work/lines.sildat" "$work/sd-in/old.sildat"
"$cli" sildat --capacity 8192 "$work/sd-in" "$work/sd-out" >"$work/stdout" 2>"$work/stderr"
if [ $? -eq 0 ] && [ "$(cd "$work/sd-out" && find . -type f | sort | tr '\n' ' ')" = "./a.sildat ./sub/b.sildat " ] \
   && [ "$(wc -c < "$work/sd-out/sub/b.sildat" | tr -d ' ')" = 8192 ] && grep -q "packed 2 files" "$work/stdout"; then
  pass "sildat packs a directory"
else
  fail "sildat packs a directory" "$(cat "$work/stdout" "$work/stderr"; find "$work/sd-out" -type f 2>/dev/null)"
fi
printf 'x\n' > "$work/sd-in/a.txt"
"$cli" sildat "$work/sd-in" "$work/sd-clash" >/dev/null 2>"$work/stderr"
if [ $? -eq 1 ] && grep -q "would both be written" "$work/stderr" && [ ! -e "$work/sd-clash" ]; then pass "sildat rejects clashing names"; else fail "sildat rejects clashing names" "$(cat "$work/stderr")"; fi
"$cli" sildat "$work/sd-in" "$work/lines.sildat" >/dev/null 2>"$work/stderr"
if [ $? -eq 1 ] && grep -q "must be a directory" "$work/stderr"; then pass "sildat directory to a file fails"; else fail "sildat directory to a file fails" "$(cat "$work/stderr")"; fi
mkdir -p "$work/sd-empty"
expect "sildat empty directory fails" 1 "" -- "$cli" sildat "$work/sd-empty" "$work/sd-empty-out"
expect "run without a path fails"       1 "" -- "$cli" run
expect "missing path fails"             1 "" -- "$cli" build "$work/does-not-exist"
expect "non-.silica file fails"         1 "" -- "$cli" build "$work/notes.txt"

# A Silica main returning :ok exits with :ok's atom index, 2.
expect "run example folder"             2 "Hello, world!" -- "$cli" run "$work/hello-world"
expect "run single file"                2 "greetings"     -- "$cli" run "$work/single/greet.silica"
expect "build with -o"                  0 ""              -- "$cli" build "$work/single/greet.silica" -o "$work/out/greet"
expect "built executable runs"          2 "greetings"     -- "$work/out/greet"
expect "compile error fails"            1 ""              -- "$cli" build "$work/broken"
expect "folder without entry fails"     1 ""              -- "$cli" build "$work/no-entry"
# The standard library is downloaded on demand when SILICA_STDLIB is not set.
expect "run stdlib FFI program"         0 "listening"     -- "$cli" run "$work/ffi-stdlib"
if [ -n "$(find "$work/ffi-stdlib" -not -path '*/.silica-build*' -name '*.a')" ]; then
  fail "FFI archive stays in the build folder" "$(find "$work/ffi-stdlib" -not -path '*/.silica-build*' -name '*.a')"
else
  pass "FFI archive stays in the build folder"
fi

# An unchanged project reuses its last program; any change, or --rebuild, compiles again.
# expect_step <name> <step word> <wanted 0|1>: whether the last command's stderr showed that step.
expect_step() {
  if grep -qE "^ *$2 " "$work/stderr"; then got=1; else got=0; fi
  if [ "$got" = "$3" ]; then pass "$1"; else fail "$1" "$(cat "$work/stderr")"; fi
}
expect "rerun unchanged folder"         2 "Hello, world!" -- "$cli" run "$work/hello-world"
expect_step "unchanged folder is not recompiled" Compiling 0
expect_step "unchanged folder reports Fresh"     Fresh     1
expect "rerun stdlib FFI program"       0 "listening"     -- "$cli" run "$work/ffi-stdlib"
expect_step "unchanged FFI program is not recompiled" Compiling 0
expect "rerun with --rebuild"           2 "Hello, world!" -- "$cli" run "$work/hello-world" --rebuild
expect_step "--rebuild recompiles"               Compiling 1
cp "$work/hello-world/main.silica" "$work/hello-main.orig"
sed 's/Hello, world!/Hello, again!/' "$work/hello-main.orig" > "$work/hello-world/main.silica"
expect "run after an edit"              2 "Hello, again!" -- "$cli" run "$work/hello-world"
expect_step "edited folder is recompiled"        Compiling 1
# Assembly that comes out the same keeps its object; a kept FFI archive is not built again.
printf '// a comment\n' >> "$work/hello-world/main.silica"
expect "run after a comment-only edit"  2 "Hello, again!" -- "$cli" run "$work/hello-world"
if grep -qE "Assembling hello-world \(0 of [0-9]+ changed\)" "$work/stderr"; then
  pass "unchanged assembly is not assembled again"
else
  fail "unchanged assembly is not assembled again" "$(cat "$work/stderr")"
fi
printf '// a comment\n' >> "$work/ffi-stdlib/dangerous_listen.silica"
expect "run FFI program after an edit"  0 "listening"     -- "$cli" run "$work/ffi-stdlib"
expect_step "kept FFI archive is not rebuilt"    Building  0
cp "$work/broken/"*.silica "$work/hello-world/main.silica"
expect "edit that breaks the build"     1 ""              -- "$cli" run "$work/hello-world"
cp "$work/hello-main.orig" "$work/hello-world/main.silica"
expect "run after a failed build"       2 "Hello, world!" -- "$cli" run "$work/hello-world"
expect_step "failed build is not reused"         Compiling 1
rm "$work/hello-world/.silica-build/hello-world/hello-world"
expect "run after the program is deleted" 2 "Hello, world!" -- "$cli" run "$work/hello-world"
expect_step "deleted program is rebuilt"         Compiling 1

# One build/run/test per project: <project>/.silica-build/.lock, gone when the command finishes.
hello_lock="$work/hello-world/.silica-build/.lock"
broken_lock="$work/broken/.silica-build/.lock"
if [ -e "$hello_lock" ]; then
  fail "successful build leaves no lock" "still $hello_lock"
else
  pass "successful build leaves no lock"
fi
expect "failed build for lock cleanup" 1 "" -- "$cli" build "$work/broken"
if [ -e "$broken_lock" ]; then
  fail "failed build leaves no lock" "still $broken_lock"
else
  pass "failed build leaves no lock"
fi

# A lock whose process is gone is leftover and must not stall the next build.
printf '9999999\n' > "$hello_lock"
expect "stale lock does not block a build" 2 "Hello, world!" -- "$cli" run "$work/hello-world"
if [ -e "$hello_lock" ]; then
  fail "stale lock is removed after a build" "still $hello_lock"
else
  pass "stale lock is removed after a build"
fi

# A live lock: the next command waits, then builds when the holder exits.
# Ignore INT/HUP so a signal meant for the waiter cannot take this pid down.
bash -c 'trap "" INT HUP; while true; do sleep 1; done' &
lock_holder=$!
printf '%s\n' "$lock_holder" > "$hello_lock"
"$cli" run "$work/hello-world" >"$work/lock-out" 2>"$work/lock-err" &
lock_waiter=$!
waited=0
while [ "$waited" -lt 25 ]; do
  if grep -q "another silica command is using this project" "$work/lock-err" 2>/dev/null; then
    break
  fi
  sleep 0.2
  waited=$((waited + 1))
done
if grep -q "another silica command is using this project (pid $lock_holder)" "$work/lock-err" 2>/dev/null; then
  pass "waits on a live lock"
else
  fail "waits on a live lock" "$(cat "$work/lock-err" 2>/dev/null)"
fi
kill -TERM "$lock_holder" 2>/dev/null
wait "$lock_holder" 2>/dev/null || true
wait "$lock_waiter"; lock_ec=$?
if [ "$lock_ec" = 2 ] && [ "$(cat "$work/lock-out")" = "Hello, world!" ]; then
  pass "builds after the lock is released"
else
  fail "builds after the lock is released" "exit $lock_ec; stdout: $(cat "$work/lock-out"); stderr: $(cat "$work/lock-err")"
fi
if [ -e "$hello_lock" ]; then
  fail "lock is gone after a waited-for build" "still $hello_lock"
else
  pass "lock is gone after a waited-for build"
fi

# A waiter that is killed must not steal the holder's lock.
bash -c 'trap "" INT HUP; while true; do sleep 1; done' &
lock_holder=$!
printf '%s\n' "$lock_holder" > "$hello_lock"
"$cli" build "$work/hello-world" >"$work/lock-int-out" 2>"$work/lock-int-err" &
lock_waiter=$!
waited=0
while [ "$waited" -lt 25 ]; do
  if grep -q "another silica command is using this project" "$work/lock-int-err" 2>/dev/null; then
    break
  fi
  sleep 0.2
  waited=$((waited + 1))
done
# SIGKILL: a waiter that never took the lock must not remove it (and SIGINT to
# a non-interactive bash that is in `sleep` is not always delivered).
kill -KILL "$lock_waiter" 2>/dev/null
wait "$lock_waiter" 2>/dev/null || true
if kill -0 "$lock_holder" 2>/dev/null \
   && [ -f "$hello_lock" ] && [ "$(cat "$hello_lock")" = "$lock_holder" ]; then
  pass "killed waiter leaves the holder's lock"
else
  fail "killed waiter leaves the holder's lock" "lock: $(cat "$hello_lock" 2>/dev/null); holder alive: $(kill -0 "$lock_holder" && echo yes || echo no); stderr: $(cat "$work/lock-int-err" 2>/dev/null)"
fi
kill -TERM "$lock_holder" 2>/dev/null
wait "$lock_holder" 2>/dev/null || true
rm -f "$hello_lock"

# Interrupting a command that holds the lock removes it.
cat > "$work/slow-compiler" <<'EOF'
#!/usr/bin/env bash
sleep 60
exit 1
EOF
chmod +x "$work/slow-compiler"
SILICA_COMPILER="$work/slow-compiler" "$cli" build "$work/hello-world" >"$work/lock-hold-out" 2>"$work/lock-hold-err" &
lock_holder=$!
waited=0
while [ "$waited" -lt 50 ]; do
  if [ -f "$hello_lock" ] && [ "$(cat "$hello_lock" 2>/dev/null)" = "$lock_holder" ]; then
    break
  fi
  sleep 0.2
  waited=$((waited + 1))
done
if [ -f "$hello_lock" ] && [ "$(cat "$hello_lock")" = "$lock_holder" ]; then
  pass "build writes the lock while it runs"
else
  fail "build writes the lock while it runs" "lock: $(cat "$hello_lock" 2>/dev/null); stderr: $(cat "$work/lock-hold-err")"
fi
kill -INT -"$lock_holder" 2>/dev/null || kill -INT "$lock_holder" 2>/dev/null
wait "$lock_holder" 2>/dev/null || true
if [ -e "$hello_lock" ]; then
  fail "interrupted build removes the lock" "still $hello_lock"
else
  pass "interrupted build removes the lock"
fi

# --host and --target. This machine's own target, by any spelling, is the default build.
machine="$("$cli" version | sed -n 's/^platform: //p')"
expect "run --target this machine"      2 "greetings"     -- "$cli" run "$work/single/greet.silica" --target "$machine"
expect "run --target= --host="          2 "greetings"     -- "$cli" run "$work/single/greet.silica" --target="$machine" --host="$machine"
expect "unknown host fails"             1 ""              -- "$cli" build "$work/single/greet.silica" --host windows
expect "invalid target fails"           1 ""              -- "$cli" build "$work/single/greet.silica" --target 'a/b'
expect "--target without a value fails" 1 ""              -- "$cli" build "$work/single/greet.silica" --target
expect "run on a board target fails"    1 ""              -- "$cli" run "$work/single/greet.silica" --target ESP32_S3_raw
# Releases carry an ESP32-S3 cross compiler for macOS only. Building for it downloads it.
home="${SILICA_HOME:-$HOME/.silica}"
if [ "$machine" = macos-applesilicon ]; then
  expect "build for a board target"     0 ""              -- "$cli" build "$work/single/greet.silica" --target esp32-s3_raw
  if [ -f "$work/single/.silica-build/ESP32_S3_raw/greet/greet.sams" ] && [ -x "$home/bin/silica-compiler-ESP32_S3_raw" ]; then
    pass "board build installs its compiler and emits assembly"
  else
    fail "board build installs its compiler and emits assembly"
  fi
  expect "-o with a board target fails" 1 ""              -- "$cli" build "$work/single/greet.silica" --target ESP32_S3_raw -o "$work/x"
  # A near-miss target name fails with the command it should have been.
  expect "near-miss target fails"       1 ""              -- "$cli" build "$work/single/greet.silica" --target esp32-s3
  if grep -F "silica build $work/single/greet.silica --target ESP32_S3_raw" "$work/stderr" >/dev/null; then
    pass "near-miss target suggests the right command"
  else
    fail "near-miss target suggests the right command" "$(cat "$work/stderr")"
  fi
fi

# `silica update` also refreshes every cross compiler that is installed.
if [ -f "$home/bin/silica-compiler-ESP32_S3_raw.release" ]; then
  echo "compiler-old silica-999999-ESP32_S3_raw-$machine" > "$home/bin/silica-compiler-ESP32_S3_raw.release"
  expect "update refreshes cross compilers" 0 ""          -- "$cli" update
  if grep -q '^compiler-old ' "$home/bin/silica-compiler-ESP32_S3_raw.release"; then
    fail "cross compiler updated" "$(cat "$home/bin/silica-compiler-ESP32_S3_raw.release")"
  else
    pass "cross compiler updated"
  fi
fi
expect "update bad option fails"        1 ""              -- "$cli" update --bogus

# `silica update` updates a CLI that install.sh installed into $SILICA_HOME/cli, then re-runs
# the update with the new CLI. Served from file:// fixtures; the new CLI is a stub that reports
# how it was run.
selfup="$work/selfup"
mkdir -p "$selfup/home/cli/src" "$selfup/home/bin" "$selfup/dist/silica-cli/src"
cp "$root/src/silica.sh" "$selfup/home/cli/src/silica.sh"
ln -s "$selfup/home/cli/src/silica.sh" "$selfup/home/bin/silica"
cat > "$selfup/dist/silica-cli/src/silica.sh" <<'EOF'
#!/usr/bin/env bash
echo "new-cli $* skip=${SILICA_SKIP_CLI_UPDATE:-}"
EOF
tar -C "$selfup/dist" -czf "$selfup/dist/silica-cli.tar.gz" silica-cli
(cd "$selfup/dist" && if command -v sha256sum >/dev/null 2>&1; then sha256sum silica-cli.tar.gz; else shasum -a 256 silica-cli.tar.gz; fi) > "$selfup/dist/silica-cli.tar.gz.sha256"
selfup_cli() { env SILICA_HOME="$selfup/home" SILICA_CLI_DOWNLOAD_URL="file://$selfup/dist" ${SELFUP_ENV[@]+"${SELFUP_ENV[@]}"} "$selfup/home/bin/silica" "$@"; }
SELFUP_ENV=()
expect "update replaces an installed CLI" 0 "new-cli update --host $machine skip=1" -- selfup_cli update --host "$machine"
if grep -q '^echo "new-cli' "$selfup/home/cli/src/silica.sh"; then
  pass "installed CLI swapped for the release"
else
  fail "installed CLI swapped for the release"
fi
# A bad checksum keeps the installed CLI. (The bogus repository then fails the compiler update.)
cp "$root/src/silica.sh" "$selfup/home/cli/src/silica.sh"
echo "0000  silica-cli.tar.gz" > "$selfup/dist/silica-cli.tar.gz.sha256"
SELFUP_ENV=(SILICA_REPO=Silica-Language-and-Compiler/no-such-repo)
expect "update with a bad CLI checksum fails" 1 ""      -- selfup_cli update
if grep -q 'checksum mismatch' "$work/stderr" && cmp -s "$root/src/silica.sh" "$selfup/home/cli/src/silica.sh"; then
  pass "bad CLI checksum keeps the installed CLI"
else
  fail "bad CLI checksum keeps the installed CLI" "$(cat "$work/stderr")"
fi

# `silica update` installs the specification flat into $SILICA_HOME/spec.
spec_dir="${SILICA_HOME:-$HOME/.silica}/spec"
expect "update"                         0 ""              -- "$cli" update
if [ -e "$root/.git" ]; then
  if grep -F "runs from the checkout at $root" "$work/stderr" >/dev/null; then
    pass "update leaves a checkout's CLI to git"
  else
    fail "update leaves a checkout's CLI to git" "$(cat "$work/stderr")"
  fi
fi
if [ ! -f "$spec_dir/silica-specification.md" ]; then
  fail "specification installed" "no $spec_dir/silica-specification.md"
elif [ -n "$(find "$spec_dir" -mindepth 1 \( -type d -o \! -name '*.md' \))" ]; then
  fail "specification is flat Markdown" "$(find "$spec_dir" -mindepth 1 \( -type d -o \! -name '*.md' \))"
else
  pass "specification is flat Markdown"
fi

expect "spec --path"                    0 "$spec_dir"     -- "$cli" spec --path
expect "spec guide"                     0 ""              -- "$cli" spec
# Capture first: grep -q would close the pipe early and pipefail would report that.
spec_out="$("$cli" spec 2>&1)"
if printf '%s\n' "$spec_out" | grep -F "$spec_dir/silica-specification.md" >/dev/null; then
  pass "spec guide names the specification"
else
  fail "spec guide names the specification"
fi
expect "spec when not installed fails"  1 ""              -- env SILICA_HOME="$work/empty-home" "$cli" spec
expect "spec bad option fails"          1 ""              -- "$cli" spec --bogus

# `spec --minimal` lists each heading with the line range its section covers (subsections
# included), and skips "headings" inside fenced code blocks.
minhome="$work/minimal-home"
mkdir -p "$minhome/spec"
cat > "$minhome/spec/silica-specification.md" <<'EOF'
# Spec
## 1. One
### 1.1 Sub
```bash
# not a heading
```
## 2. Two
text
EOF
printf '# Extra\nbody\n' > "$minhome/spec/extra.md"
min_out="$(env SILICA_HOME="$minhome" "$cli" spec --minimal 2>&1)"
if printf '%s\n' "$min_out" | grep -qx '1-8 # Spec' \
   && printf '%s\n' "$min_out" | grep -qx '2-6 ## 1. One' \
   && printf '%s\n' "$min_out" | grep -qx '3-6 ### 1.1 Sub' \
   && printf '%s\n' "$min_out" | grep -qx '7-8 ## 2. Two' \
   && ! printf '%s\n' "$min_out" | grep -q 'not a heading'; then
  pass "spec --minimal lists sections with line ranges"
else
  fail "spec --minimal lists sections with line ranges" "$min_out"
fi
if env SILICA_HOME="$minhome" "$cli" spec --minimal extra 2>&1 | grep -qx '1-2 # Extra'; then
  pass "spec --minimal <document>"
else
  fail "spec --minimal <document>"
fi
expect "spec --minimal missing document fails" 1 ""       -- env SILICA_HOME="$minhome" "$cli" spec --minimal nope
expect "spec --minimal when not installed fails" 1 ""     -- env SILICA_HOME="$work/empty-home" "$cli" spec --minimal
if printf '%s\n' "$min_out" | grep -qF 'silica spec --section'; then
  pass "spec --minimal explains --section"
else
  fail "spec --minimal explains --section" "$min_out"
fi
if printf '%s\n' "$spec_out" | grep -qF 'silica spec --minimal' && printf '%s\n' "$spec_out" | grep -qF 'silica spec --section'; then
  pass "spec guide explains --minimal and --section"
else
  fail "spec guide explains --minimal and --section"
fi

# `spec --section` prints the numbered sections asked for, each with its subsections, in order.
expect "spec --section"                 0 "<!-- silica-specification.md lines 3-6 -->
### 1.1 Sub
\`\`\`bash
# not a heading
\`\`\`

<!-- silica-specification.md lines 7-8 -->
## 2. Two
text" -- env SILICA_HOME="$minhome" "$cli" spec --section 1.1 spec:sect2
expect "spec --section includes subsections" 0 "<!-- silica-specification.md lines 2-6 -->
## 1. One
### 1.1 Sub
\`\`\`bash
# not a heading
\`\`\`" -- env SILICA_HOME="$minhome" "$cli" spec --section '§1.'
printf '# Extra\n## 4. Four\nbody\n' > "$minhome/spec/extra.md"
expect "spec --section --doc"           0 "<!-- extra.md lines 2-3 -->
## 4. Four
body"                                           -- env SILICA_HOME="$minhome" "$cli" spec --section 4 --doc extra
expect "spec --section unknown number fails" 1 ""         -- env SILICA_HOME="$minhome" "$cli" spec --section 9.9
expect "spec --section needs a number"  1 ""              -- env SILICA_HOME="$minhome" "$cli" spec --section
expect "spec --section bad option fails" 1 ""             -- env SILICA_HOME="$minhome" "$cli" spec --section 1 --bogus

if [ -n "$(find "$work/single" -name '*.sams' -not -path '*/.silica-build/*')" ]; then
  fail "source tree stays clean" "compiler output found outside .silica-build"
else
  pass "source tree stays clean"
fi

# --- an installed extension's own FFI wrapper (ext/<name>/dangerous_exposure_source/) ---------
# The build finds the sidecar and C source the extension ships, with no link in the project; the
# project's own file of the same path wins, and its archive is rebuilt when the source changes.
# The program exits with 40 + 2 as the C function computes it.
ffx="$work/ffi-ext"
mkdir -p "$ffx/ext/adder/dangerous_exposure_source/adder"
cat > "$ffx/ext/adder/dangerous_exposure_source/adder/silica_adder.c" <<'EOF'
#include <stdint.h>
typedef struct { int64_t tag; int64_t value; int64_t error_code; } silica_adder_tagged;
silica_adder_tagged silica_adder_add(int64_t a, int64_t b) {
    silica_adder_tagged r = { 0, a + b, 0 };
    return r;
}
EOF
cat > "$ffx/ext/adder/dangerous_exposure_source/adder/silica_adder_wrapper.meta" <<'EOF'
link_library: "silica_adder"

wrapper silica_adder_add {
    symbol: "silica_adder_add"
    result: "tagged_result"
    error_domain: "dangerous_adder"
}
EOF
cat > "$ffx/ext/adder/dangerous_adder.silica" <<'EOF'
module dangerous_adder;

wrapper_meta "dangerous_exposure_source/adder/silica_adder_wrapper.meta";

export worker/2;

foreign c_wrapper "silica_adder_add"
fn add_raw(a: int64, b: int64) -> { tag: int64, value: int64, error_code: int64 };

fn req_to(msg: (:add, actor_ref, int64, int64)) -> actor_ref {
    case msg of { (:add, r: actor_ref, _a: int64, _b: int64) -> r }
}

fn req_a(msg: (:add, actor_ref, int64, int64)) -> int64 {
    case msg of { (:add, _r: actor_ref, a: int64, _b: int64) -> a }
}

fn req_b(msg: (:add, actor_ref, int64, int64)) -> int64 {
    case msg of { (:add, _r: actor_ref, _a: int64, b: int64) -> b }
}

fn worker(msg: (:add, actor_ref, int64, int64), state: int64) -> (:no_reply, int64) {
    sequence proc[external_danger, concurrency]
        to: actor_ref <- req_to(msg);
        a: int64 <- req_a(msg);
        b: int64 <- req_b(msg);
        res: { tag: int64, value: int64, error_code: int64 } <- add_raw(a, b);
        _: boolean <- cast(to, (:sum, res.value) impl ActorMessage {})
    produces
        pure (:no_reply, state + 1)
    end
}
EOF
cat > "$ffx/dangerous_main.silica" <<'EOF'
module dangerous_main;

use dangerous_adder;

fn region_dump_limit() -> int64 {
    0
}

fn reporter(_report: string, state: int64) -> (:no_reply, int64) {
    (:no_reply, state)
}

fn client(msg: (:sum, int64), state: int64) -> (:no_reply, int64) {
    case msg of {
        (:sum, raw: int64) -> {
            sequence proc[transport, concurrency]
                rc: (:ok, int64) | (:rejected, atom) <- recreate(raw);
                n: int64 <- case rc of { (:ok, v: int64) -> v; (:rejected, _w: atom) -> 0 - 1 };
                _: boolean <- cast_exit(n)
            produces
                pure (:no_reply, state)
            end
        }
    }
}

fn main() -> int64 {
    sequence proc[concurrency, device_io]
        rep: actor_ref <- spawn(0, reporter, stack_policy(0, :release_on_return), state_policy(:keep_state_area));
        _: atom <- register_failure_reporter(rep);
        _w: dangerous_actor_ref <- spawn_dangerous_registered(0, dangerous_adder@worker, :dangerous_adder_worker, stack_policy(0, :release_on_return), state_policy(:keep_state_area));
        me: actor_ref <- spawn(0, client, stack_policy(0, :release_on_return), state_policy(:keep_state_area));
        _: boolean <- cast_dangerous_registered(:dangerous_adder_worker, (:add, me, 40, 2) impl ActorMessage {});
        code: int64 <- wait_for_exit()
    produces
        pure code
    end
}
EOF
expect "extension's FFI wrapper found in ext/"    42 "" -- "$cli" run "$ffx"
expect_step "extension's C archive is built"      Building 1
expect "extension's archive is kept"              42 "" -- "$cli" run "$ffx"
expect_step "extension's archive is not rebuilt"  Building 0
mkdir -p "$ffx/dangerous_exposure_source/adder"
sed 's/a + b, 0/a * b, 0/' "$ffx/ext/adder/dangerous_exposure_source/adder/silica_adder.c" \
  > "$ffx/dangerous_exposure_source/adder/silica_adder.c"
touch -t 202001010000 "$ffx/dangerous_exposure_source/adder/silica_adder.c"  # older than the archive
expect "project's own C source wins over ext/"    80 "" -- "$cli" run "$ffx"
rm -rf "$ffx/dangerous_exposure_source"
expect "archive rebuilt when ext/ is used again"  42 "" -- "$cli" run "$ffx"
# The older way to reach it, a project link to the extension's folder, still builds, and the
# build writes nothing into ext/ through it.
mkdir -p "$ffx/dangerous_exposure_source"
ln -s ../ext/adder/dangerous_exposure_source/adder "$ffx/dangerous_exposure_source/adder"
expect "project link to ext/ still builds"        42 "" -- "$cli" run "$ffx"
expect "project link to ext/ builds again"        42 "" -- "$cli" run "$ffx"
if [ "$(LC_ALL=C ls "$ffx/ext/adder/dangerous_exposure_source/adder" | tr '\n' ' ')" = "silica_adder.c silica_adder_wrapper.meta " ]; then
  pass "ext/ is left as installed"
else
  fail "ext/ is left as installed" "$(ls -la "$ffx/ext/adder/dangerous_exposure_source/adder")"
fi

# --- update --golden (gh is stubbed; no network) --------------------------

gold="$work/golden"
mkdir -p "$gold/bin" "$gold/fixture/golden-linux_x86_64-shard-0" "$gold/fixture/golden-ESP32-S3_raw-shard-0" \
         "$gold/silica/trials/foo_addition" "$gold/silica/trials/other"
cat > "$gold/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  auth) exit 0 ;;
  api) printf 'golden-linux_x86_64-shard-0\ngolden-ESP32-S3_raw-shard-0\nlogs-other\n'; exit 0 ;;
  run)
    if [ "$2" = list ]; then echo 4242; exit 0; fi
    # run download <id> -R <repo> -n <name> -D <dir>
    name=""; dir=""
    while [ $# -gt 0 ]; do case "$1" in -n) name="$2"; shift ;; -D) dir="$2"; shift ;; esac; shift; done
    cp -R "$GOLDEN_FIXTURE/$name/." "$dir/"; exit 0 ;;
esac
exit 1
EOF
chmod +x "$gold/bin/gh"
fx="$gold/fixture/golden-linux_x86_64-shard-0"
mkdir -p "$fx/foo_addition" "$fx/newsuite"
printf 'new asm\n' > "$fx/foo_addition/bar.ascomp"
printf 'same\n' > "$fx/foo_addition/same.scout"
printf 'evil\n' > "$fx/foo_addition/bad.txt"
printf 'nosuite\n' > "$fx/newsuite/x.ascomp"
printf 'target=linux_x86_64\nfoo_addition/bar.ascomp\nfoo_addition/same.scout\n../escape.ascomp\n/abs/x.ascomp\nfoo_addition/../../escape2.ascomp\nfoo_addition/bad.txt\nnewsuite/x.ascomp\nMANIFEST.txt\n' > "$fx/MANIFEST.txt"
fe="$gold/fixture/golden-ESP32-S3_raw-shard-0"
mkdir -p "$fe/other"; printf 'esp asm\n' > "$fe/other/q.ESP32-S3_raw.ascomp"
printf 'target=ESP32-S3_raw\nother/q.ESP32-S3_raw.ascomp\n' > "$fe/MANIFEST.txt"
st="$gold/silica/trials"
printf 'old asm\n' > "$st/foo_addition/bar.ascomp"
printf 'same\n' > "$st/foo_addition/same.scout"
ggh() { env PATH="$gold/bin:$PATH" GOLDEN_FIXTURE="$gold/fixture" "$cli" update --golden --silica-dir "$gold/silica" "$@"; }

expect "golden dry-run succeeds"        0 ""              -- ggh --dry-run
if [ "$(cat "$st/foo_addition/bar.ascomp")" = "old asm" ] && [ ! -e "$st/other/q.ESP32-S3_raw.ascomp" ]; then
  pass "golden dry-run changes nothing"
else fail "golden dry-run changes nothing"; fi

printf 'secret\n' > "$gold/secret.txt"
ln -s "$gold/secret.txt" "$fx/foo_addition/link.ascomp"
printf 'foo_addition/link.ascomp\n' >> "$fx/MANIFEST.txt"
expect "golden install"                 0 ""              -- ggh --run 4242
[ "$(cat "$st/foo_addition/bar.ascomp")" = "new asm" ] && pass "golden overwrites existing file" || fail "golden overwrites existing file"
[ -f "$st/other/q.ESP32-S3_raw.ascomp" ] && pass "golden installs new file" || fail "golden installs new file"
[ ! -e "$st/MANIFEST.txt" ] && [ ! -e "$st/foo_addition/MANIFEST.txt" ] && pass "golden does not copy MANIFEST.txt" || fail "golden does not copy MANIFEST.txt"
if [ ! -e "$gold/silica/escape.ascomp" ] && [ ! -e "$gold/escape2.ascomp" ] && [ ! -e "$st/foo_addition/bad.txt" ] \
   && [ ! -d "$st/newsuite" ]; then
  pass "golden rejects traversal, absolute, bad extension, new suites"
else fail "golden rejects traversal, absolute, bad extension, new suites"; fi
out="$(ggh --run https://github.com/Silica-Language-and-Compiler/silica/actions/runs/4242 2>&1)"
case "$out" in *"1 unchanged"*"skipped"*) pass "golden summary reports unchanged/skipped" ;; *) fail "golden summary reports unchanged/skipped" "$out" ;; esac
[ ! -e "$st/foo_addition/link.ascomp" ] && pass "golden rejects symlinked artifact files" || fail "golden rejects symlinked artifact files"
printf 'old asm\n' > "$st/foo_addition/bar.ascomp"
expect "golden --target filter"         0 ""              -- ggh --target ESP32-S3_raw
[ "$(cat "$st/foo_addition/bar.ascomp")" = "old asm" ] && pass "golden --target skips other targets" || fail "golden --target skips other targets"
expect "golden no matching artifacts fails" 1 ""          -- ggh --target nonesuch
expect "golden bad --run fails"         1 ""              -- ggh --run abc

# --- silica install: a zip, from a path or a file URL, unpacked into ./ext/<name> ----

mkdir -p "$work/pkg/sub" "$work/ws"
printf 'fn helper() -> atom { pure :ok }\n' > "$work/pkg/sub/a.silica"
python3 -c 'import sys, zipfile
z = zipfile.ZipFile(sys.argv[1], "w"); z.write(sys.argv[2], "sub/a.silica")
z.writestr("contract/cbom.cdx.json", "{\"bomFormat\": \"CycloneDX\"}"); z.close()' \
  "$work/examplepkg.zip" "$work/pkg/sub/a.silica"
inws() { (cd "$work/ws" && "$cli" "$@"); }

expect "install a zip path"            0 ""              -- inws install "$work/examplepkg.zip"
[ -f "$work/ws/ext/examplepkg/sub/a.silica" ] && pass "install unpacks into ext/<name>" || fail "install unpacks into ext/<name>"
expect "install a file URL"            0 ""              -- inws install "file://$work/examplepkg.zip"
expect "install rejects -v for a zip"  1 ""              -- inws install "$work/examplepkg.zip" -v 1.0
expect "install needs a package"       1 ""              -- inws install
expect "install rejects a bad name"    1 ""              -- inws install a/b/c

# A plain name is the extension's repository with or without the extension- prefix; owner/name is
# taken as written. A fake curl answers the GitHub API from a local zip and logs what was asked.
mkdir -p "$work/fakecurl"
real_curl="$(command -v curl)"
cat > "$work/fakecurl/curl" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in
    https://api.github.com/repos/*/releases/latest)
      repo="\${a#https://api.github.com/repos/}"; repo="\${repo%/releases/latest}"
      printf '%s\n' "\$repo" >> "$work/fakecurl/log"
      printf '{\n  "tag_name": "v1.2.3",\n  "browser_download_url": "file://$work/pkgs/%s.zip"\n}\n' "\${repo#*/}"
      [ ! -f "$work/pkgs/\${repo#*/}.zip.sha256" ] \\
        || printf '  "browser_download_url": "file://$work/pkgs/%s.zip.sha256"\n' "\${repo#*/}"
      exit 0 ;;
  esac
done
exec "$real_curl" "\$@"
EOF
chmod +x "$work/fakecurl/curl"
mkdir -p "$work/pkgs"
for r in extension-example example; do cp "$work/examplepkg.zip" "$work/pkgs/$r.zip"; done
fcws() { (cd "$work/ws" && PATH="$work/fakecurl:$PATH" "$cli" "$@"); }

: > "$work/fakecurl/log"
expect "install a short extension name" 0 ""             -- fcws install example
[ "$(tail -n 1 "$work/fakecurl/log")" = "Silica-Language-and-Compiler/extension-example" ] \
  && pass "install adds the extension- prefix" || fail "install adds the extension- prefix" "$(cat "$work/fakecurl/log")"
[ -f "$work/ws/ext/example/sub/a.silica" ] && pass "install unpacks into ext/<name> without extension-" || fail "install unpacks into ext/<name> without extension-"
[ ! -e "$work/ws/ext/extension-example" ] && pass "install makes no ext/extension-<name>" || fail "install makes no ext/extension-<name>"
expect "install a full extension name" 0 ""              -- fcws install extension-example
[ "$(tail -n 1 "$work/fakecurl/log")" = "Silica-Language-and-Compiler/extension-example" ] \
  && pass "install keeps an existing extension- prefix" || fail "install keeps an existing extension- prefix" "$(cat "$work/fakecurl/log")"
expect "install owner/name"            0 ""              -- fcws install someone/example
[ "$(tail -n 1 "$work/fakecurl/log")" = "someone/example" ] \
  && pass "install takes owner/name as written" || fail "install takes owner/name as written" "$(cat "$work/fakecurl/log")"
rm -rf "$work/ws/ext/example"
expect "install owner/extension-name"  0 ""              -- fcws install someone/extension-example
[ -f "$work/ws/ext/example/sub/a.silica" ] && pass "install owner/extension-name into ext/<name>" || fail "install owner/extension-name into ext/<name>"
cp "$work/examplepkg.zip" "$work/extension-zipped.zip"
expect "install an extension- zip"     0 ""              -- inws install "$work/extension-zipped.zip"
[ -f "$work/ws/ext/zipped/sub/a.silica" ] && pass "install a zip drops extension- from the folder" || fail "install a zip drops extension- from the folder"

# --- silica.bom: install lists an extension there, and a build installs what it lists ------

# A fake curl serves releases v1.0.0 and v2.0.0 (the latest) of any repository from local zips,
# and logs each API request. answer/0's value tells which release a program was built with. The
# zips carry no silica.bom, but for those of extension-needy, which depends on extension-answer.
# A release lists a .sha256 when its zip has one beside it, or an empty <zip>.lists-sha256.
bomt="$work/bom"
mkdir -p "$bomt/bin" "$bomt/zips" "$bomt/app"
python3 - "$bomt/zips" <<'EOF'
import sys, zipfile
CBOM = '{\n  "bomFormat": "CycloneDX",\n  "specVersion": "1.6"\n}\n'
for v, n in (("v1.0.0", 11), ("v2.0.0", 22)):
    with zipfile.ZipFile("%s/%s.zip" % (sys.argv[1], v), "w") as z:
        z.writestr("answer.silica", "export answer/0;\n\nfn answer() -> int64 {\n    %d\n}\n" % n)
        z.writestr("SPEC.md", "spec\n")
        z.writestr("contract/cbom.cdx.json", CBOM)
with zipfile.ZipFile(sys.argv[1] + "/needy.zip", "w") as z:
    z.writestr("needy.silica", "use answer;\n\nexport twice/0;\n\nfn twice() -> int64 {\n    answer@answer() + answer@answer()\n}\n")
    z.writestr("silica.bom", '[package]\nname = "needy"\nversion = "2.0.0"\n\n[dependencies]\nanswer = "v1.0.0"\n')
    z.writestr("contract/cbom.cdx.json", CBOM)
EOF
cat > "$bomt/bin/curl" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in
    https://api.github.com/repos/*)
      printf '%s\n' "\${a#https://api.github.com/repos/}" >> "$bomt/log"
      tag="\${a##*/}"; [ "\$tag" = latest ] && tag=v2.0.0
      zip="\$tag"; case "\$a" in */extension-needy/*) zip=needy ;; esac
      [ -f "$bomt/zips/\$zip.zip" ] && case "\$tag" in v*) ;; *) false ;; esac || exit 22
      printf '{\n  "tag_name": "%s",\n  "browser_download_url": "file://$bomt/zips/%s.zip"\n}\n' "\$tag" "\$zip"
      for f in "$bomt/zips/\$zip.zip.sha256" "$bomt/zips/\$zip.zip.lists-sha256"; do
        [ ! -f "\$f" ] || printf '  "browser_download_url": "file://$bomt/zips/%s.zip.sha256"\n' "\$zip"
      done
      exit 0 ;;
  esac
done
exec "$real_curl" "\$@"
EOF
chmod +x "$bomt/bin/curl"
bomcli() { (cd "$bomt/app" && PATH="$bomt/bin:$PATH" "$cli" "$@"); }
bom="$bomt/app/silica.bom"
quiet() { : > "$bomt/log"; }
asked() { [ -s "$bomt/log" ]; }
check() { local name="$1"; shift; if "$@"; then pass "$name"; else fail "$name" "$(cat "$bom" "$work/stderr" "$bomt/log" 2>/dev/null)"; fi; }
not() { ! "$@"; }
cat > "$bomt/app/main.silica" <<'EOF'
use answer;

fn main() -> atom {
    sequence proc[device_io]
        _: atom <- print_int64(answer@answer());
        _: atom <- println("")
    produces
        pure :ok
    end
}
EOF

quiet
expect "install creates silica.bom"     0 ""              -- bomcli install answer -v 1.0.0
check "install lists the release installed" grep -qx 'answer = "v1.0.0"' "$bom"
expect "install again"                  0 ""              -- bomcli install extension-answer
check "install updates the line"        grep -qx 'answer = "v2.0.0"' "$bom"
check "install lists an extension once" test "$(grep -c '^answer' "$bom")" = 1
quiet
expect "build uses the installed release" 2 "22"          -- bomcli run .
check "build asks for nothing when all is installed" not asked
rm -rf "$bomt/app/ext"
expect "build installs what silica.bom lists" 2 "22"      -- bomcli run .
check "build installs into ext/"        test -f "$bomt/app/ext/answer/answer.silica"
sed 's/^answer = .*/answer = "1.0.0"   # pinned/' "$bom" > "$bom.new" && mv "$bom.new" "$bom"
expect "build installs the version listed" 2 "11"         -- bomcli run .
quiet
expect "a version matches with or without its v" 2 "11"   -- bomcli run .
check "a matching version is not installed again" not asked
rm "$bomt/app/ext/answer/SPEC.md"
expect "build repairs an incomplete extension" 2 "11"     -- bomcli run .
check "build restores the missing file" test -f "$bomt/app/ext/answer/SPEC.md"
expect "build from another folder"      0 ""              -- sh -c 'rm -rf "$1/app/ext" && cd / && PATH="$1/bin:$PATH" "$2" build "$1/app"' _ "$bomt" "$cli"
check "build installs beside silica.bom" test -f "$bomt/app/ext/answer/answer.silica"
rm "$bomt/app/ext/answer/.silica-install"
printf '[package]\nversion = "1.0.0"\n' > "$bomt/app/ext/answer/silica.bom"
quiet
expect "an earlier CLI's install counts" 2 "11"           -- bomcli run .
check "an earlier CLI's install is kept" not asked
rm -rf "$bomt/app/ext"
mkdir -p "$bomt/app/tests"
printf 'use answer;\n\nfn main() -> atom {\n    case answer@answer() == 11 of {\n        true -> :ok;\n        false -> :fail\n    }\n}\n' > "$bomt/app/tests/answer_test.silica"
expect "test installs what silica.bom lists" 0 ""         -- bomcli test tests
rm -rf "$bomt/app/tests"

expect "install keeps the rest of silica.bom" 0 ""        -- bomcli install answer
check "install keeps a line's comment"  grep -qx 'answer = "v2.0.0"   # pinned' "$bom"
expect "install owner/name into silica.bom" 0 ""          -- bomcli install someone/shapes -v v1.0.0
check "install lists another owner's repository" grep -qx 'shapes = "someone/shapes@v1.0.0"' "$bom"
cp "$bomt/zips/v1.0.0.zip" "$bomt/app/local.zip"
expect "install a zip into silica.bom"  0 ""              -- bomcli install local.zip
check "install lists a zip's path"      grep -qx 'local = "local.zip"' "$bom"
rm -rf "$bomt/app/ext"
printf 'fn main() -> atom {\n    :ok\n}\n' > "$bomt/app/main.silica"
expect "build installs every kind of source" 2 ""         -- bomcli run .
check "build installs a repository"     test -f "$bomt/app/ext/shapes/answer.silica"
check "build installs a zip by path"    test -f "$bomt/app/ext/local/answer.silica"

# An existing silica.bom (an extension's) keeps its other sections.
printf '[package]\nname = "x"\n\n[dependencies]\n# None yet.\n\n[release]\ninclude = ["README.md"]' > "$bom"
expect "install into an extension's silica.bom" 0 ""      -- bomcli install answer
check "install adds to [dependencies] only" test "$(cat "$bom")" = '[package]
name = "x"

[dependencies]
# None yet.
answer = "v2.0.0"

[release]
include = ["README.md"]'
printf '[package]\nname = "x"\n' > "$bom"
expect "install into a silica.bom without dependencies" 0 "" -- bomcli install answer
check "install adds [dependencies]"     test "$(tail -n 2 "$bom")" = '[dependencies]
answer = "v2.0.0"'

# What an extension needs is installed too, unless the project lists it.
rm -rf "$bomt/app/ext" "$bom"
cat > "$bomt/app/main.silica" <<'EOF'
use needy;

fn main() -> atom {
    sequence proc[device_io]
        _: atom <- print_int64(needy@twice());
        _: atom <- println("")
    produces
        pure :ok
    end
}
EOF
printf '[dependencies]\nneedy = "v2.0.0"\n' > "$bom"
expect "build installs an extension's dependencies" 2 "22" -- bomcli run .
printf '[dependencies]\nneedy = "v2.0.0"\nanswer = "v2.0.0"\n' > "$bom"
expect "the project's version wins"     2 "44"            -- bomcli run .

printf '[dependencies]\nanswer = "v9.9.9"\n' > "$bom"
expect "build fails on a release that does not exist" 1 "" -- bomcli build .
check "and says which"                  grep -q 'no release v9.9.9 of Silica-Language-and-Compiler/extension-answer' "$work/stderr"
check "and keeps what was installed"    test -f "$bomt/app/ext/answer/answer.silica"
printf '[dependencies]\nanswer = v1.0.0\n' > "$bom"
expect "build rejects a malformed silica.bom" 1 ""        -- bomcli build .
check "and names the line"              grep -q 'silica.bom line 2' "$work/stderr"
printf '[dependencies]\n"../up" = "v1.0.0"\n' > "$bom"
expect "build rejects a path as a name" 1 ""              -- bomcli build .
printf '[dependencies]\nshapes = "someone/other"\n' > "$bom"
expect "build rejects a repository without a version" 1 "" -- bomcli build .

# --- silica install: a package needs a CBOM, and must match its release's checksum --------

# Zips of the same module as above (answer/0 is 33), whose CBOM is missing or wrong. Releases
# v3.0.0 and up are served by the fake curl.
cbomt="$work/cbom"
mkdir -p "$cbomt/app" "$cbomt/tmp"
python3 - "$cbomt" "$bomt/zips" <<'EOF'
import sys, zipfile
MODULE = ("answer.silica", "export answer/0;\n\nfn answer() -> int64 {\n    33\n}\n")
PATH, GOOD = "contract/cbom.cdx.json", '{\n  "bomFormat" : "CycloneDX"\n}\n'
def link(name, target):
    info = zipfile.ZipInfo(name)
    info.create_system = 3
    info.external_attr = 0o120777 << 16
    return (info, target)
def make(folder, name, *entries):
    with zipfile.ZipFile("%s/%s.zip" % (folder, name), "w") as z:
        for path, text in (MODULE,) + entries:
            z.writestr(path, text)
here, releases = sys.argv[1], sys.argv[2]
make(here, "good", (PATH, GOOD))
make(here, "minified", (PATH, '{"specVersion":"1.6","bomFormat":"CycloneDX"}'))
make(here, "none")
make(here, "empty", (PATH, ""))
make(here, "other", (PATH, '{"bomFormat": "SPDX"}'))
make(here, "linked", ("real.json", GOOD), link(PATH, "../real.json"))
make(here, "linkeddir", ("real/cbom.cdx.json", GOOD), link("contract", "real"))
make(here, "atroot", ("cbom.cdx.json", GOOD))
make(here, "needsnone", (PATH, GOOD), ("silica.bom", '[package]\nname = "needsnone"\n\n[dependencies]\nanswer = "v3.0.0"\n'))
make(releases, "v3.0.0")
for v in "v4.0.0", "v5.0.0", "v6.0.0", "v7.0.0":
    make(releases, v, (PATH, GOOD))
EOF
(cd "$bomt/zips" && python3 -c 'import hashlib; print(hashlib.sha256(open("v4.0.0.zip", "rb").read()).hexdigest() + "  v4.0.0.zip")' > v4.0.0.zip.sha256)
(cd "$bomt/zips" && sed 's/v4/v5/' v4.0.0.zip.sha256 | tr '0-9a-f' '1-9a-f0' > v5.0.0.zip.sha256)
: > "$bomt/zips/v6.0.0.zip.sha256"        # an empty checksum
: > "$bomt/zips/v7.0.0.zip.lists-sha256"  # a checksum that cannot be downloaded
cbomcli() { (cd "$cbomt/app" && PATH="$bomt/bin:$PATH" TMPDIR="$cbomt/tmp" "$cli" "$@"); }
bom="$cbomt/app/silica.bom"
fresh() { rm -rf "$cbomt/app"; mkdir -p "$cbomt/app"; }
untouched() { [ -z "$(ls -A "$cbomt/app")" ]; }

fresh
expect "install a zip with a CBOM"      0 ""              -- cbomcli install "$cbomt/good.zip"
check "install keeps the CBOM"          test -f "$cbomt/app/ext/good/contract/cbom.cdx.json"
expect "install a zip with a one-line CBOM" 0 ""          -- cbomcli install "$cbomt/minified.zip"
fresh
expect "install refuses a zip without a CBOM" 1 ""        -- cbomcli install "$cbomt/none.zip"
check "and says which file it lacks"    grep -q 'contract/cbom.cdx.json' "$work/stderr"
check "and makes no ext/ or silica.bom" untouched
check "and cleans up"                   test -z "$(ls -A "$cbomt/tmp")"
for bad in empty other linked linkeddir atroot; do
  expect "install refuses a bad CBOM ($bad)" 1 ""         -- cbomcli install "$cbomt/$bad.zip"
  check "and changes nothing ($bad)"    untouched
done
expect "install refuses a file URL without a CBOM" 1 ""   -- cbomcli install "file://$cbomt/none.zip"
expect "install refuses a release without a CBOM" 1 ""    -- cbomcli install answer -v v3.0.0
expect "install refuses owner/name without a CBOM" 1 ""   -- cbomcli install someone/shapes -v v3.0.0
check "and changes nothing (releases)"  untouched

expect "install an older release"       0 ""              -- cbomcli install answer -v v1.0.0
cp -R "$cbomt/app" "$cbomt/before"
for v in v3.0.0 v5.0.0 v6.0.0 v7.0.0; do
  expect "install refuses $v over an older one" 1 ""      -- cbomcli install answer -v "$v"
  check "and keeps the older one ($v)"  diff -r "$cbomt/before" "$cbomt/app"
  check "and cleans up ($v)"            test -z "$(ls -A "$cbomt/tmp")"
done
expect "install refuses a wrong checksum" 1 ""            -- cbomcli install answer -v v5.0.0
check "and says so"                     grep -q 'checksum mismatch' "$work/stderr"
expect "install a release with its checksum" 0 ""         -- cbomcli install answer -v v4.0.0
check "and lists it"                    grep -qx 'answer = "v4.0.0"' "$bom"
expect "install a release without a checksum" 0 ""        -- cbomcli install answer -v v2.0.0

fresh
printf 'use answer;\n\nfn main() -> atom {\n    case answer@answer() == 33 of {\n        true -> :ok;\n        false -> :fail\n    }\n}\n' > "$cbomt/app/main.silica"
printf '[dependencies]\nanswer = "v3.0.0"\n' > "$bom"
expect "build refuses an extension without a CBOM" 1 ""   -- cbomcli build .
check "and says why"                    grep -q 'refusing to install answer' "$work/stderr"
mkdir -p "$cbomt/app/ext/answer"
python3 -I -m zipfile -e "$bomt/zips/v3.0.0.zip" "$cbomt/app/ext/answer"
printf 'v3.0.0\nanswer.silica\n' > "$cbomt/app/ext/answer/.silica-install"
expect "build uses one already in ext/ without a CBOM" 2 "" -- cbomcli run .
rm -rf "$cbomt/app/ext"
cp "$cbomt/needsnone.zip" "$cbomt/app/needsnone.zip"
printf '[dependencies]\nneedsnone = "needsnone.zip"\n' > "$bom"
expect "build refuses an extension's dependency without a CBOM" 1 "" -- cbomcli build .
check "and names that dependency"       grep -q 'refusing to install answer' "$work/stderr"
check "and does not install it"         test ! -e "$cbomt/app/ext/answer"

# --- silica init --extension: a new extension from a template zip ---------------------

mkdir -p "$work/tpl/src" "$work/tpl/tools" "$work/tpl/.github/workflows"
cat > "$work/tpl/silica.bom" <<'EOF'
[package]
name = "extension-example"   # the name
version = "3.4.5"
repository = "Silica-Language-and-Compiler/extension-example"
EOF
printf '# extension-example\n' > "$work/tpl/README.md"
printf 'if: repo == extension-example\n' > "$work/tpl/.github/workflows/release.yml"
mkdir -p "$work/tpl/contract"
cat > "$work/tpl/contract/cbom.cdx.json" <<'EOF'
{
  "bomFormat": "CycloneDX",
  "serialNumber": "urn:uuid:00000000-0000-4000-8000-000000000000",
  "version": 1,
  "metadata": { "component": { "name": "extension-example" } }
}
EOF
printf '# Cryptography in extension-example\n' > "$work/tpl/contract/cryptography.md"
printf '#!/usr/bin/env bash\n' > "$work/tpl/tools/package.sh"
printf 'fn helper() -> atom { pure :ok }\n' > "$work/tpl/src/example_math.silica"
python3 -c 'import os, sys, zipfile
root, dest = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(dest, "w") as z:
    for d, _, files in os.walk(root):
        for f in files:
            p = os.path.join(d, f)
            z.write(p, os.path.join("extension-example-main", os.path.relpath(p, root)))' \
  "$work/tpl" "$work/template.zip"

expect "init --extension from a zip"   0 ""              -- inws init --extension my-ext --from "$work/template.zip" --no-git
new_ext="$work/ws/my-ext"
grep -q '^name = "extension-my-ext"' "$new_ext/silica.bom" && pass "init renames the package, with the extension- prefix" || fail "init renames the package, with the extension- prefix" "$(cat "$new_ext/silica.bom")"
grep -q '^version = "0.1.0"' "$new_ext/silica.bom" && pass "init resets the version" || fail "init resets the version"
grep -q '^# extension-my-ext$' "$new_ext/README.md" && pass "init renames in the README" || fail "init renames in the README"
grep -q 'extension-example' "$new_ext/.github/workflows/release.yml" && pass "init leaves the workflows alone" || fail "init leaves the workflows alone"
new_cbom="$new_ext/contract/cbom.cdx.json"
check "init renames in cryptography.md" grep -qx '# Cryptography in extension-my-ext' "$new_ext/contract/cryptography.md"
check "init mentions the CBOM"         grep -q 'contract/cbom.cdx.json' "$work/stderr"
check "init renames in the CBOM"       grep -q '"name": "extension-my-ext"' "$new_cbom"
check "init gives the CBOM a new serial number" grep -Eq '^  "serialNumber": "urn:uuid:[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}",$' "$new_cbom"
check "and not the template's"         not grep -q '00000000-0000-4000' "$new_cbom"
check "init keeps the rest of the CBOM" test "$(grep -v serialNumber "$new_cbom")" = "$(grep -v serialNumber "$work/tpl/contract/cbom.cdx.json" | sed 's/extension-example/extension-my-ext/')"
[ -x "$new_ext/tools/package.sh" ] && pass "init makes scripts executable" || fail "init makes scripts executable"
[ -f "$new_ext/src/example_math.silica" ] && pass "init strips the zip's top folder" || fail "init strips the zip's top folder"
[ ! -e "$new_ext/.git" ] && pass "init --no-git skips git" || fail "init --no-git skips git"
expect "init refuses a non-empty folder" 1 ""            -- inws init --extension my-ext --from "$work/template.zip"
expect "init --name"                   0 ""              -- inws init --extension named-dir --name other-name --from "$work/template.zip" --no-git
grep -q '^name = "extension-other-name"' "$work/ws/named-dir/silica.bom" && pass "init --name names the package" || fail "init --name names the package"
expect "init keeps an extension- prefix" 0 ""            -- inws init --extension extension-pre --from "$work/template.zip" --no-git
grep -q '^name = "extension-pre"' "$work/ws/extension-pre/silica.bom" && pass "init does not double the prefix" || fail "init does not double the prefix" "$(cat "$work/ws/extension-pre/silica.bom")"
expect "init rejects a bad name"       1 ""              -- inws init --extension "bad name" --from "$work/template.zip"
expect "init rejects -v with --from"   1 ""              -- inws init --extension v-and-from --from "$work/template.zip" -v 1.0
expect "init rejects a zip without silica.bom" 1 ""      -- inws init --extension not-tpl --from "$work/examplepkg.zip"
expect "init another extension"        0 ""              -- inws init --extension my-ext2 --from "$work/template.zip" --no-git
check "init gives each extension its own serial number" not diff -q <(grep serialNumber "$new_cbom") <(grep serialNumber "$work/ws/my-ext2/contract/cbom.cdx.json")
python3 -c 'import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z: z.writestr("silica.bom", "[package]\nname = \"extension-example\"\n")' "$work/old-template.zip"
expect "init from a template without a CBOM" 0 ""        -- inws init --extension old-ext --from "$work/old-template.zip" --no-git
check "init makes no CBOM of its own"  test ! -e "$work/ws/old-ext/contract"

# The template's release, whose asset must match its checksum. The fake curl serves the repository
# someone/<name> as pkgs/<name>.zip, so the repository is named for the asset.
fcinit() { (cd "$work/ws" && PATH="$work/fakecurl:$PATH" SILICA_TEMPLATE_REPO=someone/extension-template "$cli" init --no-git --extension "$@"); }
cp "$work/template.zip" "$work/pkgs/extension-template.zip"
python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest() + "  extension-template.zip")' \
  "$work/template.zip" > "$work/pkgs/extension-template.zip.sha256"
expect "init from a release with its checksum" 0 ""      -- fcinit rel-ext
tr '0-9a-f' '1-9a-f0' < "$work/pkgs/extension-template.zip.sha256" > "$work/pkgs/wrong" && mv "$work/pkgs/wrong" "$work/pkgs/extension-template.zip.sha256"
expect "init refuses a wrong checksum" 1 ""              -- fcinit bad-ext
check "and creates nothing"            test ! -e "$work/ws/bad-ext"
[ ! -e "$work/ws/not-tpl" ] && pass "init leaves nothing behind on failure" || fail "init leaves nothing behind on failure"

# --- silica init: a new project, with AI agent skills ------------------------------------

mkdir -p "$work/ws/plain"
expect "init with no arguments"        0 ""              -- sh -c 'cd "$1/ws/plain" && "$2" init --no-git' _ "$work" "$cli"
proj="$work/ws/plain"
for f in main.silica calc.silica calc_test.silica README.md .gitignore AGENTS.md CLAUDE.md \
         .claude/commands/silica/implement.md .claude/commands/silica/debug.md .claude/commands/silica/test.md \
         .agents/skills/silica-implement/SKILL.md .agents/skills/silica-debug/SKILL.md .agents/skills/silica-test/SKILL.md \
         .grok/skills/silica-implement/SKILL.md .grok/skills/silica-debug/SKILL.md .grok/skills/silica-test/SKILL.md; do
  [ -s "$proj/$f" ] || fail "init writes $f"
done
pass "init writes the project and the skills"
grep -q 'Hello from plain!' "$proj/main.silica" && pass "init names the project after the folder" || fail "init names the project after the folder"
grep -q '^name: silica-debug$' "$proj/.agents/skills/silica-debug/SKILL.md" && pass "init names the Codex skills" || fail "init names the Codex skills"
grep -q 'silica spec --section' "$proj/.claude/commands/silica/debug.md" && grep -q '^\$ARGUMENTS$' "$proj/.claude/commands/silica/debug.md" \
  && pass "init writes the Claude commands" || fail "init writes the Claude commands"
expect "init project builds and runs"  2 ""              -- "$cli" run "$proj"
expect "init project's test passes"    0 ""              -- "$cli" test "$proj"
expect "init refuses to overwrite"     1 ""              -- inws init plain
expect "init into a new folder, --no-skills" 0 ""        -- inws init new-proj --name other --no-skills --no-git
[ -f "$work/ws/new-proj/main.silica" ] && [ ! -e "$work/ws/new-proj/.claude" ] && [ ! -e "$work/ws/new-proj/AGENTS.md" ] \
  && pass "init --no-skills leaves the skills out" || fail "init --no-skills leaves the skills out"
grep -q '^# other$' "$work/ws/new-proj/README.md" && pass "init --name names the project" || fail "init --name names the project"
expect "init rejects --from for a project" 1 ""          -- inws init from-proj --from "$work/template.zip"
expect "init rejects --no-skills for an extension" 1 ""  -- inws init --extension x --no-skills --from "$work/template.zip"

# --- silica test: *_test.silica programs pass when they return :ok (exit 2) -----------

mkdir -p "$work/suite/nested"
cp "$work/hello-world/main.silica" "$work/suite/pass_test.silica"
sed 's/pure :ok/pure :fail/' "$work/hello-world/main.silica" > "$work/suite/nested/fail_test.silica"
printf 'fn main() -> atom { pure :ok }\n' > "$work/suite/helper.silica"

out="$(inws test "$work/suite" 2>/dev/null)"; ec=$?
[ "$ec" = 1 ] && pass "test exits 1 when a test fails" || fail "test exits 1 when a test fails" "exit $ec"
# Tests run in sorted order, so nested/fail_test.silica comes before pass_test.silica.
case "$out" in *"FAIL nested/fail_test.silica"*"ok   pass_test.silica"*"1 passed, 1 failed"*)
  pass "test reports each test" ;;
  *) fail "test reports each test" "$out" ;;
esac
case "$out" in *helper*) fail "test ignores files that are not *_test.silica" "$out" ;; *) pass "test ignores files that are not *_test.silica" ;; esac
expect "test a single passing file"    0 ""              -- inws test "$work/suite/pass_test.silica"
expect "test needs a path"             1 ""              -- inws test
expect "test finds no tests"           1 ""              -- inws test "$work/pkg"
if [ -e "$work/suite/.silica-build/.lock" ]; then
  fail "test leaves no lock" "still $work/suite/.silica-build/.lock"
else
  pass "test leaves no lock"
fi

# A folder build leaves test programs out, so a test's main does not clash with the project's.
mkdir -p "$work/proj"
cp "$work/hello-world/main.silica" "$work/proj/main.silica"
cp "$work/hello-world/main.silica" "$work/proj/proj_test.silica"
expect "build skips *_test.silica files" 0 ""            -- "$cli" build "$work/proj"

# A folder build compiles only the modules main reaches through `use`: an installed extension
# that only the tests use (ext/test/ here) stays out of the program. It would not compile if it
# were built, so the build passing shows it was left out.
mkdir -p "$work/reach/ext/test" "$work/reach/lib"
cat > "$work/reach/main.silica" <<'EOF'
use greet;

fn main() -> atom {
    sequence proc[device_io]
        _: atom <- println(greet@hello())
    produces
        pure :ok
    end
}
EOF
cat > "$work/reach/lib/greet.silica" <<'EOF'
export hello/0;

fn hello() -> string {
    "hello from lib"
}
EOF
printf 'this is not Silica\n' > "$work/reach/ext/test/test.silica"
expect "build follows use into subfolders" 2 "hello from lib" -- "$cli" run "$work/reach"
if [ "$(cat "$work/reach/.silica-build/reach/.units" 2>/dev/null)" = "$(printf 'main.silica\nlib/greet.silica')" ]; then
  pass "build leaves out modules main does not use"
else
  fail "build leaves out modules main does not use" "$(cat "$work/reach/.silica-build/reach/.units" 2>/dev/null)"
fi

# A test (a single-file build) finds the installed extensions it uses in the project's ext/,
# from a subfolder too, including the modules those extensions use in turn.
mkdir -p "$work/exttest/ext/check/inner" "$work/exttest/src"
cat > "$work/exttest/ext/check/check.silica" <<'EOF'
use check_status;

export ok/0;

fn ok() -> atom {
    check_status@status()
}
EOF
cat > "$work/exttest/ext/check/inner/check_status.silica" <<'EOF'
export status/0;

fn status() -> atom {
    :ok
}
EOF
cat > "$work/exttest/src/thing_test.silica" <<'EOF'
use check;

fn main() -> atom {
    check@ok()
}
EOF
expect "test finds modules in ext/"     0 ""              -- "$cli" test "$work/exttest/src"

# --- argument handling of silica compiler -----------------------------------------------

expect "compiler rejects an unknown option" 1 ""          -- inws compiler --nonsense

# --- update notice on build, run and spec (no real network) -----------------------------

ucheck="$work/ucheck"
mkdir -p "$ucheck/cli/src" "$ucheck/bin" "$ucheck/spec" "$ucheck/curl"
sed 's/^SILICA_CLI_VERSION="dev"$/SILICA_CLI_VERSION="v0.0.1"/' "$root/src/silica.sh" > "$ucheck/cli/src/silica.sh"
chmod +x "$ucheck/cli/src/silica.sh"
ln -s "$ucheck/cli/src/silica.sh" "$ucheck/bin/silica"
printf 'old-compiler silica-1-host\n' > "$ucheck/bin/silica-compiler.release"
printf '# Spec\n' > "$ucheck/spec/silica-specification.md"
cat > "$ucheck/curl/curl" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do
  case "$a" in
    https://api.github.com/repos/Silica-Language-and-Compiler/silica-cli/releases/latest)
      printf '{\n  "tag_name": "v9.9.9"\n}\n'; exit 0 ;;
    https://api.github.com/repos/Silica-Language-and-Compiler/silica/releases/latest)
      printf '{\n  "tag_name": "new-compiler"\n}\n'; exit 0 ;;
  esac
done
exit 1
EOF
chmod +x "$ucheck/curl/curl"
ucheck_cli() {
  env -u SILICA_COMPILER PATH="$ucheck/curl:$PATH" SILICA_HOME="$ucheck" \
    SILICA_UPDATE_CHECK=1 SILICA_UPDATE_CHECK_SYNC=1 \
    "$ucheck/bin/silica" "$@"
}
out="$(ucheck_cli spec --path 2>&1 >/dev/null)"
case "$out" in
  *"silica-cli v9.9.9 is available (you have v0.0.1)"*"compiler new-compiler is available (you have old-compiler)"*)
    pass "spec notices a newer CLI and compiler" ;;
  *) fail "spec notices a newer CLI and compiler" "$out" ;;
esac
out="$(ucheck_cli spec --path 2>&1 >/dev/null)"
case "$out" in
  *"silica-cli v9.9.9 is available"*) pass "forced check is not throttled" ;;
  *) fail "forced check is not throttled" "$out" ;;
esac
out="$(env -u SILICA_COMPILER PATH="$ucheck/curl:$PATH" SILICA_HOME="$ucheck" SILICA_UPDATE_CHECK=1 SILICA_UPDATE_CHECK_SYNC=1 \
  SILICA_SKIP_UPDATE_CHECK=1 "$ucheck/bin/silica" spec --path 2>&1 >/dev/null)"
case "$out" in
  *available*) fail "SILICA_SKIP_UPDATE_CHECK skips the notice" "$out" ;;
  *) pass "SILICA_SKIP_UPDATE_CHECK skips the notice" ;;
esac

# A checkout of the CLI (this test's $cli) is not treated as an outdated release.
out="$(env -u SILICA_COMPILER PATH="$ucheck/curl:$PATH" SILICA_HOME="$ucheck" SILICA_UPDATE_CHECK=1 SILICA_UPDATE_CHECK_SYNC=1 \
  "$cli" spec --path 2>&1 >/dev/null)"
case "$out" in
  *"silica-cli"*"available"*) fail "a CLI checkout is not reported as outdated" "$out" ;;
  *"compiler new-compiler is available"*) pass "checkout still notices a newer compiler" ;;
  *) fail "checkout still notices a newer compiler" "$out" ;;
esac

# Matching tags print nothing.
cat > "$ucheck/curl/curl" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do
  case "$a" in
    https://api.github.com/repos/Silica-Language-and-Compiler/silica-cli/releases/latest)
      printf '{\n  "tag_name": "v0.0.1"\n}\n'; exit 0 ;;
    https://api.github.com/repos/Silica-Language-and-Compiler/silica/releases/latest)
      printf '{\n  "tag_name": "old-compiler"\n}\n'; exit 0 ;;
  esac
done
exit 1
EOF
chmod +x "$ucheck/curl/curl"
out="$(ucheck_cli spec --path 2>&1 >/dev/null)"
case "$out" in
  *available*) fail "up to date CLI and compiler print no notice" "$out" ;;
  *) pass "up to date CLI and compiler print no notice" ;;
esac

# The check does not delay spec: a slow lookup still returns --path immediately.
cat > "$ucheck/curl/curl" <<'EOF'
#!/usr/bin/env bash
sleep 2
for a in "$@"; do
  case "$a" in
    https://api.github.com/repos/Silica-Language-and-Compiler/silica-cli/releases/latest)
      printf '{\n  "tag_name": "v9.9.9"\n}\n'; exit 0 ;;
    https://api.github.com/repos/Silica-Language-and-Compiler/silica/releases/latest)
      printf '{\n  "tag_name": "new-compiler"\n}\n'; exit 0 ;;
  esac
done
exit 1
EOF
chmod +x "$ucheck/curl/curl"
printf 'old-compiler silica-1-host\n' > "$ucheck/bin/silica-compiler.release"
: > "$ucheck/bg.err"
start=$(date +%s)
env -u SILICA_COMPILER PATH="$ucheck/curl:$PATH" SILICA_HOME="$ucheck" SILICA_UPDATE_CHECK=1 \
  "$ucheck/bin/silica" spec --path >/dev/null 2>"$ucheck/bg.err"
elapsed=$(( $(date +%s) - start ))
if [ "$elapsed" -lt 2 ]; then
  pass "update check does not block spec"
else
  fail "update check does not block spec" "spec --path took ${elapsed}s"
fi
waited=0
while [ "$waited" -lt 6 ]; do
  if grep -q 'silica-cli v9.9.9 is available' "$ucheck/bg.err" \
     && grep -q 'compiler new-compiler is available' "$ucheck/bg.err"; then
    pass "background check prints after spec returns"
    break
  fi
  sleep 1
  waited=$((waited + 1))
done
[ "$waited" -lt 6 ] || fail "background check prints after spec returns" "$(cat "$ucheck/bg.err")"

# build and run start the same check (sync, so we can assert on stderr).
cat > "$ucheck/curl/curl" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do
  case "$a" in
    https://api.github.com/repos/Silica-Language-and-Compiler/silica-cli/releases/latest)
      printf '{\n  "tag_name": "v9.9.9"\n}\n'; exit 0 ;;
    https://api.github.com/repos/Silica-Language-and-Compiler/silica/releases/latest)
      printf '{\n  "tag_name": "new-compiler"\n}\n'; exit 0 ;;
  esac
done
exit 1
EOF
chmod +x "$ucheck/curl/curl"
out="$(ucheck_cli build 2>&1 >/dev/null)"
case "$out" in
  *"silica-cli v9.9.9 is available"*) pass "build notices a newer CLI" ;;
  *) fail "build notices a newer CLI" "$out" ;;
esac
out="$(ucheck_cli run 2>&1 >/dev/null)"
case "$out" in
  *"compiler new-compiler is available"*) pass "run notices a newer compiler" ;;
  *) fail "run notices a newer compiler" "$out" ;;
esac

printf '\n%d passed, %d failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
