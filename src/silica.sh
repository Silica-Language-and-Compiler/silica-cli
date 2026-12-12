#!/usr/bin/env bash
# silica — command line front end for the Silica compiler.
#
#   silica build <file-or-folder>   compile, assemble and link an executable
#   silica run   <file-or-folder>   build, then execute it
#   silica sildat <in> <out>        pack a text file (or a folder of them) into Silica store backings
#   silica test <folder-or-file>    build and run the *_test.silica programs under it
#   silica compiler [--build]       clone the compiler source (and build it)
#   silica install <pkg> [-v ver]   download a release zip into ./ext/<pkg>/, and list it in ./silica.bom
#   silica init [dir]               start a new project, with AI agent skills
#   silica init --extension [dir]   start a new extension from the extension template
#   silica update                   update the CLI, every installed compiler, the specification and stdlib
#   silica spec [--path|--minimal|--section <n>...]
#                                   where the specification is and how to read it (for AI)
#   silica version                  show which compiler is in use
#
# The compiler binary lives in ~/.silica/bin (override with SILICA_HOME). When it is
# missing, the newest GitHub release is queried and the binary for this machine is
# downloaded, along with the release's specification, unpacked flat into ~/.silica/spec.
# SILICA_COMPILER=/path/to/silica-compiler skips the download entirely.
#
# Written for the bash 3.2 that ships with macOS: no associative arrays, no mapfile.
set -uo pipefail

# Replaced with the release tag by the release workflow.
SILICA_CLI_VERSION="dev"

SILICA_REPO="${SILICA_REPO:-Silica-Language-and-Compiler/silica}"
SILICA_HOME="${SILICA_HOME:-$HOME/.silica}"
SILICA_BIN_DIR="$SILICA_HOME/bin"
SILICA_INSTALLED_COMPILER="$SILICA_BIN_DIR/silica-compiler"
SILICA_VERSION_FILE="$SILICA_BIN_DIR/silica-compiler.release"
SILICA_SPEC_DIR="$SILICA_HOME/spec"
SILICA_SPEC_VERSION_FILE="$SILICA_HOME/spec.release"  # outside spec/, which holds only .md
SILICA_STDLIB_DIR="$SILICA_HOME/stdlib"
SILICA_STDLIB_VERSION_FILE="$SILICA_HOME/stdlib.release"
BUILD_DIR_NAME=".silica-build"
# Serialises `silica build`, `run` and `test` in one project. Path: <project>/.silica-build/.lock
BUILD_LOCK_HELD=""
# Library modules: SILICA_STDLIB, else ~/.silica/stdlib when it exists (a build that needs it
# downloads it first; see ensure_stdlib).
if [ -z "${SILICA_STDLIB:-}" ] && [ -d "$SILICA_STDLIB_DIR" ]; then SILICA_STDLIB="$SILICA_STDLIB_DIR"; fi

# ---------------------------------------------------------------------------
# output helpers

if [ -t 2 ]; then
  c_red=$'\033[31m'; c_green=$'\033[32m'; c_cyan=$'\033[36m'; c_yellow=$'\033[33m'
  c_dim=$'\033[2m'; c_bold=$'\033[1m'; c_off=$'\033[0m'
else
  c_red=; c_green=; c_cyan=; c_yellow=; c_dim=; c_bold=; c_off=
fi

die()  { printf '%serror:%s %s\n' "$c_red" "$c_off" "$*" >&2; exit 1; }
info() { printf '%s%s%s\n' "$c_dim" "$*" "$c_off" >&2; }
warn() { printf '%swarning:%s %s\n' "$c_red" "$c_off" "$*" >&2; }
notice() { printf '%snotice: %s%s\n' "$c_yellow$c_bold" "$*" "$c_off" >&2; }
step() { printf '%s%12s%s %s\n' "$c_green$c_bold" "$1" "$c_off" "$2" >&2; }
# fd 9 is the terminal's stderr, so progress_run can draw while a caller discards stderr.
exec 9>&2

usage() {
  cat <<'EOF'
Usage: silica <command> [options] <file-or-folder>

Commands:
  build <path>    Compile <path> (a .silica file or a project folder) to an executable.
                  A folder compiles main.silica and the modules it uses (ext/ included);
                  *_test.silica files and modules nothing uses are left out.
                  First installs any extension that the project's silica.bom lists
                  and ext/ lacks, or holds in another version.
  run <path>      Build <path>, then execute it (extra args after -- go to the program)
  update          Update silica itself to the latest silica-cli release (when it was
                  installed by install.sh), then bring every compiler in ~/.silica/bin
                  (this machine's and any cross
                  compilers) up to the latest release, and install the language
                  specification (Markdown) into ~/.silica/spec and the standard
                  library sources into ~/.silica/stdlib. --target/--host also
                  install that compiler. `update --golden` instead pulls golden
                  assembly from a Trials run into a silica checkout's trials/
                  (see: silica update --help).
  sildat <in> <out>
                  Pack <in> into a Silica store backing at <out>: one record per
                  non-empty line, the line as a string. <in> may be a file or a
                  directory; with a directory (or when <out> is one), each file
                  becomes <out>/<name>.sildat, subfolders kept. --capacity must
                  match the program's (:backing) link (default: the smallest
                  multiple of 4096 that holds the lines). Needs python3.
  test <path>     Build and run every test under <path>: each file whose name ends in
                  _test.silica (a single .silica file is a test). A test passes when
                  its main returns :ok (exit status 2). -v and --rebuild as for build.
  compiler        Clone the Silica compiler source into ~/.silica/src/silica (or pull
                  it, when it is already there) and print the folder
  compiler --build
                  Also build the compiler from that source, seeded with the compiler
                  silica uses. Prints the new binary (binaries/silica-compiler).
  install <pkg>   Download the latest release zip of an extension into ./ext/<name>/,
                  <name> being the repository's name without its extension- prefix.
                  A plain name is the repository extension-<pkg> of
                  Silica-Language-and-Compiler (`install example` and
                  `install extension-example` both mean extension-example, installed
                  into ./ext/example/); owner/name is that repository as written. A
                  .zip URL (http, https, file) or a path to a zip works too. The
                  extension and its version are recorded in ./silica.bom (created when
                  missing); commit that file, and a build of a fresh clone installs
                  the same extensions. A package without a cryptography bill of
                  materials (CBOM, contract/cbom.cdx.json) is refused, here and in a
                  build, as is a release that does not match its .sha256.
  install <pkg> -v <version>
                  Download that release of <pkg> instead of the latest
  init [<folder>]
                  Create a new project in <folder> (default: here): main.silica, a
                  module and its test, README.md, AGENTS.md, and skills for Claude Code,
                  Codex and Grok (implement, debug, test; see: silica init --help)
  init --extension [<folder>]
                  Create a new extension (a library for `silica install`) in <folder>
                  (default: here) from the latest extension template release: sample
                  module and test, SPEC.md, silica.bom and a release workflow
                  (see: silica init --help)
  spec            Explain where the language specification is and how to use it
                  (written for AI agents; --path prints just the folder)
  spec --minimal [<document>]
                  Print only the section headings of the specification (or of
                  <document>, a file in ~/.silica/spec) with the line range each covers,
                  and how to read just the sections you need
  spec --section <number>... [--doc <document>]
                  Print just those numbered sections (e.g. 5.2.1 16.3.2), each with its
                  subsections, from the specification or <document>
  version         Print the compiler in use and the release it came from
  help            Show this message

Options for build and run:
  -o, --output <file>   Where to write the executable
                        (default: <project>/.silica-build/<name>/<name>)
  -v, --verbose         Show the compiler's full output
  --rebuild             Build from an empty build folder (by default a build reuses
                        what the last one made that is still up to date)
  --target <target>     Generate code for <target>: a platform (macos-applesilicon,
                        linux-aarch64, linux-x86_64) or a board (ESP32_S3_raw).
                        Default: this machine. A missing compiler is downloaded.
  --host <platform>     Use a compiler that runs on <platform> (default: this machine)

Environment:
  SILICA_COMPILER   Use this compiler binary instead of ~/.silica/bin/silica-compiler
  SILICA_HOME       Install root (default: ~/.silica)
  SILICA_SKIP_CLI_UPDATE
                    Set to 1 so that `silica update` does not update the CLI itself
  SILICA_SKIP_UPDATE_CHECK
                    Set to 1 so that `silica build`, `run` and `spec` do not look for
                    a newer CLI or compiler in the background
  SILICA_STDLIB     A folder of library .silica modules; a `use X;` that is not part of
                    the project is resolved to $SILICA_STDLIB/**/X.silica
                    (default: ~/.silica/stdlib, downloaded when first needed)
  GITHUB_TOKEN      Optional; raises the GitHub API rate limit when downloading

Examples:
  silica build hello.silica
  silica run my_app/
  silica run my_app -- --some-arg
  silica build my_app --target linux-aarch64
  silica build my_app --target ESP32_S3_raw
  silica sildat app.log app.sildat --capacity 1048576
  silica sildat logs/ backings/
  silica test my_app/
  silica compiler --build
  silica install example
  silica install example -v v0.1.0
  silica init
  silica init --extension my-extension
EOF
}

# ---------------------------------------------------------------------------
# platforms (mirrors project_makefiles/platform/platforms.mk)
#
# Two axes, as in the compiler repository:
#   host platform   where a compiler binary RUNS   (macos-applesilicon, linux-aarch64, linux-x86_64)
#   emit target     what a compiler generates code FOR: a host platform, or a board (ESP32_S3_raw)
#
# Release assets: silica-NNNNNN-<host> emits code for <host> itself; a cross compiler is
# silica-NNNNNN-<token>-<host>, where <token> is the emit target with hyphens turned into
# underscores (linux_aarch64, ESP32_S3_raw).

HOST_PLATFORMS="macos-applesilicon linux-aarch64 linux-x86_64"
# Board targets, spelled as their release assets spell them. Others are accepted as given.
KNOWN_BOARDS="ESP32_S3_raw STM32_L476RG_raw"

# The platform this machine is. (Named host_platform for history: it is the default --host.)
host_platform() {
  local s m
  s="$(uname -s)"; m="$(uname -m)"
  case "$s:$m" in
    Darwin:arm64)                     echo macos-applesilicon ;;
    Linux:aarch64|Linux:arm64)        echo linux-aarch64 ;;
    Linux:x86_64)                     echo linux-x86_64 ;;
    *) die "no Silica compiler is published for $s $m (supported: macOS Apple Silicon, Linux aarch64, Linux x86-64)" ;;
  esac
}

lowercase() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# Platform id for a host or target name in any of its spellings, or nothing for a board.
platform_of() { # platform_of <name>
  case "$(lowercase "$1")" in
    macos-applesilicon|macos_applesilicon|apple_silicon_mac|apple-silicon-mac) echo macos-applesilicon ;;
    linux-aarch64|linux_aarch64|linux-arm64|linux_arm64) echo linux-aarch64 ;;
    linux-x86_64|linux_x86_64|linux-x86-64|linux-amd64|linux_amd64) echo linux-x86_64 ;;
  esac
}

# The cross-compiler token for an emit target: the repository's emit-target name for a host
# platform (linux-aarch64 -> linux_aarch64), the name with underscores for a board.
target_token() { # target_token <platform-or-board>
  case "$1" in
    macos-applesilicon) echo apple_silicon_mac ;;
    linux-aarch64)      echo linux_aarch64 ;;
    linux-x86_64)       echo linux_x86_64 ;;
    *)                  printf '%s\n' "$1" | tr - _ ;;
  esac
}

# Validates --host / --target and sets, for the compiler that build, run and update work with:
#   SEL_HOST              the platform the compiler runs on
#   SEL_TARGET            what it emits code for: a host platform id, or a board name
#   SEL_TARGET_PLATFORM   the platform that runs the program (empty for a board)
#   SEL_TOKEN             the asset token (empty when the compiler is native: target = host)
#   SEL_LINK              its link in ~/.silica/bin, with the release record at "$SEL_LINK.release"
select_compiler() { # select_compiler <host-or-empty> <target-or-empty>
  local machine host target
  machine="$(host_platform)"
  if [ -n "$1" ]; then
    host="$(platform_of "$1")"
    [ -n "$host" ] || die "unknown host platform: $1 (expected one of: $HOST_PLATFORMS)"
  else
    host="$machine"
  fi
  target="${2:-$machine}"
  case "$target" in *[!A-Za-z0-9_-]*|'') die "invalid target name: $target" ;; esac

  SEL_HOST="$host"
  SEL_TARGET_PLATFORM="$(platform_of "$target")"
  if [ -n "$SEL_TARGET_PLATFORM" ]; then
    SEL_TARGET="$SEL_TARGET_PLATFORM"
  else
    # A board, named by its asset token: ESP32-S3_raw and esp32_s3_raw are both ESP32_S3_raw.
    local board
    SEL_TARGET="$(target_token "$target")"
    for board in $KNOWN_BOARDS; do
      if [ "$(lowercase "$board")" = "$(lowercase "$SEL_TARGET")" ]; then SEL_TARGET="$board"; fi
    done
  fi
  if [ "$SEL_TARGET_PLATFORM" = "$host" ]; then SEL_TOKEN=""; else SEL_TOKEN="$(target_token "$SEL_TARGET")"; fi

  # silica-compiler is this machine's native compiler (as it always was); a cross compiler is
  # silica-compiler-<token>, and one for another host also names that host.
  if [ "$host" = "$machine" ]; then
    if [ -z "$SEL_TOKEN" ]; then SEL_LINK="$SILICA_INSTALLED_COMPILER"
    else SEL_LINK="$SILICA_INSTALLED_COMPILER-$SEL_TOKEN"; fi
  else
    SEL_LINK="$SILICA_INSTALLED_COMPILER-$(target_token "$SEL_TARGET")@$host"
  fi
  # A board's spelling may differ in case from the installed link; reuse the installed one.
  if [ -n "$SEL_TOKEN" ] && [ ! -e "$SEL_LINK" ] && [ -d "$SILICA_BIN_DIR" ]; then
    local f want; want="$(lowercase "${SEL_LINK##*/}")"
    for f in "$SILICA_BIN_DIR"/silica-compiler-*; do
      case "$f" in *.release) continue ;; esac
      if [ "$(lowercase "${f##*/}")" = "$want" ]; then SEL_LINK="$f"; break; fi
    done
  fi

  if [ "$host" != "$machine" ]; then
    warn "using a compiler built for $host on this $machine machine; it may not run here"
  fi
}

# "linux-aarch64", or "ESP32_S3_raw (cross compiler on macos-applesilicon)", for messages.
describe_selection() {
  if [ -z "$SEL_TOKEN" ]; then printf '%s\n' "$SEL_TARGET"
  else printf '%s (cross compiler on %s)\n' "$SEL_TARGET" "$SEL_HOST"; fi
}

# ---------------------------------------------------------------------------
# compiler download

http_get() { # http_get <url> → stdout
  local auth=()
  if [ -n "${GITHUB_TOKEN:-}" ]; then auth=(-H "Authorization: Bearer $GITHUB_TOKEN"); fi
  curl -fsSL -H "Accept: application/vnd.github+json" ${auth[@]+"${auth[@]}"} "$1"
}

# Queries the latest release once (later calls reuse it) and sets:
#   REL_TAG        the release tag
#   REL_URLS       every asset's download URL, one per line
#   REL_SPEC_URL   silica-specification.zip (empty when the release has none)
query_latest_release() {
  [ -z "${REL_TAG:-}" ] || return 0
  local json url
  command -v curl >/dev/null 2>&1 || die "curl is required to download the compiler"
  json="$(http_get "https://api.github.com/repos/$SILICA_REPO/releases/latest")" \
    || die "could not query https://github.com/$SILICA_REPO/releases/latest"

  REL_TAG="$(printf '%s\n' "$json" | sed -n 's/^ *"tag_name": *"\([^"]*\)".*/\1/p' | head -n 1)"
  [ -n "$REL_TAG" ] || die "the latest release of $SILICA_REPO has no tag name"
  REL_URLS="$(printf '%s\n' "$json" | sed -n 's/^ *"browser_download_url": *"\([^"]*\)".*/\1/p')"
  REL_SPEC_URL=
  while IFS= read -r url; do
    [ "${url##*/}" = silica-specification.zip ] && REL_SPEC_URL="$url"
  done <<< "$REL_URLS"
}

# Splits a compiler asset name into its parts, or returns 1 when it is not one:
#   silica-NNNNNN-<host>           ASSET_NUM ASSET_HOST, ASSET_TOKEN empty
#   silica-NNNNNN-<token>-<host>   ASSET_NUM ASSET_TOKEN ASSET_HOST
# The compiler repository's seed compilers (token "seed") are not for users and are skipped.
parse_compiler_asset() { # parse_compiler_asset <name>
  local name="$1" rest h
  case "$name" in silica-[0-9]*) ;; *) return 1 ;; esac
  rest="${name#silica-}"; ASSET_NUM="${rest%%-*}"; rest="${rest#*-}"
  case "$ASSET_NUM" in ''|*[!0-9]*) return 1 ;; esac
  for h in $HOST_PLATFORMS; do
    if [ "$rest" = "$h" ]; then ASSET_HOST="$h"; ASSET_TOKEN=""; return 0; fi
    case "$rest" in
      *-"$h") ASSET_HOST="$h"; ASSET_TOKEN="${rest%-"$h"}"
              case "$ASSET_TOKEN" in ''|seed|*-*) return 1 ;; esac
              return 0 ;;
    esac
  done
  return 1
}

# Finds the compiler for <host> emitting <token> (empty: native) in the latest release and sets
# REL_COMPILER_NAME/_URL. Tokens compare case-insensitively. The numbers count down, so the
# lowest number is the newest compiler. Returns 1 when the release has none.
find_release_compiler() { # find_release_compiler <host> <token>
  local host="$1" token best_num="" url
  token="$(lowercase "$2")"
  query_latest_release
  REL_COMPILER_NAME=; REL_COMPILER_URL=
  while IFS= read -r url; do
    parse_compiler_asset "${url##*/}" || continue
    [ "$ASSET_HOST" = "$host" ] && [ "$(lowercase "$ASSET_TOKEN")" = "$token" ] || continue
    if [ -z "$best_num" ] || [ "$ASSET_NUM" -lt "$best_num" ]; then
      best_num="$ASSET_NUM"; REL_COMPILER_NAME="${url##*/}"; REL_COMPILER_URL="$url"
    fi
  done <<< "$REL_URLS"
  [ -n "$REL_COMPILER_URL" ]
}

# The targets the latest release has compilers for on <host>, space-separated.
release_targets_for_host() { # release_targets_for_host <host>
  local url out="" p
  query_latest_release
  while IFS= read -r url; do
    parse_compiler_asset "${url##*/}" || continue
    [ "$ASSET_HOST" = "$1" ] || continue
    if [ -z "$ASSET_TOKEN" ]; then out="$out $1"
    else p="$(platform_of "$ASSET_TOKEN")"; out="$out ${p:-$ASSET_TOKEN}"; fi
  done <<< "$REL_URLS"
  printf '%s\n' $out | LC_ALL=C sort -u | tr '\n' ' ' | sed 's/ $//'
}

# Downloads REL_COMPILER_NAME into ~/.silica/bin and points <link> at it, recording the release
# in <link>.release. Does nothing when <link> already is that compiler.
install_compiler_from_release() { # install_compiler_from_release <link>
  local link="$1" tag="$REL_TAG" name="$REL_COMPILER_NAME" url="$REL_COMPILER_URL" tmp

  if [ -x "$link" ] && [ -f "$link.release" ] && [ "$(cat "$link.release")" = "$tag $name" ]; then
    info "compiler is already the latest ($name from $tag)"
    return 0
  fi

  step Downloading "$name ($tag)"
  mkdir -p "$SILICA_BIN_DIR" || die "cannot create $SILICA_BIN_DIR"
  tmp="$SILICA_BIN_DIR/.$name.part"
  rm -f "$tmp"
  if ! curl -fL --progress-bar -o "$tmp" "$url"; then
    rm -f "$tmp"
    die "download failed: $url"
  fi
  chmod +x "$tmp"
  mv -f "$tmp" "$SILICA_BIN_DIR/$name"
  ln -sfn "$name" "$link"
  printf '%s %s\n' "$tag" "$name" > "$link.release"
  step Installed "$link -> $name"
}

# Installs the compiler select_compiler chose, from the latest release.
install_selected_compiler() {
  if ! find_release_compiler "$SEL_HOST" "$SEL_TOKEN"; then
    local have guess msg
    have="$(release_targets_for_host "$SEL_HOST")"
    msg="release $REL_TAG has no compiler for target $SEL_TARGET on $SEL_HOST"
    [ -z "$have" ] || msg="$msg

Targets available on $SEL_HOST: $have"
    guess="$(closest_target "$SEL_TARGET" "$have")"
    [ -z "$guess" ] || msg="$msg

Did you mean:
    $(command_with_target "$guess")"
    die "$msg"
  fi
  install_compiler_from_release "$SEL_LINK"
}

# The candidate closest to <name>, or nothing when none is close. Names compare in lowercase with
# only letters and digits kept, so esp32-s3, ESP32_S3 and esp32s3raw are all alike. A candidate
# that contains the name (or is contained by it) wins; otherwise the smallest edit distance, up
# to a third of the name's length.
closest_target() { # closest_target <name> <space-separated candidates>
  printf '%s\n' $2 | awk -v want="$1" '
    function norm(s) { s = tolower(s); gsub(/[^a-z0-9]/, "", s); return s }
    function dist(a, b,   i, j, la, lb, d, c) {
      la = length(a); lb = length(b)
      for (i = 0; i <= la; i++) d[i, 0] = i
      for (j = 0; j <= lb; j++) d[0, j] = j
      for (i = 1; i <= la; i++) for (j = 1; j <= lb; j++) {
        c = d[i-1, j-1] + (substr(a, i, 1) != substr(b, j, 1))
        if (d[i-1, j] + 1 < c) c = d[i-1, j] + 1
        if (d[i, j-1] + 1 < c) c = d[i, j-1] + 1
        d[i, j] = c
      }
      return d[la, lb]
    }
    BEGIN { w = norm(want); best = ""; bestd = int(length(w) / 3) + 1 }
    $0 != "" {
      c = norm($0)
      if (w != "" && (index(c, w) || index(w, c))) { if (!sub_hit) { sub_hit = $0 }; next }
      d = dist(w, c); if (d < bestd) { bestd = d; best = $0 }
    }
    END { if (sub_hit) print sub_hit; else if (best != "") print best }'
}

# The command line the user ran, with its --target replaced by <target> (or added).
command_with_target() { # command_with_target <target>
  local out="silica" arg skip=0 replaced=0
  for arg in ${SILICA_ARGS[@]+"${SILICA_ARGS[@]}"}; do
    if [ "$skip" = 1 ]; then skip=0; out="$out $1"; continue; fi
    case "$arg" in
      --target)   skip=1; replaced=1; out="$out --target" ;;
      --target=*) replaced=1; out="$out --target=$1" ;;
      *)          out="$out $(printf '%q' "$arg")" ;;
    esac
  done
  [ "$replaced" = 1 ] || out="$out --target $1"
  printf '%s\n' "$out"
}

unzip_to() { # unzip_to <zip> <dir>
  if command -v unzip >/dev/null 2>&1; then
    unzip -q -o "$1" -d "$2"
  elif command -v python3 >/dev/null 2>&1; then
    python3 -I -m zipfile -e "$1" "$2"
  elif command -v bsdtar >/dev/null 2>&1; then
    bsdtar -xf "$1" -C "$2"
  else
    warn "need unzip, python3 or bsdtar to unpack the specification"
    return 1
  fi
}

# Installs the release's silica-specification.zip into ~/.silica/spec as a flat folder of
# Markdown files. The zip keeps repository paths (compiler/design_documents/...), so links
# between the documents are rewritten to bare file names. Returns 1 (with a warning) on failure;
# a missing specification never stops a build.
install_spec_from_release() {
  local tag="$REL_TAG" url="$REL_SPEC_URL" tmp

  if [ -z "$url" ]; then
    warn "release $tag has no silica-specification.zip; specification not installed"
    return 1
  fi
  if [ -d "$SILICA_SPEC_DIR" ] && [ -f "$SILICA_SPEC_VERSION_FILE" ] \
     && [ "$(cat "$SILICA_SPEC_VERSION_FILE")" = "$tag" ]; then
    info "specification is already the latest ($tag)"
    return 0
  fi

  step Downloading "silica-specification.zip ($tag)"
  mkdir -p "$SILICA_HOME" || die "cannot create $SILICA_HOME"
  tmp="$(mktemp -d "$SILICA_HOME/.spec.XXXXXX")" || { warn "cannot create a temporary folder in $SILICA_HOME"; return 1; }

  if ! curl -fsSL -o "$tmp/spec.zip" "$url"; then
    rm -rf "$tmp"; warn "download failed: $url"; return 1
  fi
  mkdir -p "$tmp/unzipped" "$tmp/spec"
  if ! unzip_to "$tmp/spec.zip" "$tmp/unzipped"; then
    rm -rf "$tmp"; warn "could not unpack silica-specification.zip"; return 1
  fi

  # Flatten. The release workflow refuses duplicate file names, but guard anyway.
  local md base count=0
  while IFS= read -r md; do
    base="${md##*/}"
    if [ -e "$tmp/spec/$base" ]; then
      warn "specification has two files named $base; keeping the first"
      continue
    fi
    mv "$md" "$tmp/spec/$base"
    count=$((count + 1))
  done < <(find "$tmp/unzipped" -type f -name '*.md' | LC_ALL=C sort)
  if [ "$count" -eq 0 ]; then
    rm -rf "$tmp"; warn "silica-specification.zip holds no Markdown files"; return 1
  fi

  # ](../../ROADMAP.md) → ](ROADMAP.md), for every file that is part of the flat set.
  local script="$tmp/links.sed" f
  : > "$script"
  for f in "$tmp/spec"/*.md; do
    base="$(basename "$f" | sed 's/[.[\*^$]/\\&/g')"
    printf 's#](\\([^)#]*/\\)\\{0,1\\}%s#](%s#g\n' "$base" "$base" >> "$script"
  done
  for f in "$tmp/spec"/*.md; do
    sed -f "$script" "$f" > "$f.tmp" && mv "$f.tmp" "$f"
  done

  rm -rf "$SILICA_SPEC_DIR"
  mv "$tmp/spec" "$SILICA_SPEC_DIR"
  printf '%s\n' "$tag" > "$SILICA_SPEC_VERSION_FILE"
  rm -rf "$tmp"
  step Installed "$SILICA_SPEC_DIR ($count documents)"
}

# Installs the standard library sources (compiler/stdlib at the release's tag: .silica modules
# plus the .meta sidecars and C sources of their FFI wrappers) into ~/.silica/stdlib. A release
# ships only the compiler binary, so they are fetched from the repository itself: one tree query,
# then the raw files in a single curl run. A folder the CLI did not install (no stdlib.release)
# is the user's own and is left alone. Returns 1 (with a warning) on failure.
install_stdlib_from_release() { # install_stdlib_from_release <tag>
  local tag="$1" tmp json path

  if [ -d "$SILICA_STDLIB_DIR" ] && [ ! -f "$SILICA_STDLIB_VERSION_FILE" ]; then
    info "$SILICA_STDLIB_DIR was not installed by silica; leaving it as it is"
    return 0
  fi
  if [ -d "$SILICA_STDLIB_DIR" ] && [ "$(cat "$SILICA_STDLIB_VERSION_FILE")" = "$tag" ]; then
    info "standard library is already the latest ($tag)"
    return 0
  fi
  command -v curl >/dev/null 2>&1 || { warn "curl is required to download the standard library"; return 1; }

  step Downloading "standard library ($tag)"
  mkdir -p "$SILICA_HOME" || die "cannot create $SILICA_HOME"
  tmp="$(mktemp -d "$SILICA_HOME/.stdlib.XXXXXX")" || { warn "cannot create a temporary folder in $SILICA_HOME"; return 1; }

  if ! json="$(http_get "https://api.github.com/repos/$SILICA_REPO/git/trees/$tag:compiler/stdlib?recursive=1")"; then
    rm -rf "$tmp"; warn "could not list compiler/stdlib at $tag"; return 1
  fi
  # Each tree entry prints "path" before "type"; keep the blobs that are sources.
  : > "$tmp/curl.cfg"
  local count=0
  while IFS= read -r path; do
    case "$path" in *.silica|*.meta|*.c|*.h) ;; *) continue ;; esac
    case "$path" in *'"'*|*'\'*) continue ;; esac
    printf 'url = "https://raw.githubusercontent.com/%s/%s/compiler/stdlib/%s"\noutput = "%s/stdlib/%s"\n' \
      "$SILICA_REPO" "$tag" "$path" "$tmp" "$path" >> "$tmp/curl.cfg"
    count=$((count + 1))
  done < <(printf '%s\n' "$json" | awk '
    /^ *"path": / { p = $0; sub(/^ *"path": *"/, "", p); sub(/",? *$/, "", p) }
    /^ *"type": *"blob"/ { print p }')
  if [ "$count" -eq 0 ]; then
    rm -rf "$tmp"; warn "compiler/stdlib at $tag holds no sources"; return 1
  fi
  if ! curl -fsSL --create-dirs -K "$tmp/curl.cfg"; then
    rm -rf "$tmp"; warn "downloading the standard library failed"; return 1
  fi

  rm -rf "$SILICA_STDLIB_DIR"
  mv "$tmp/stdlib" "$SILICA_STDLIB_DIR"
  printf '%s\n' "$tag" > "$SILICA_STDLIB_VERSION_FILE"
  rm -rf "$tmp"
  step Installed "$SILICA_STDLIB_DIR ($count files)"
}

# `silica update`: brings every compiler installed in ~/.silica/bin up to the latest release (this
# machine's own compiler always, plus each cross compiler a build has installed, plus the one
# --host/--target name), then the specification and standard library. A specification or
# library failure is reported and makes the update fail, but leaves the compilers in place.
install_latest_release() {
  local ec=0 rel link name
  query_latest_release

  find_release_compiler "$(host_platform)" "" || die "release $REL_TAG has no compiler for $(host_platform)"
  install_compiler_from_release "$SILICA_INSTALLED_COMPILER"

  for rel in "$SILICA_BIN_DIR"/silica-compiler-*.release; do
    [ -f "$rel" ] || continue
    link="${rel%.release}"
    name="$(cut -d' ' -f2 "$rel")"
    if ! parse_compiler_asset "$name"; then
      warn "$rel names $name, which is not a compiler release asset; skipping"
      continue
    fi
    if find_release_compiler "$ASSET_HOST" "$ASSET_TOKEN"; then
      install_compiler_from_release "$link"
    else
      warn "release $REL_TAG has no $ASSET_TOKEN compiler for $ASSET_HOST; keeping $name"
    fi
  done

  if [ -n "${SEL_LINK:-}" ] && [ ! -f "$SEL_LINK.release" ]; then install_selected_compiler; fi

  install_spec_from_release || ec=1
  install_stdlib_from_release "$REL_TAG" || ec=1
  return "$ec"
}

# Prints the path of the compiler select_compiler chose, downloading it first if needed. The
# first download of all also installs the specification and standard library.
resolve_compiler() {
  if [ -n "${SILICA_COMPILER:-}" ]; then
    [ -x "$SILICA_COMPILER" ] || die "SILICA_COMPILER is not an executable file: $SILICA_COMPILER"
    printf '%s\n' "$SILICA_COMPILER"
    return
  fi
  if [ ! -x "$SEL_LINK" ]; then
    info "no Silica compiler for $(describe_selection) in $SILICA_BIN_DIR; fetching the latest release"
    {
      install_selected_compiler
      if [ ! -d "$SILICA_SPEC_DIR" ]; then
        install_spec_from_release || true
        install_stdlib_from_release "$REL_TAG" || true
      fi
    } >&2
  fi
  printf '%s\n' "$SEL_LINK"
}

# ---------------------------------------------------------------------------
# project layout

abs_path() { # abs_path <existing path>
  if [ -d "$1" ]; then (cd "$1" && pwd -P)
  else printf '%s/%s\n' "$(cd "$(dirname "$1")" && pwd -P)" "$(basename "$1")"
  fi
}

# Every .silica file under <root>, relative, sorted; build output and VCS dirs skipped. Test
# programs (*_test.silica, see silica test) are left out: each defines its own main, so they
# cannot be linked into the project. A test still builds on its own, with the files it uses.
list_units() {
  (cd "$1" && find . \( -name "$BUILD_DIR_NAME" -o -name .git -o -name _wd_probe -o -name .trial_stdlib \) -prune \
      -o -type f -name '*.silica' ! -name '*_test.silica' -print) | sed 's|^\./||' | LC_ALL=C sort -u
}

# The units of <all-units-file> (paths relative to <root>) that <entry> needs: the entry, then
# every unit whose module it uses, directly or through another unit. Every unit carrying a used
# module's name is taken, so a name defined twice still reaches topo_sort's duplicate check.
# A `use` that no unit satisfies is left for the standard library (or the compiler's error).
reachable_units() { # reachable_units <root> <entry> <all-units-file>
  local root="$1" entry="$2" all="$3" mod path reach_queue reach_new
  local seen=$'\n'"$entry"$'\n'
  printf '%s\n' "$entry"
  reach_queue=("$entry")
  while [ ${#reach_queue[@]} -gt 0 ]; do
    reach_new=()
    for mod in $(cd "$root" && used_modules "${reach_queue[@]}"); do
      while IFS= read -r path; do
        [ -n "$path" ] || continue
        case "$seen" in *$'\n'"$path"$'\n'*) continue ;; esac
        seen="$seen$path"$'\n'
        printf '%s\n' "$path"
        reach_new+=("$path")
      done < <(grep -E "(^|/)$mod\.silica\$" "$all" || true)
    done
    reach_queue=("${reach_new[@]+"${reach_new[@]}"}")
  done
}

# The ext/ folder of the project that holds <dir>: the nearest one in <dir> or a folder above
# it, looking no higher than the repository root (the first folder with a .git). Empty if none.
find_ext_dir() { # find_ext_dir <dir>
  local dir="$1"
  while :; do
    if [ -d "$dir/ext" ]; then printf '%s\n' "$dir/ext"; return 0; fi
    if [ -e "$dir/.git" ] || [ "$dir" = / ]; then return 0; fi
    dir="$(dirname "$dir")"
  done
}

# The folder whose silica.bom lists the extensions a build of <target> uses, or nothing. It is the
# folder whose ext/ the build reads: the project folder itself, or for a single file the nearest
# one up (see find_ext_dir). An installed extension's own silica.bom (ext/<name>/) does not count.
find_bom_dir() { # find_bom_dir <absolute target>
  local dir="$1"
  if [ -d "$dir" ]; then
    if [ -f "$dir/silica.bom" ]; then printf '%s\n' "$dir"; fi
    return 0
  fi
  dir="$(dirname "$dir")"
  while :; do
    if [ -f "$dir/silica.bom" ] && [ "$(basename "$(dirname "$dir")")" != ext ]; then
      printf '%s\n' "$dir"; return 0
    fi
    if [ -d "$dir/ext" ] || [ -e "$dir/.git" ] || [ "$dir" = / ]; then return 0; fi
    dir="$(dirname "$dir")"
  done
}

# Links the installed extension modules (ext/<pkg>/.../<module>.silica) that the units of a
# single-file build use, directly or through each other, into <build_dir>/.ext/, and lists them
# in <units-file>. A `use` the build already satisfies is left alone; one that no extension
# satisfies is left for the standard library. *_test.silica files under ext/ are not modules.
link_ext_units() { # link_ext_units <root> <build_dir> <units-file>
  local root="$1" build_dir="$2" units_file="$3" ext mods mod path added=1
  ext="$(find_ext_dir "$root")"
  [ -n "$ext" ] || return 0
  ext="$(abs_path "$ext")"
  while [ "$added" -eq 1 ]; do
    added=0
    mods="$(cd "$build_dir" && units=() && while IFS= read -r u; do units+=("$u"); done < .units && used_modules "${units[@]}")"
    for mod in $mods; do
      grep -qE "(^|/)$mod\.silica\$" "$units_file" && continue
      while IFS= read -r path; do
        [ -n "$path" ] || continue
        mkdir -p "$build_dir/.ext/$(dirname "$path")"
        ln -s "$ext/$path" "$build_dir/.ext/$path"
        printf '%s\n' ".ext/$path" >> "$units_file"
        added=1
      done < <(cd "$ext" && find . \( -name "$BUILD_DIR_NAME" -o -name .git \) -prune \
                 -o -type f -name "$mod.silica" -print | sed 's|^\./||' | LC_ALL=C sort)
    done
  done
}

# Modules named by `use` lines in the given files (one per line, unique).
used_modules() {
  awk '/^[[:space:]]*use[[:space:]]+/ {
         sub(/^[[:space:]]*use[[:space:]]+/, ""); sub(/;.*$/, "")
         n = split($0, d, /,/)
         for (i = 1; i <= n; i++) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", d[i]); if (d[i] != "") print d[i] }
       }' "$@" | LC_ALL=C sort -u
}

# Topological order of the units listed in <units-file> (paths relative to cwd):
# dependencies first, <entry> last. Same algorithm as project_makefiles/topo_silica_config.sh.
topo_sort() { # topo_sort <units-file> <entry-path>
  awk -v units_file="$1" -v entry="$2" '
  function modname(p, b) { b = p; sub(/^.*\//, "", b); sub(/\.silica$/, "", b); return b }
  function trim(s) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); return s }
  function insert_ready(p, i) { i = ++rn; while (i > 1 && ready[i-1] > p) { ready[i] = ready[i-1]; i-- } ready[i] = p }
  BEGIN {
    n = 0
    while ((getline path < units_file) > 0) {
      if (path == "") continue
      m = modname(path)
      if (m in mod_path && mod_path[m] != path) {
        printf "duplicate module name \"%s\":\n  %s\n  %s\n", m, mod_path[m], path > "/dev/stderr"; exit 1
      }
      mod_path[m] = path; paths[++n] = path; indeg[path] = 0
    }
    close(units_file)
    for (i = 1; i <= n; i++) {
      path = paths[i]
      while ((getline line < path) > 0) {
        if (line !~ /^[[:space:]]*use[[:space:]]+/) continue
        sub(/^[[:space:]]*use[[:space:]]+/, "", line); sub(/;.*$/, "", line)
        nd = split(line, deps, /,/)
        for (d = 1; d <= nd; d++) {
          dep = trim(deps[d])
          if (dep == "" || !(dep in mod_path)) continue
          dp = mod_path[dep]
          if (dp == path || ((dp, path) in seen)) continue
          seen[dp, path] = 1; adj[dp] = adj[dp] path "\n"; indeg[path]++
        }
      }
      close(path)
    }
    rn = 0
    for (i = 1; i <= n; i++) if (indeg[paths[i]] == 0 && paths[i] != entry) insert_ready(paths[i])
    out = 0
    while (rn > 0) {
      p = ready[1]; for (i = 1; i < rn; i++) ready[i] = ready[i+1]; rn--
      order[++out] = p; done[p] = 1
      nk = split(adj[p], kids, "\n")
      for (k = 1; k <= nk; k++) {
        c = kids[k]; if (c == "") continue
        if (--indeg[c] == 0 && c != entry) insert_ready(c)
      }
    }
    if (entry in indeg) {
      if (indeg[entry] != 0) { printf "%s is part of a use-dependency cycle\n", entry > "/dev/stderr"; exit 1 }
      order[++out] = entry; done[entry] = 1
    }
    if (out != n) {
      print "use-dependency cycle among:" > "/dev/stderr"
      for (i = 1; i <= n; i++) if (!(paths[i] in done)) printf "  %s\n", paths[i] > "/dev/stderr"
      exit 1
    }
    for (i = 1; i <= out; i++) print order[i]
  }'
}

# Finds <module>.silica under $SILICA_STDLIB (first match), or nothing.
find_stdlib_module() {
  [ -n "${SILICA_STDLIB:-}" ] && [ -d "$SILICA_STDLIB" ] || return 0
  find "$SILICA_STDLIB" -type f -name "$1.silica" 2>/dev/null | LC_ALL=C sort | head -n 1
}

# When the project `use`s a module it does not define and no library folder is set, downloads the
# standard library of the selected compiler's release (a compiler set with SILICA_COMPILER has
# no known release, so then nothing is downloaded).
ensure_stdlib() { # ensure_stdlib <build_dir>
  [ -z "${SILICA_STDLIB:-}" ] || return 0
  [ -z "${SILICA_COMPILER:-}" ] && [ -f "$SEL_LINK.release" ] || return 0
  local mod missing=0
  for mod in $(cd "$1" && units=() && while IFS= read -r u; do units+=("$u"); done < .units && used_modules "${units[@]}"); do
    grep -qE "(^|/)$mod\.silica\$" "$1/.units" || { missing=1; break; }
  done
  [ "$missing" = 1 ] || return 0
  install_stdlib_from_release "$(cut -d' ' -f1 "$SEL_LINK.release")" >&2 || return 0
  [ -d "$SILICA_STDLIB_DIR" ] && SILICA_STDLIB="$SILICA_STDLIB_DIR"
}

# FFI wrapper sidecars. The compiler reads a module's `wrapper_meta "<path>"` relative to the
# build directory, so the project's own dangerous_exposure_source/ is mirrored there file by
# file (its folders stay real, so archives built later never land in the source tree). Then
# each installed extension's ext/<name>/dangerous_exposure_source/ is mirrored the same way, for
# the files the project does not provide (FFI wrapper specification §14.1: a library keeps its
# sidecars beside its modules). A sidecar still missing (a standard library module's) is taken
# from SILICA_STDLIB by file name.
link_ffi_sidecars() { # link_ffi_sidecars <root> <build_dir>
  local root="$1" build_dir="$2" f meta lib ext_src dest parent want base
  if [ -d "$root/dangerous_exposure_source" ]; then
    while IFS= read -r f; do
      mkdir -p "$build_dir/dangerous_exposure_source/$(dirname "$f")"
      rm -f "$build_dir/dangerous_exposure_source/$f"  # an archive an earlier build made
      ln -s "$root/dangerous_exposure_source/$f" "$build_dir/dangerous_exposure_source/$f"
    done < <(cd "$root/dangerous_exposure_source" && find . \( -type f -o -type l \) | sed 's|^\./||')
  fi
  for ext_src in "$root"/ext/*/dangerous_exposure_source; do
    [ -d "$ext_src" ] || continue
    mkdir -p "$build_dir/dangerous_exposure_source"
    base="$(cd "$build_dir/dangerous_exposure_source" && pwd -P)"
    while IFS= read -r f; do
      dest="$build_dir/dangerous_exposure_source/$f"
      [ -L "$dest" ] && continue  # the project, or an extension listed earlier, provides it
      # A folder the project links in whole (an older way to reach ext/) provides it as well:
      # nothing is written through such a link.
      parent="$(dirname "$dest")"
      want="$base"; [ "$(dirname "$f")" = . ] || want="$base/$(dirname "$f")"
      [ -d "$parent" ] && [ "$(cd "$parent" && pwd -P)" != "$want" ] && continue
      mkdir -p "$parent"
      rm -f "$dest"  # an archive an earlier build made
      ln -s "$ext_src/$f" "$dest"
    done < <(cd "$ext_src" && find . \( -type f -o -type l \) | sed 's|^\./||' | LC_ALL=C sort)
  done
  [ -n "${SILICA_STDLIB:-}" ] || return 0
  while IFS= read -r meta; do
    case "$meta" in ''|/*|*..*) continue ;; esac
    [ -e "$build_dir/$meta" ] && continue
    lib="$(find "$SILICA_STDLIB" -name "$(basename "$meta")" \( -type f -o -type l \) 2>/dev/null | LC_ALL=C sort | head -n 1)"
    [ -n "$lib" ] || continue
    mkdir -p "$build_dir/$(dirname "$meta")"
    ln -s "$lib" "$build_dir/$meta"
  done < <(cd "$build_dir" && while IFS= read -r u; do
             sed -n 's/^[[:space:]]*wrapper_meta[[:space:]]*"\([^"]*\)".*/\1/p' "$u"
           done < .units | LC_ALL=C sort -u)
}

# Prebuilt FFI archives. The compiler requires dangerous_exposure_source/lib/lib<name>.a for each
# `link_library: "<name>"` a sidecar declares (FFI wrapper specification, silica.link). One the
# project ships is used as it is; a missing one is built from <name>.c beside the sidecar, which is
# how the standard library keeps its C wrappers. With no such source the compiler reports E4034.
# An archive an earlier build made is kept until its C source changes, or another source takes
# its place (a project's own <name>.c in place of an extension's, say).
build_ffi_archives() { # build_ffi_archives <build_dir> <cc> [cflags...]
  local build_dir="$1" cc="$2" meta real name archive src built
  shift 2
  [ -d "$build_dir/dangerous_exposure_source" ] || return 0
  while IFS= read -r meta; do
    real="$meta"
    if [ -L "$real" ]; then
      real="$(readlink "$meta")"
      case "$real" in /*) ;; *) real="$(dirname "$meta")/$real" ;; esac
    fi
    while IFS= read -r name; do
      archive="$build_dir/dangerous_exposure_source/lib/lib$name.a"
      [ -L "$archive" ] && continue  # the project ships it
      # The C source in the build folder beside the sidecar (the project's own when it gives
      # one), else the one beside the sidecar's real file (a library's).
      src="$(dirname "$meta")/$name.c"
      [ -f "$src" ] || src="$(dirname "$real")/$name.c"
      [ -f "$src" ] || continue
      # Kept while it was built from this same source file with this same content.
      built="$src $("${SHA256[@]}" "$src" | cut -d' ' -f1)"
      [ -f "$archive" ] && [ "$(cat "$build_dir/.ffi/$name.source" 2>/dev/null)" = "$built" ] && continue
      command -v ar >/dev/null 2>&1 || die "ar is required to build lib$name.a"
      step Building "lib$name.a"
      mkdir -p "$build_dir/.ffi" "$(dirname "$archive")"
      "$cc" -O2 "$@" -c "$src" -o "$build_dir/.ffi/$name.o" || die "compiling $src failed"
      rm -f "$archive"
      ar rcs "$archive" "$build_dir/.ffi/$name.o" || die "creating lib$name.a failed"
      printf '%s\n' "$built" > "$build_dir/.ffi/$name.source"
    done < <(sed -n 's/^[[:space:]]*link_library:[[:space:]]*"\([^"]*\)".*/\1/p' "$meta")
  done < <(find -L "$build_dir/dangerous_exposure_source" -name '*.meta' 2>/dev/null | LC_ALL=C sort)
}

# SHA-256 of the files named (or of stdin), in sha256sum's "<hash>  <file>" format.
if command -v sha256sum >/dev/null 2>&1; then SHA256=(sha256sum); else SHA256=(shasum -a 256); fi

# One hash of the tools a build uses: the compiler, this script and the settings given. What a
# build folder holds (objects, FFI archives) is only reused by a build with the same toolchain.
toolchain_key() { # toolchain_key <compiler> [setting...]
  local compiler="$1"
  shift
  { printf 'setting %s\n' "$@"; "${SHA256[@]}" "$compiler" "${BASH_SOURCE[0]}" | cut -d' ' -f1; } \
    | "${SHA256[@]}" | cut -d' ' -f1
}

# One hash of everything a build's output depends on: the toolchain key and the content of every
# input linked into the build folder (the project's modules, the library modules and FFI sidecars),
# plus the C sources of library FFI archives. A build whose fingerprint matches the last one's
# would produce the same program.
build_fingerprint() { # build_fingerprint <build_dir> <toolchain key> [setting...]
  local dir="$1"
  shift
  {
    printf 'setting %s\n' "$@"
    cat "$dir/.units"
    (cd "$dir" && find . -type l -print0 | LC_ALL=C sort -z | xargs -0 "${SHA256[@]}")
    # Library sidecars are links into SILICA_STDLIB; their archives build from .c files there.
    find "$dir" -type l -name '*.meta' -exec readlink {} \; | while IFS= read -r meta; do
      find "$(dirname "$meta")" -maxdepth 1 -type f -name '*.c'
    done | LC_ALL=C sort -u | while IFS= read -r src; do "${SHA256[@]}" "$src"; done
  } | "${SHA256[@]}" | cut -d' ' -f1
}

# Decides which units keep the .sams/.iface of an earlier build, and lists them in
# silica.up_to_date, where the compiler skips them. Run in the build folder after silica.config
# is written. .unit_hashes holds the SHA-256 of each unit's source as the last successful build
# compiled it, and one of the FFI sidecars. A unit is up to date when its source hash is
# unchanged, its .sams is there, and every unit it `use`s is up to date too, so a change reaches
# all the units that depend on it, directly or not. A changed sidecar makes no unit up to date.
# Writes .unit_hashes.next, which becomes .unit_hashes once the compile succeeds; until then
# .unit_hashes keeps only the units that are not being compiled again.
plan_incremental() {
  local f
  # Output of units that are no longer part of the build.
  while IFS= read -r f; do
    [ -e "${f%.*}.silica" ] || rm -f "$f" "${f%.*}.o"
  done < <(find . -type f \( -name '*.sams' -o -name '*.iface' \) ! -name '__silica_runtime.sams' | sed 's|^\./||')
  {
    tr '\n' '\0' < silica.config | xargs -0 "${SHA256[@]}"
    if [ -d dangerous_exposure_source ]; then
      printf '%s  /sidecars\n' "$(find dangerous_exposure_source -type l -print0 | LC_ALL=C sort -z \
        | xargs -0 "${SHA256[@]}" | "${SHA256[@]}" | cut -d' ' -f1)"
    fi
  } > .unit_hashes.next
  find . -type f -name '*.sams' | sed 's|^\./||' > .sams_present
  touch .unit_hashes
  awk -v prev_file=.unit_hashes -v cur_file=.unit_hashes.next -v sams_file=.sams_present -v record=.unit_hashes.kept '
    function modname(p, b) { b = p; sub(/^.*\//, "", b); sub(/\.silica$/, "", b); return b }
    function trim(s) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); return s }
    function load(file, arr,   l, h) {
      while ((getline l < file) > 0) { h = l; sub(/ .*/, "", h); sub(/^[^ ]* \*? ?/, "", l); arr[l] = h }
      close(file)
    }
    BEGIN {
      load(prev_file, prev); load(cur_file, cur)
      while ((getline l < sams_file) > 0) has_sams[l] = 1
      close(sams_file)
      sidecars_same = (("/sidecars" in prev) == ("/sidecars" in cur)) && prev["/sidecars"] == cur["/sidecars"]
    }
    NF { paths[++n] = $0; mod_path[modname($0)] = $0 }
    END {
      printf "" > record
      if (sidecars_same && ("/sidecars" in cur)) printf "%s  /sidecars\n", cur["/sidecars"] > record
      for (i = 1; i <= n; i++) {
        p = paths[i]; s = p; sub(/\.silica$/, ".sams", s)
        ok = sidecars_same && (p in prev) && prev[p] == cur[p] && (s in has_sams)
        while (ok && (getline line < p) > 0) {
          if (line !~ /^[[:space:]]*use[[:space:]]+/) continue
          sub(/^[[:space:]]*use[[:space:]]+/, "", line); sub(/;.*$/, "", line)
          nd = split(line, deps, /,/)
          for (d = 1; d <= nd; d++) {
            dep = trim(deps[d])
            if (dep in mod_path && mod_path[dep] != p && !(mod_path[dep] in fresh)) ok = 0
          }
        }
        close(p)
        if (ok) { fresh[p] = 1; print p; printf "%s  %s\n", cur[p], p > record }
      }
    }' silica.config > silica.up_to_date || return 1
  mv .unit_hashes.kept .unit_hashes
  rm -f .sams_present
  [ -s silica.up_to_date ] || rm -f silica.up_to_date
}

# ---------------------------------------------------------------------------
# build

# Runs the compiler with its output appended to <log>, and meanwhile redraws one Cargo-style
# progress line on the terminal from what the log says so far:
#      Building [=========>               ] 3/10: dangerous_store
# The compiler parses every unit, then compiles them one by one, logging each phase
# ("  Type checking...") and "Finished compiling <unit>" at the end of each. The line is
# erased when the compiler exits. Returns the compiler's exit status.
# Arguments: <log> <unit count> <build dir> <compiler>
COMPILE_PHASES=10  # phases the compiler logs per unit (Module checking … Emitting)
run_with_progress() {
  local log="$1" total="$2" dir="$3" compiler="$4"
  local pid ec cols width=25
  cols="$(tput cols 2>/dev/null || echo 80)"
  (cd "$dir" && exec "$compiler") >> "$log" 2>&1 &
  pid=$!
  # A background job in a script ignores SIGINT, so pass Ctrl-C (and kills) on to it.
  trap 'kill "$pid" 2>/dev/null; printf "\r\033[K" >&2; exit 130' INT TERM

  local frame=0 spin='|/-\'
  while kill -0 "$pid" 2>/dev/null; do
    local ndone phase parsing unit
    read -r ndone phase parsing unit < <(awk '
      /^Finished compiling /   { done++; phase = 0; next }
      /^Parsing *$/            { state = "p"; next }
      /^Compiling *$/          { state = "c"; phase = 0; next }
      /\.silica\.\.\.$/        { unit = $0; sub(/\.silica\.\.\.$/, "", unit); sub(/.*\//, "", unit); next }
      /^  [A-Za-z].*\.\.\.$/   { if (state == "c") phase++; next }
      END { printf "%d %d %d %s\n", done, phase, (state != "c"), unit }' "$log" 2>/dev/null)
    : "${ndone:=0}" "${phase:=0}" "${parsing:=1}"
    [ "$ndone" -le "$total" ] || ndone="$total"
    [ "$phase" -lt "$COMPILE_PHASES" ] || phase=$((COMPILE_PHASES - 1))

    # Filled cells: finished units plus the share of the current one.
    local filled=$(( (ndone * COMPILE_PHASES + phase) * width / (total * COMPILE_PHASES) ))
    [ "$filled" -le "$width" ] || filled="$width"
    local bar="" i=0
    while [ "$i" -lt "$width" ]; do
      if [ "$i" -lt "$filled" ]; then bar="$bar="
      elif [ "$i" -eq "$filled" ]; then bar="$bar>"
      else bar="$bar "; fi
      i=$((i + 1))
    done
    local what="${unit:-}"
    [ "$parsing" = 1 ] && what="parsing${unit:+ $unit}"
    local line
    line="$(printf '[%s] %d/%d %s: %s' "$bar" "$ndone" "$total" "${spin:$((frame % 4)):1}" "$what")"
    # Keep it to one terminal row so \r can redraw it.
    line="${line:0:$((cols > 14 ? cols - 14 : 1))}"
    printf '\r\033[K%s%12s%s %s' "$c_bold$c_cyan" Building "$c_off" "$line" >&2
    frame=$((frame + 1))
    sleep 0.1
  done
  wait "$pid"; ec=$?
  trap - INT TERM
  printf '\r\033[K' >&2
  return "$ec"
}

# One `silica build`, `run` or `test` of a project at a time. The lock file is
# <project>/.silica-build/.lock and holds the holder's pid. It is removed when the
# build returns, when it fails (`die`), and when this process exits (EXIT trap:
# SIGINT, SIGTERM, SIGHUP, and a normal or failed exit). A lock whose pid is no
# longer running is leftover (kill -9, crash) and is taken.
release_build_lock() {
  local lock="${BUILD_LOCK_HELD:-}"
  BUILD_LOCK_HELD=""
  trap - EXIT INT TERM HUP
  [ -n "$lock" ] || return 0
  if [ -f "$lock" ] && [ "$(cat "$lock" 2>/dev/null || true)" = "$$" ]; then
    rm -f "$lock"
  fi
}

acquire_build_lock() { # acquire_build_lock <project-root>
  local root="$1"
  local dir="$root/$BUILD_DIR_NAME"
  local lock="$dir/.lock"
  local holder announced=""
  mkdir -p "$dir" || die "cannot create $dir"
  while true; do
    if [ -f "$lock" ]; then
      holder="$(cat "$lock" 2>/dev/null || true)"
      if [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null; then
        if [ "$announced" != "$holder" ]; then
          step Waiting "another silica command is using this project (pid $holder)"
          announced="$holder"
        fi
        sleep 0.2
        continue
      fi
      # Leftover from a process that did not clean up.
      if [ "$(cat "$lock" 2>/dev/null || true)" = "$holder" ]; then
        rm -f "$lock"
      fi
    fi
    # noclobber: creating the file fails if it already exists (atomic on a local disk).
    if (set -C; printf '%s\n' "$$" > "$lock") 2>/dev/null; then
      BUILD_LOCK_HELD="$lock"
      trap 'release_build_lock' EXIT
      trap 'release_build_lock; exit 130' INT
      trap 'release_build_lock; exit 143' TERM
      trap 'release_build_lock; exit 129' HUP
      return 0
    fi
    sleep 0.2
  done
}

# Sets BUILT_EXE to the linked executable. Arguments: <path> <output-or-empty> <verbose 0|1>
# <rebuild 0|1>. The build folder persists between builds: a build whose inputs match the last
# one's (see build_fingerprint) reuses its program, and otherwise only the assembly that changed
# is assembled again. <rebuild> 1 starts from an empty build folder.
build_project() {
  local target="$1" output="$2" verbose="$3" rebuild="${4:-0}"
  local root entry name build_dir

  [ -e "$target" ] || die "no such file or folder: $target"
  target="$(abs_path "$target")"

  if [ -d "$target" ]; then
    root="$target"
    name="$(basename "$root")"
    if [ -f "$root/main.silica" ]; then
      entry="main.silica"
    else
      local candidates
      candidates="$(cd "$root" && grep -lE '^[[:space:]]*fn[[:space:]]+main[[:space:]]*\(' *.silica 2>/dev/null || true)"
      case "$(printf '%s\n' "$candidates" | grep -c .)" in
        1) entry="$candidates" ;;
        0) die "$root has no main.silica (and no top-level .silica file defines fn main)" ;;
        *) die "$root has several files defining fn main; add a main.silica or build one file:
$(printf '  %s\n' $candidates)" ;;
      esac
    fi
  else
    case "$target" in *.silica) ;; *) die "$target is not a .silica file" ;; esac
    root="$(dirname "$target")"
    entry="$(basename "$target")"
    name="${entry%.silica}"
  fi

  acquire_build_lock "$root"

  # The extensions the project's silica.bom lists, before anything looks in ext/.
  local bom_dir
  bom_dir="$(find_bom_dir "$target")"
  if [ -n "$bom_dir" ]; then
    (cd "$bom_dir" && install_dependencies) || exit 1
  fi

  # This machine's own target keeps the plain layout; any other target gets its own folder, so
  # building for several targets never mixes their output.
  local machine; machine="$(host_platform)"
  if [ "$SEL_TARGET" = "$machine" ]; then
    build_dir="$root/$BUILD_DIR_NAME/$name"
  else
    build_dir="$root/$BUILD_DIR_NAME/$SEL_TARGET/$name"
  fi
  if [ -z "$SEL_TARGET_PLATFORM" ] && [ -n "$output" ]; then
    die "-o does not apply to $SEL_TARGET: a board target is compiled to assembly only"
  fi
  [ -n "$output" ] || output="$build_dir/$name"
  case "$output" in /*) ;; *) output="$PWD/$output" ;; esac

  local compiler platform="$SEL_TARGET_PLATFORM"
  compiler="$(resolve_compiler)" || exit 1

  # The C toolchain for the target: it builds any missing FFI archive now, and assembles and
  # links later. A target other than this machine needs a cross toolchain: CC, or the usual
  # GNU cross compiler for it. A board has no toolchain here; its build stops at assembly.
  local cc asflags ldflags cflags
  cc="${CC:-}"
  if [ -n "$platform" ] && [ "$platform" != "$machine" ] && [ -z "$cc" ]; then
    local candidate
    case "$platform" in
      linux-aarch64) candidate=aarch64-linux-gnu-gcc ;;
      linux-x86_64)  candidate=x86_64-linux-gnu-gcc ;;
      *)             candidate= ;;
    esac
    if [ -n "$candidate" ] && command -v "$candidate" >/dev/null 2>&1; then
      cc="$candidate"
    else
      die "building for $platform on $machine needs a C toolchain that targets $platform to assemble and link; set CC${candidate:+ (for example CC=$candidate)}"
    fi
  fi
  case "$platform" in
    macos-*)
      [ -n "$cc" ] || cc=clang
      asflags=(-mmacosx-version-min="${MACOS_MIN_VERSION:-26.0}")
      cflags=("${asflags[@]}")
      # Entry symbol is `main`; deep recursion wants a larger main-thread stack.
      # shellcheck disable=SC2054  # the commas belong to -Wl, they do not separate elements
      ldflags=(-Wl,-e,main -Wl,-stack_size,0x10000000) ;;
    linux-*)
      [ -n "$cc" ] || cc=cc
      asflags=()
      cflags=(-D_GNU_SOURCE)
      # crt1.o calls main; data tables hold absolute addresses (-no-pie); the failure banner
      # resolves behavior names through dladdr (-rdynamic).
      ldflags=(-no-pie -rdynamic -lpthread) ;;
    '')
      asflags=(); cflags=(); ldflags=() ;;
  esac
  if [ -n "$platform" ]; then
    command -v "$cc" >/dev/null 2>&1 || die "$cc is required to assemble and link Silica programs"
  fi

  # The build directory mirrors the project through symlinks. The compiler writes .sams/.iface
  # beside each path it reads, so the source tree itself stays untouched. The folder persists
  # between builds so its objects and FFI archives can be reused; a different toolchain (or
  # --rebuild) empties it first. The mirror itself is made afresh every time.
  local toolchain
  toolchain="$(toolchain_key "$compiler" "target=$SEL_TARGET" "platform=$platform" "cc=$cc" \
    "asflags=${asflags[*]-}" "cflags=${cflags[*]-}" "ldflags=${ldflags[*]-}")" \
    || die "could not fingerprint the toolchain"
  rm -rf "$build_dir.staging"  # left by an earlier version of this script
  if [ "$rebuild" = 1 ] || [ "$(cat "$build_dir/.toolchain" 2>/dev/null)" != "$toolchain" ]; then
    rm -rf "$build_dir"
  fi
  mkdir -p "$build_dir" || die "cannot create $build_dir"
  printf '%s\n' "$toolchain" > "$build_dir/.toolchain"
  find "$build_dir" -type l -exec rm -f {} + 2>/dev/null

  local units_file="$build_dir/.units"
  if [ -d "$target" ]; then
    # A folder: the entry plus the project modules it (transitively) uses, found anywhere under
    # the folder, ext/ included. A module nothing reaches is not compiled, so an installed
    # extension that only tests use (ext/test/, say) stays out of the program.
    local all_file="$build_dir/.all_units"
    list_units "$root" > "$all_file"
    reachable_units "$root" "$entry" "$all_file" > "$units_file"
  else
    # A single file: the file itself plus any sibling modules it (transitively) uses.
    printf '%s\n' "$entry" > "$units_file"
    local frontier="$entry" mod
    while [ -n "$frontier" ]; do
      local next=""
      for mod in $(cd "$root" && used_modules $frontier); do
        if [ -f "$root/$mod.silica" ] && ! grep -qxF "$mod.silica" "$units_file"; then
          printf '%s\n' "$mod.silica" >> "$units_file"
          next="$next $mod.silica"
        fi
      done
      frontier="${next# }"
    done
  fi
  [ -s "$units_file" ] || die "no .silica files found in $root"

  local unit
  while IFS= read -r unit; do
    mkdir -p "$build_dir/$(dirname "$unit")"
    ln -s "$root/$unit" "$build_dir/$unit"
  done < "$units_file"

  # A single file (a test, usually) also gets the installed extensions it uses. A folder build
  # already has them: they are under the folder.
  [ -d "$target" ] || link_ext_units "$root" "$build_dir" "$units_file"

  # Library modules from SILICA_STDLIB for any `use` the project does not satisfy itself.
  ensure_stdlib "$build_dir"
  if [ -n "${SILICA_STDLIB:-}" ] && [ -d "$SILICA_STDLIB" ]; then
    SILICA_STDLIB="$(abs_path "$SILICA_STDLIB")"  # the links below must not be relative
  fi
  if [ -n "${SILICA_STDLIB:-}" ]; then
    local added=1
    while [ "$added" -eq 1 ]; do
      added=0
      local mods
      # Read .units line by line so paths containing spaces stay whole.
      mods="$(cd "$build_dir" && units=() && while IFS= read -r u; do units+=("$u"); done < .units && used_modules "${units[@]}")"
      for mod in $mods; do
        grep -qE "(^|/)$mod\.silica\$" "$units_file" && continue
        local lib; lib="$(find_stdlib_module "$mod")"
        [ -n "$lib" ] || continue
        mkdir -p "$build_dir/.stdlib"
        ln -s "$lib" "$build_dir/.stdlib/$mod.silica"
        printf '%s\n' ".stdlib/$mod.silica" >> "$units_file"
        added=1
      done
    done
  fi

  link_ffi_sidecars "$root" "$build_dir"

  # Nothing changed since the last build (and its program is still there): reuse it.
  local fingerprint
  fingerprint="$(build_fingerprint "$build_dir" "$toolchain" "output=$output")" \
    || die "could not fingerprint the build inputs"
  if [ "$(cat "$build_dir/.fingerprint" 2>/dev/null)" = "$fingerprint" ] \
     && { [ -z "$platform" ] || [ -x "$output" ]; }; then
    if [ -z "$platform" ]; then
      BUILT_EXE=""
      step Fresh "$build_dir (unchanged since the last build)"
    else
      BUILT_EXE="$output"
      step Fresh "$output (unchanged since the last build)"
    fi
    release_build_lock
    return 0
  fi
  # Something changed. Until this build succeeds the folder holds no reusable program. What the
  # compiler made last time (assembly, interfaces, atom and shape numbering, the runtime) stays:
  # plan_incremental decides which units keep theirs. Objects are reused below when their
  # assembly comes out the same.
  rm -f "$build_dir/.fingerprint"
  (cd "$build_dir" && rm -f silica.link silica.needs_runtime silica.up_to_date \
    silica.compile.order silica.compile.inprogress silica.compile.crashed)
  # A board's FFI archives are built only with a CC for that board.
  if [ -n "$cc" ]; then
    build_ffi_archives "$build_dir" "$cc" ${cflags[@]+"${cflags[@]}"}
  fi

  (cd "$build_dir" && topo_sort .units "$entry") > "$build_dir/silica.config" || die "could not order the modules"
  (cd "$build_dir" && plan_incremental) || die "could not work out which modules changed"
  local count kept=0; count="$(grep -c . "$build_dir/silica.config")"
  [ -f "$build_dir/silica.up_to_date" ] && kept="$(grep -c . "$build_dir/silica.up_to_date")"
  step Compiling "$name ($count module$([ "$count" = 1 ] || echo s)$([ "$kept" = 0 ] || echo ", $kept up to date"))$([ "$SEL_TARGET" = "$machine" ] || echo " for $SEL_TARGET") with $(basename "$(readlink "$compiler" 2>/dev/null || echo "$compiler")")"

  # Stage 1: silica-compiler reads silica.config from cwd. For multi-unit batches it exits 75/76
  # between units so the OS reclaims memory; re-invoke until it exits 0 or really fails.
  local log="$build_dir/compile.log" ec
  : > "$log"
  while true; do
    if [ "$verbose" = 1 ]; then
      (cd "$build_dir" && "$compiler") 2>&1 | tee -a "$log" >&2; ec="${PIPESTATUS[0]}"
    elif [ -t 2 ]; then
      run_with_progress "$log" "$count" "$build_dir" "$compiler"; ec=$?
    else
      (cd "$build_dir" && "$compiler") >> "$log" 2>&1; ec=$?
    fi
    case "$ec" in
      0) mv "$build_dir/.unit_hashes.next" "$build_dir/.unit_hashes"; break ;;
      75|76) continue ;;
      *)
        if [ "$verbose" != 1 ]; then
          # Show the diagnostic, not the progress chatter before it or the machine-readable
          # metadata block after it.
          if grep -q '❌' "$log"; then
            sed -n '/❌/,$p' "$log" | sed '/^<!-- SILICA-ERROR-METADATA/,/^-->/d' >&2
          else
            cat "$log" >&2
          fi
        fi
        die "compilation failed (exit $ec); full log: $log" ;;
    esac
  done

  if [ -z "$platform" ]; then
    BUILT_EXE=""
    printf '%s\n' "$fingerprint" > "$build_dir/.fingerprint"
    step Finished "$build_dir (assembly for $SEL_TARGET; assemble, link and flash it with the board's toolchain)"
    release_build_lock
    return 0
  fi

  # Stage 2: assemble the .sams the compiler produced. .assembled records the hash of the
  # assembly each object was made from; an object whose assembly came out the same is kept.
  # The record is removed while assembling, so a failed run leaves nothing to trust.
  local manifest="$build_dir/.assembled" previous="" current
  [ -f "$manifest" ] && previous="$(cat "$manifest")"
  rm -f "$manifest"
  current="$(cd "$build_dir" && find . -type f -name '*.sams' | sed 's|^\./||' | LC_ALL=C sort \
    | tr '\n' '\0' | xargs -0 "${SHA256[@]}")"
  [ -n "$current" ] || die "the compiler produced no assembly"
  local hash sams objs=() todo=()
  while read -r hash sams; do
    [ -n "$sams" ] || continue
    objs+=("$build_dir/${sams%.sams}.o")
    if [ -f "$build_dir/${sams%.sams}.o" ] && printf '%s\n' "$previous" | grep -qxF "$hash  $sams"; then
      continue
    fi
    todo+=("$sams")
  done <<< "$current"
  # Objects of modules that are gone.
  local obj
  while IFS= read -r obj; do
    [ -f "$build_dir/${obj%.o}.sams" ] || rm -f "$build_dir/$obj"
  done < <(cd "$build_dir" && find . -type f -name '*.o' -not -path './.ffi/*' | sed 's|^\./||')

  step Assembling "$name (${#todo[@]} of ${#objs[@]} changed)"
  local jobs pids=() failed=0 pid
  jobs="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
  for sams in ${todo[@]+"${todo[@]}"}; do
    "$cc" ${asflags[@]+"${asflags[@]}"} -c -x assembler "$build_dir/$sams" -o "$build_dir/${sams%.sams}.o" &
    pids+=("$!")
    if [ "${#pids[@]}" -ge "$jobs" ]; then
      wait "${pids[0]}" || failed=1
      pids=("${pids[@]:1}")
    fi
  done
  for pid in ${pids[@]+"${pids[@]}"}; do wait "$pid" || failed=1; done
  [ "$failed" = 0 ] || die "assembling failed"
  printf '%s\n' "$current" > "$manifest"

  # Stage 3: link, plus any archives the program's FFI wrappers declared in silica.link.
  local archives=()
  if [ -f "$build_dir/silica.link" ]; then
    while IFS= read -r a; do
      [ -n "$a" ] || continue
      case "$a" in /*) archives+=("$a") ;; *) archives+=("$build_dir/$a") ;; esac
    done < <(awk -F'"' '/^archive:/ { print $2 }' "$build_dir/silica.link")
  fi

  step Linking "$name"
  mkdir -p "$(dirname "$output")"
  "$cc" "${objs[@]}" ${archives[@]+"${archives[@]}"} ${ldflags[@]+"${ldflags[@]}"} -o "$output" \
    || die "linking failed"

  BUILT_EXE="$output"
  printf '%s\n' "$fingerprint" > "$build_dir/.fingerprint"
  step Finished "$output"
  release_build_lock
}

# ---------------------------------------------------------------------------
# commands

cmd_build_or_run() {
  local mode="$1"; shift
  local target="" output="" verbose=0 rebuild=0 prog_args=() host_opt="" target_opt=""
  while [ $# -gt 0 ]; do
    case "$1" in
      -o|--output) [ $# -ge 2 ] || die "$1 needs a file name"; output="$2"; shift 2 ;;
      --target|--host)
        [ $# -ge 2 ] || die "$1 needs a platform name"
        if [ "$1" = --target ]; then target_opt="$2"; else host_opt="$2"; fi
        shift 2 ;;
      --target=*) target_opt="${1#--target=}"; shift ;;
      --host=*)   host_opt="${1#--host=}"; shift ;;
      -v|--verbose) verbose=1; shift ;;
      --rebuild) rebuild=1; shift ;;
      -h|--help) usage; exit 0 ;;
      --) shift; prog_args=("$@"); break ;;
      -*) die "unknown option: $1 (see: silica help)" ;;
      *)
        if [ -z "$target" ]; then target="$1"
        elif [ "$mode" = run ]; then prog_args+=("$1")
        else die "unexpected argument: $1"
        fi
        shift ;;
    esac
  done
  schedule_update_check
  [ -n "$target" ] || die "silica $mode needs a .silica file or a project folder"

  select_compiler "$host_opt" "$target_opt"
  if [ "$mode" = run ] && [ -z "$SEL_TARGET_PLATFORM" ]; then
    die "cannot run a $SEL_TARGET program here; use \`silica build --target $SEL_TARGET\` and flash the result with the board's toolchain"
  fi

  BUILT_EXE=""
  build_project "$target" "$output" "$verbose" "$rebuild"

  if [ "$mode" = run ]; then
    local ec machine
    step Running "$BUILT_EXE${prog_args[*]+ ${prog_args[*]}}"
    "$BUILT_EXE" ${prog_args[@]+"${prog_args[@]}"}
    ec=$?
    # A program for another platform runs only where the OS can emulate it (binfmt + qemu).
    machine="$(host_platform)"
    if [ "$ec" = 126 ] && [ "$SEL_TARGET_PLATFORM" != "$machine" ]; then
      warn "this $machine machine cannot execute a $SEL_TARGET_PLATFORM program; copy $BUILT_EXE to a $SEL_TARGET_PLATFORM machine and run it there"
    fi
    exit "$ec"
  fi
}

# `silica spec`: plain-text instructions for finding and using the specification. Aimed at
# AI agents, so it is stable, uncoloured, and names absolute paths and exact commands.
cmd_spec() {
  case "${1:-}" in
    -h|--help) echo "Usage: silica spec [--path | --minimal [<document>] | --section <number>... [--doc <document>]]"; return 0 ;;
  esac
  schedule_update_check
  case "${1:-}" in
    '') ;;
    --path) printf '%s\n' "$SILICA_SPEC_DIR"; [ -f "$SILICA_SPEC_DIR/silica-specification.md" ]; return ;;
    --minimal) shift; spec_minimal "$@"; return ;;
    --section|--sections) shift; spec_section "$@"; return ;;
    *) die "unknown option for spec: $1 (expected --path, --minimal or --section)" ;;
  esac

  local dir="$SILICA_SPEC_DIR" main_spec="$SILICA_SPEC_DIR/silica-specification.md"
  if [ ! -f "$main_spec" ]; then
    cat <<EOF
# Silica specification

Not installed. Expected at: $dir

Install it (with the latest compiler) by running:

    silica update

Then run \`silica spec\` again.
EOF
    return 1
  fi

  local release="" lines listed=""
  lines="$(wc -l < "$main_spec" | tr -d ' ')"
  [ -f "$SILICA_SPEC_VERSION_FILE" ] && release="$(cat "$SILICA_SPEC_VERSION_FILE")"

  cat <<EOF
# Silica specification

The Silica language specification is installed as a flat folder of Markdown files:

    $dir
${release:+
Release: $release. It matches the installed compiler; \`silica update\` refreshes both.
}
## What it is for

Silica is a memory-safe, functional systems language with explicit effects, actors and
region-based memory. It is new and unlikely to be in your training data, so do not guess its
syntax from other languages. Before writing, changing or reviewing Silica code, read the
relevant parts of the specification. The compiler rejects anything the specification does not
allow, including dead bindings, redundant work and missing catch-all arms.

## Where to start

- $main_spec
  The language specification and the source of truth. Use it for syntax, types, effects,
  pattern matching, actors, regions, modules and the standard library.
- $dir/silica-specification-additional.md
  Additional compiler rules: patterns the compiler rejects as errors even though they parse.

silica-specification.md is large ($lines lines). Search it instead of reading it whole.

## How to look things up

- Start with the index: every section heading with the line range it covers, small enough to
  read whole (works for any document here: \`silica spec --minimal <name>\`):

      silica spec --minimal

- Then print only the sections you need, by number, several at once. Each comes with its
  subsections (\`--doc <name>\` reads another document):

      silica spec --section 5.2.1 16.3.2

- Sections are numbered headings. A compiler error that says \`spec:sect3.6.3\` or
  \`(spec 19.3)\` refers to the heading that starts with that number:

      silica spec --section 3.6.3

- Error codes (E1009, E2008, ...) are explained in the text, often with examples:

      grep -n 'E2008' "$dir"/*.md

- Find a keyword or construct across every document:

      grep -n 'sequence proc' "$dir"/*.md

- Links between documents are bare file names in this folder (e.g. ROADMAP.md).

## All documents

EOF
  # The specification and its additional rules first, then everything else by name.
  local f title additional="$dir/silica-specification-additional.md"
  for f in "$main_spec" "$additional" "$dir"/*.md; do
    [ -f "$f" ] || continue
    if [ "$f" = "$main_spec" ] || [ "$f" = "$additional" ]; then
      case " ${listed:-} " in *" $f "*) continue ;; esac
      listed="${listed:-} $f"
    fi
    title="$(sed -n 's/^# //p' "$f" | head -n 1)"
    printf -- '- %s\n  %s\n' "$(basename "$f")" "${title:-(untitled)}"
  done

  cat <<'EOF'

The design documents beside the specification (plans, port notes, runtime designs) explain how
and why things work. The specification wins wherever they disagree.

## Checking your understanding

Compile to confirm that code is valid Silica:

    silica build <file.silica or project folder>
    silica run   <file.silica or project folder>

A failed build prints the error code and specification section to read next.
EOF
}

# `silica spec --minimal [<document>]`: a compact table of contents of one specification
# document (default silica-specification.md): every heading with the line range its section
# covers, so an AI agent can read only the sections it needs instead of the whole file.
# A section runs from its heading to the line before the next heading of the same or a higher
# level, so a chapter's range includes its subsections. Headings inside fenced code blocks
# (``` or ~~~) are code, not headings, and are skipped.
spec_minimal() {
  [ $# -le 1 ] || die "spec --minimal takes at most one document name"
  spec_resolve_doc "${1:-}" || return 1
  local doc="$SPEC_DOC" name="${SPEC_DOC##*/}" lines doc_opt=""
  [ "$name" = silica-specification.md ] || doc_opt=" --doc ${name%.md}"
  lines="$(wc -l < "$doc" | tr -d ' ')"
  cat <<EOF
# Silica specification index: $name

File: $doc ($lines lines)

Silica is new and unlikely to be in your training data: read the sections you need before
writing or changing Silica code. Do not read the whole file. Each line below is
\`<first>-<last> <heading>\`; a section's range includes its subsections. Pick the sections
relevant to the task and print just those, by number, several at once if needed:

    silica spec --section 5.2.1 16.3.2${doc_opt}

(A compiler error citing \`spec:sect5.2.1\` or \`spec 5.2.1\` works the same way.) For an
unnumbered heading, print its line range instead:

    sed -n '<first>,<last>p' "$doc"

Other documents: \`silica spec --minimal <name>\`; list them with \`silica spec\`.

## Sections

EOF
  spec_awk index "" "$doc"
}

# `silica spec --section <number>... [--doc <document>]`: print the numbered sections (each
# with its subsections, as --minimal ranges them) in the order asked. A number may be written
# as a compiler error cites it: 5.2.1, 5.2.1., §5.2.1, sect5.2.1 or spec:sect5.2.1. Each
# section is preceded by a comment naming the document and lines it came from. Exits 1 when
# any number has no section (after printing the ones found).
spec_section() {
  local nums="" docname=""
  while [ $# -gt 0 ]; do
    case "$1" in
      -d|--doc) [ $# -ge 2 ] || die "spec --section: --doc needs a document name"; docname="$2"; shift 2 ;;
      --doc=*) docname="${1#--doc=}"; shift ;;
      -*) die "unknown option for spec --section: $1 (expected --doc)" ;;
      *) nums="$nums $1"; shift ;;
    esac
  done
  [ -n "$nums" ] || die "spec --section needs at least one section number (e.g. silica spec --section 5.2.1); list them with: silica spec --minimal"
  spec_resolve_doc "$docname" || return 1
  spec_awk section "$nums" "$SPEC_DOC"
}

# Sets SPEC_DOC to the specification document named $1 (default silica-specification.md; a
# folder and the .md suffix may be left off). Otherwise prints what is wrong and returns 1.
spec_resolve_doc() {
  local name="${1:-silica-specification.md}"
  case "$name" in */*) name="$(basename "$name")" ;; esac
  case "$name" in *.md) ;; *) name="$name.md" ;; esac
  SPEC_DOC="$SILICA_SPEC_DIR/$name"
  [ -f "$SPEC_DOC" ] && return 0
  if [ ! -f "$SILICA_SPEC_DIR/silica-specification.md" ]; then
    printf 'Silica specification not installed (expected at %s). Run: silica update\n' "$SILICA_SPEC_DIR"
  else
    printf 'No document %s in %s. Documents:\n' "$name" "$SILICA_SPEC_DIR"
    ls "$SILICA_SPEC_DIR" | sed 's/^/  /'
  fi
  return 1
}

# The one pass over a Markdown document behind --minimal and --section. A section runs from
# its heading to the line before the next heading of the same or a higher level, so a
# chapter's range includes its subsections. Headings inside fenced code blocks (``` or ~~~)
# are code, not headings, and are skipped.
#   spec_awk index   ""            <doc>   one "<first>-<last> <heading>" line per heading
#   spec_awk section "<n> <n> ..." <doc>   the text of each numbered section, in that order
spec_awk() {
  awk -v mode="$1" -v want="$2" -v docname="${3##*/}" '
    # "5.2.1" from "5.2.1", "5.2.1.", "§5.2.1", "sect5.2.1" or "spec:sect5.2.1"
    function norm(x) {
      sub(/^spec:/, "", x); sub(/^sect/, "", x); sub(/^§/, "", x); sub(/\.+$/, "", x)
      return x
    }
    { line[NR] = $0 }
    /^ ? ? ?(```|~~~)/ { fence = !fence; next }
    fence { next }
    /^#+[ \t]/ {
      n++; start[n] = NR
      level[n] = match($0, /[^#]/) - 1
      text[n] = $0
      rest = substr($0, level[n] + 1); sub(/^[ \t]+/, "", rest); split(rest, w, /[ \t]/)
      num[n] = norm(w[1])
    }
    END {
      for (i = 1; i <= n; i++) {
        stop[i] = NR
        for (j = i + 1; j <= n; j++) if (level[j] <= level[i]) { stop[i] = start[j] - 1; break }
      }
      if (mode == "index") {
        for (i = 1; i <= n; i++) printf "%d-%d %s\n", start[i], stop[i], text[i]
        exit 0
      }
      k = split(want, asked, /[ \t,]+/); missing = 0; shown = 0
      for (a = 1; a <= k; a++) {
        if (asked[a] == "") continue
        target = norm(asked[a]); found = 0
        for (i = 1; i <= n; i++) {
          if (num[i] != target || target == "") continue
          found = 1
          if (shown++) print ""
          printf "<!-- %s lines %d-%d -->\n", docname, start[i], stop[i]
          for (l = start[i]; l <= stop[i]; l++) print line[l]
        }
        if (!found) {
          printf "no section %s in %s; list the sections with: silica spec --minimal\n", asked[a], docname > "/dev/stderr"
          missing = 1
        }
      }
      exit missing
    }
  ' "$3"
}

cmd_version() {
  local compiler
  echo "silica:   $SILICA_CLI_VERSION"
  if [ -n "${SILICA_COMPILER:-}" ]; then
    echo "compiler: $SILICA_COMPILER (from SILICA_COMPILER)"
  elif [ -x "$SILICA_INSTALLED_COMPILER" ]; then
    compiler="$(readlink "$SILICA_INSTALLED_COMPILER" 2>/dev/null || echo silica-compiler)"
    echo "compiler: $SILICA_BIN_DIR/$compiler"
    [ -f "$SILICA_VERSION_FILE" ] && echo "release:  $(cut -d' ' -f1 "$SILICA_VERSION_FILE")"
  else
    echo "compiler: not installed (run: silica update)"
  fi
  local rel name
  for rel in "$SILICA_BIN_DIR"/silica-compiler-*.release; do
    [ -f "$rel" ] && [ -x "${rel%.release}" ] || continue
    name="$(cut -d' ' -f2 "$rel")"
    parse_compiler_asset "$name" || continue
    printf 'cross:    %s/%s (%s on %s, %s)\n' "$SILICA_BIN_DIR" "$name" "$ASSET_TOKEN" "$ASSET_HOST" "$(cut -d' ' -f1 "$rel")"
  done
  if [ -d "$SILICA_SPEC_DIR" ]; then
    echo "spec:     $SILICA_SPEC_DIR"
  else
    echo "spec:     not installed (run: silica update)"
  fi
  if [ -n "${SILICA_STDLIB:-}" ]; then
    echo "stdlib:   $SILICA_STDLIB"
  else
    echo "stdlib:   not installed (run: silica update)"
  fi
  echo "platform: $(host_platform)"
}

# `silica sildat [--capacity BYTES] [--schema N] <in> <out>`
#
# Writes the on-medium form of a (:store) (:backing) (transport_serialization_design.md
# §6.8.3, §6.8.4, storelog.silica): 4096-byte blocks, a 16-byte header, then records of
# {length, seq, crc32c, payload}. Each non-empty line is one record whose payload is one
# :storage frame: format id 1 (:etf), a schema version, and the ETF encoding of the line
# as a byte string. The file is exactly --capacity bytes, because the carrier refuses a
# backing of any other size. python3 does the packing; the CLI has no other use for it.
#
# <in> is a file or a directory. A file is packed to <out>, or to <out>/<name>.sildat
# when <out> is a directory. A directory is packed file by file into the directory
# <out>, keeping its subfolders: a/b/app.log becomes <out>/a/b/app.sildat.
cmd_sildat() {
  local capacity="" schema="1" in="" out=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --capacity)
        [ $# -ge 2 ] || die "--capacity needs a size in bytes (a multiple of 4096)"
        capacity="$2"; shift 2 ;;
      --capacity=*) capacity="${1#--capacity=}"; shift ;;
      --schema)
        [ $# -ge 2 ] || die "--schema needs a version from 0 to 65535"
        schema="$2"; shift 2 ;;
      --schema=*) schema="${1#--schema=}"; shift ;;
      -h|--help)
        cat <<'EOF'
Usage: silica sildat [--capacity BYTES] [--schema N] <in-file> <out-file>
       silica sildat [--capacity BYTES] [--schema N] <in-file> <out-directory>
       silica sildat [--capacity BYTES] [--schema N] <in-directory> <out-directory>

Pack a text file into a Silica store backing. Each non-empty line becomes one
record: the line as a Silica string, ETF-encoded, under schema version N
(default 1). Blank lines are skipped.

When <out> is an existing directory, a file is written to it as
<out>/<name>.sildat (the input's extension replaced).

When <in> is a directory, every file under it is packed into <out-directory>
(created if missing), keeping subfolders: <in>/logs/app.log becomes
<out>/logs/app.sildat. Hidden files and folders, and files already named
*.sildat, are skipped. Two inputs that would share an output name (app.log and
app.txt) are an error, and nothing is written.

--capacity is the file size in bytes. It must be a positive multiple of 4096
and the same number as the capacity in the program's link:

    carried_on log: (:store) (:backing, "app.sildat", 1048576, :stop);

With a directory, every backing gets that capacity. Without --capacity, each
file is the smallest multiple of 4096 that holds its lines, and the size is
printed so it can be copied into that link. A line longer than 4051 bytes does
not fit in one record.

Outputs are replaced. This command needs python3.
EOF
        return 0 ;;
      -*) die "unknown option: $1 (see: silica sildat --help)" ;;
      *)
        if [ -z "$in" ]; then in="$1"
        elif [ -z "$out" ]; then out="$1"
        else die "unexpected argument: $1"
        fi
        shift ;;
    esac
  done
  [ -n "$in" ] && [ -n "$out" ] || die "silica sildat needs an input and an output (see: silica sildat --help)"
  if [ -d "$in" ]; then
    [ ! -e "$out" ] || [ -d "$out" ] || die "$in is a directory, so the output must be a directory: $out is a file"
  elif [ -f "$in" ]; then
    [ "$in" != "$out" ] || die "input and output are the same file"
    if [ ! -d "$out" ]; then
      case "$out" in
        *.sildat) ;;
        *) warn "store backings are named *.sildat by convention" ;;
      esac
    fi
  else
    die "no such file or directory: $in"
  fi
  command -v python3 >/dev/null 2>&1 || die "silica sildat needs python3"

  python3 - "$in" "$out" "$capacity" "$schema" <<'PY' || exit $?
import os
import struct
import sys
import tempfile

BLOCK = 4096
HEADER = 16
ENVELOPE = 16
# One :storage segment: frame_seq u16, index u16, format id, schema u16,
# ETF BINARY_EXT (131, 109), byte length u32, then the line.
MAX_LINE = BLOCK - HEADER - ENVELOPE - 13
ETF_FORMAT_ID = 1

in_path, out_path, capacity_s, schema_s = sys.argv[1:5]


class Fail(Exception):
    pass


def fail(msg):
    sys.stderr.write("error: %s\n" % msg)
    sys.exit(1)


def crc32c_table():
    table = []
    for n in range(256):
        c = n
        for _ in range(8):
            c = (c >> 1) ^ 0x82F63B78 if c & 1 else c >> 1
        table.append(c)
    return table


CRC_TABLE = crc32c_table()


def crc32c(data):
    c = 0xFFFFFFFF
    t = CRC_TABLE
    for b in data:
        c = t[(c ^ b) & 0xFF] ^ (c >> 8)
    return c ^ 0xFFFFFFFF


def block_header(first_seq):
    body = struct.pack(">QI", first_seq, 1)
    return body + struct.pack(">I", crc32c(body))


def envelope(seq, payload):
    head = struct.pack(">IQ", len(payload), seq)
    return head + struct.pack(">I", crc32c(head + payload)) + payload


def stored_line(line, schema):
    value = bytes([131, 109]) + struct.pack(">I", len(line)) + line
    record = bytes([ETF_FORMAT_ID]) + struct.pack(">H", schema) + value
    # wireframe :storage, one segment: index 0 with the last-segment bit set.
    return struct.pack(">HH", 0, 0x8000) + record


def sildat_name(name):
    stem, ext = os.path.splitext(name)
    return (stem or name) + ".sildat"


try:
    schema = int(schema_s)
except ValueError:
    fail("--schema needs a version from 0 to 65535")
if schema < 0 or schema > 65535:
    fail("--schema needs a version from 0 to 65535")

if capacity_s == "":
    capacity_opt = None
else:
    try:
        capacity_opt = int(capacity_s)
    except ValueError:
        fail("--capacity needs a size in bytes (a multiple of 4096)")
    if capacity_opt <= 0 or capacity_opt % BLOCK != 0:
        fail("--capacity must be a positive multiple of 4096")


def pack(src_path, dst_path):
    """Writes one backing; returns (lines, blocks, capacity). Raises Fail."""
    parent = os.path.dirname(dst_path)
    if parent and not os.path.isdir(parent):
        raise Fail("no such directory: %s" % parent)
    if os.path.realpath(src_path) == os.path.realpath(dst_path):
        raise Fail("input and output are the same file: %s" % src_path)
    capacity = capacity_opt
    tmp = None
    try:
        fd, tmp = tempfile.mkstemp(prefix=".sildat-", dir=parent or ".")
        os.close(fd)
        block, pos, seq = 0, 0, 0
        with open(src_path, "rb") as src, open(tmp, "r+b") as dst:
            for lineno, raw in enumerate(src, 1):
                line = raw.rstrip(b"\r\n")
                if not line.strip():
                    continue
                if len(line) > MAX_LINE:
                    raise Fail("%s: line %d is %d bytes; a stored line can be at most %d bytes"
                               % (src_path, lineno, len(line), MAX_LINE))
                rec = envelope(seq, stored_line(line, schema))
                if pos == 0 or pos + len(rec) > BLOCK:
                    if pos != 0:
                        block += 1
                    if capacity is not None and (block + 1) * BLOCK > capacity:
                        raise Fail("%s does not fit in %d bytes" % (src_path, capacity))
                    dst.seek(block * BLOCK)
                    dst.write(block_header(seq))
                    pos = HEADER
                dst.seek(block * BLOCK + pos)
                dst.write(rec)
                pos += len(rec)
                seq += 1
            if capacity is None:
                capacity = BLOCK if seq == 0 else (block + 1) * BLOCK
            dst.truncate(capacity)
        os.replace(tmp, dst_path)
        tmp = None
        mask = os.umask(0)
        os.umask(mask)
        os.chmod(dst_path, 0o666 & ~mask)
    except OSError as e:
        raise Fail("%s: %s" % (src_path, e.strerror or e))
    finally:
        if tmp and os.path.exists(tmp):
            os.remove(tmp)
    return seq, (0 if seq == 0 else block + 1), capacity


def report(seq, blocks, capacity, dst_path):
    line_unit = "line" if seq == 1 else "lines"
    block_unit = "block" if blocks == 1 else "blocks"
    sys.stdout.write("wrote %d %s in %d %s to %s (capacity %d)\n"
                     % (seq, line_unit, blocks, block_unit, dst_path, capacity))


# Work out every (input, output) pair before writing anything.
pairs = []
if os.path.isdir(in_path):
    out_real = os.path.realpath(out_path)
    for root, dirs, files in os.walk(in_path):
        # Skip hidden folders, and the output folder when it sits inside the input.
        dirs[:] = sorted(d for d in dirs
                         if not d.startswith(".")
                         and os.path.realpath(os.path.join(root, d)) != out_real)
        rel = os.path.relpath(root, in_path)
        for name in sorted(files):
            if name.startswith(".") or name.endswith(".sildat"):
                continue
            src = os.path.join(root, name)
            if not os.path.isfile(src):
                continue
            dst_dir = out_path if rel == "." else os.path.join(out_path, rel)
            pairs.append((src, os.path.join(dst_dir, sildat_name(name))))
    if not pairs:
        fail("no files to pack in %s" % in_path)
    seen = {}
    for src, dst in pairs:
        if dst in seen:
            fail("%s and %s would both be written to %s" % (seen[dst], src, dst))
        seen[dst] = src
    for _, dst in pairs:
        if os.path.isdir(dst):
            fail("%s is a directory" % dst)
else:
    if os.path.isdir(out_path):
        pairs.append((in_path, os.path.join(out_path, sildat_name(os.path.basename(in_path)))))
    else:
        pairs.append((in_path, out_path))

try:
    for src, dst in pairs:
        if len(pairs) > 1 or os.path.isdir(in_path):
            os.makedirs(os.path.dirname(dst), exist_ok=True)
        report(*pack(src, dst), dst_path=dst)
except Fail as e:
    fail(str(e))
except OSError as e:
    fail("%s: %s" % (e.filename or out_path, e.strerror or e))

if len(pairs) > 1:
    sys.stdout.write("packed %d files into %s\n" % (len(pairs), out_path))
PY
}

# Extensions `update --golden` may install. Anything else in a MANIFEST.txt is skipped.
SILICA_GOLDEN_EXTENSIONS="ascomp scout"

# progress_run <done> <total> <label> <command...>: runs <command> (its output goes wherever
# the caller sends it) and meanwhile redraws one progress line on the terminal:
#     Fetching [=========>               ] 3/10 /: downloading golden-linux_x86_64-shard-0
# With <total> 0 it shows just a spinner after <label>. The line is erased when the command
# exits; nothing is drawn when the script's stderr (fd 9) is not a terminal. Returns the
# command's exit status.
progress_run() {
  local ndone="$1" total="$2" label="$3"; shift 3
  if [ ! -t 9 ]; then "$@"; return; fi
  local pid ec cols width=25 frame=0 spin='|/-\' bar line i filled
  cols="$(tput cols 2>/dev/null || echo 80)"
  "$@" &
  pid=$!
  # A background job in a script ignores SIGINT, so pass Ctrl-C (and kills) on to it.
  trap 'kill "$pid" 2>/dev/null; printf "\r\033[K" >&9; exit 130' INT TERM
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$total" -gt 0 ]; then
      filled=$(( ndone * width / total ))
      bar=""; i=0
      while [ "$i" -lt "$width" ]; do
        if [ "$i" -lt "$filled" ]; then bar="$bar="
        elif [ "$i" -eq "$filled" ]; then bar="$bar>"
        else bar="$bar "; fi
        i=$((i + 1))
      done
      line="$(printf '[%s] %d/%d %s: %s' "$bar" "$ndone" "$total" "${spin:$((frame % 4)):1}" "$label")"
      line="${line:0:$((cols > 14 ? cols - 14 : 1))}"
      printf '\r\033[K%s%12s%s %s' "$c_bold$c_cyan" Fetching "$c_off" "$line" >&9
    else
      line="$(printf '%s %s' "$label" "${spin:$((frame % 4)):1}")"
      line="${line:0:$((cols > 1 ? cols - 1 : 1))}"
      printf '\r\033[K%s%s%s' "$c_dim" "$line" "$c_off" >&9
    fi
    frame=$((frame + 1))
    sleep 0.1
  done
  wait "$pid"; ec=$?
  trap - INT TERM
  printf '\r\033[K' >&9
  return "$ec"
}

# golden_scan <artifact dir> <trials dir> <tmp>: list the artifact's regular files (symlinks are
# never listed, nor is anything below one), and which folders, files and symlinks trials/ has.
golden_scan() {
  ( cd "$1" && find . -type f ) | sed 's|^\./||' > "$1.src"
  ( cd "$2" && find . -type d ) | sed 's|^\./||; s|^\.$||' > "$3/t.dirs"
  ( cd "$2" && find . -type l ) | sed 's|^\./||' > "$3/t.links"
  ( cd "$2" && find . -type f ) | sed 's|^\./||' > "$3/t.files"
}

# golden_hash <artifact dir> <trials dir>: checksum the files listed in <artifact dir>.ex in
# both places, in batches (no process per file), into <artifact dir>.hs and .hd.
golden_hash() {
  ( cd "$1" && sed 's|^|./|' "$1.ex" | tr '\n' '\0' | xargs -0 -n 500 $GOLDEN_HASH ) > "$1.hs"
  ( cd "$2" && sed 's|^|./|' "$1.ex" | tr '\n' '\0' | xargs -0 -n 500 $GOLDEN_HASH ) > "$1.hd"
}

# golden_copy <artifact dir> <trials dir>: copy the files listed in <artifact dir>.cp.
golden_copy() {
  { tar -C "$1" -cf - -T "$1.cp" | tar -C "$2" -xf -; } 2>/dev/null
}

# `silica update --golden [options]`: install golden assembly from a Trials run.
cmd_update_golden() {
  local run="" repo="" sdir="" dry=0 targets="" a
  while [ $# -gt 0 ]; do
    case "$1" in
      --run|--repo|--silica-dir|--target)
        [ $# -ge 2 ] || die "$1 needs a value (see: silica update --help)"
        a="$2"
        case "$1" in
          --run) run="$a" ;; --repo) repo="$a" ;; --silica-dir) sdir="$a" ;;
          --target) targets="$targets,$a" ;;
        esac
        shift 2 ;;
      --run=*) run="${1#--run=}"; shift ;;
      --repo=*) repo="${1#--repo=}"; shift ;;
      --silica-dir=*) sdir="${1#--silica-dir=}"; shift ;;
      --target=*) targets="$targets,${1#--target=}"; shift ;;
      --dry-run) dry=1; shift ;;
      *) die "unknown option for update --golden: $1 (see: silica update --help)" ;;
    esac
  done
  targets="${targets//,/ }"

  command -v gh >/dev/null 2>&1 || die "update --golden needs the GitHub CLI (gh): https://cli.github.com"
  gh auth status >/dev/null 2>&1 || die "gh is not authenticated; run: gh auth login"

  # Where the silica checkout is: --silica-dir, then $SILICA_DIR, then the git toplevel of cwd.
  if [ -z "$sdir" ]; then sdir="${SILICA_DIR:-}"; fi
  if [ -z "$sdir" ]; then
    sdir="$(git rev-parse --show-toplevel 2>/dev/null)" || sdir=""
    [ -n "$sdir" ] && [ -d "$sdir/trials" ] || die "cannot find the silica checkout (no trials/ folder); pass --silica-dir <path> or set SILICA_DIR"
  fi
  [ -d "$sdir/trials" ] || die "$sdir has no trials/ folder (is it a silica checkout?)"
  local trials
  trials="$(cd -P "$sdir/trials" && pwd -P)" || die "cannot enter $sdir/trials"

  # Run id (and repo) from --run; else the latest completed Trials run.
  case "$run" in
    http*://*/actions/runs/*)
      if [ -z "$repo" ]; then
        repo="${run#*://*/}"; repo="${repo%%/actions/*}"
      fi
      run="${run#*/actions/runs/}"; run="${run%%[/?#]*}" ;;
  esac
  [ -n "$repo" ] || repo="$SILICA_REPO"
  if [ -n "$run" ]; then
    case "$run" in *[!0-9]*) die "--run needs a numeric run id or an actions run URL" ;; esac
  else
    local branch
    branch="$(git -C "$sdir" rev-parse --abbrev-ref HEAD 2>/dev/null)" || branch=""
    [ "$branch" = HEAD ] && branch=""
    if [ -n "$branch" ]; then
      run="$(progress_run 0 0 "Finding the latest Trials run on $branch" \
        gh run list -R "$repo" -w trials.yml -b "$branch" -s completed -L 1 --json databaseId --jq '.[0].databaseId // empty' 2>/dev/null)" || run=""
    fi
    if [ -z "$run" ]; then
      run="$(progress_run 0 0 "Finding the latest Trials run" \
        gh run list -R "$repo" -w trials.yml -s completed -L 1 --json databaseId --jq '.[0].databaseId // empty' 2>/dev/null)" || run=""
      [ -n "$run" ] || die "no completed Trials run found in $repo"
      [ -z "$branch" ] || warn "no completed Trials run on branch '$branch'; using the latest on any branch"
    fi
  fi
  info "using $repo run $run"

  local names
  names="$(progress_run 0 0 "Listing artifacts of run $run" \
    gh api "repos/$repo/actions/runs/$run/artifacts" --paginate --jq '.artifacts[] | select(.expired | not) | .name' 2>/dev/null)" \
    || die "cannot list artifacts of run $run in $repo"

  # The golden-* artifacts wanted (per --target), so the progress bar knows the total.
  local wanted="" total=0 n tgt t keep
  while IFS= read -r n; do
    case "$n" in golden-*) ;; *) continue ;; esac
    tgt="${n#golden-}"; tgt="${tgt%-shard-*}"
    if [ -n "$targets" ]; then
      keep=0; for t in $targets; do [ "$t" = "$tgt" ] && keep=1; done
      [ "$keep" = 1 ] || continue
    fi
    wanted="$wanted$n"$'\n'; total=$((total + 1))
  done <<EOT
$names
EOT

  local results tmp
  GOLDEN_TMP="$(mktemp -d "${TMPDIR:-/tmp}/silica-golden.XXXXXX")" || die "cannot create a temporary folder"
  trap 'rm -rf "${GOLDEN_TMP:-}"' EXIT
  tmp="$GOLDEN_TMP"
  results="$tmp/results.txt"; : > "$results"
  local found=0 golden_fail=0
  GOLDEN_HASH=""
  if command -v sha256sum >/dev/null 2>&1; then GOLDEN_HASH="sha256sum"
  elif command -v shasum >/dev/null 2>&1; then GOLDEN_HASH="shasum -a 256"
  else die "update --golden needs sha256sum or shasum"; fi

  while IFS= read -r n; do
    [ -n "$n" ] || continue
    tgt="${n#golden-}"; tgt="${tgt%-shard-*}"
    local ad="$tmp/artifacts/$n" i="$found"
    found=$((found + 1))
    mkdir -p "$ad"
    if ! progress_run "$i" "$total" "downloading $n" \
        gh run download "$run" -R "$repo" -n "$n" -D "$ad" >/dev/null 2>&1; then
      warn "could not download artifact $n"; continue
    fi
    local man="$ad/MANIFEST.txt"
    if [ ! -f "$man" ] || [ -L "$man" ]; then warn "$n has no MANIFEST.txt; skipping the artifact"; continue; fi
    local mt="$tgt" first
    IFS= read -r first < "$man" || first=""
    first="${first%$'\r'}"
    case "$first" in target=*) mt="${first#target=}" ;; esac
    # Bulk checks, one pass each (see golden_scan).
    progress_run "$i" "$total" "scanning $n" golden_scan "$ad" "$trials" "$tmp"
    : > "$ad.warn"; : > "$ad.ex"; : > "$ad.nw"
    awk -v mt="$mt" -v exts="$SILICA_GOLDEN_EXTENSIONS" -v results="$results" -v warnf="$ad.warn" \
        -v exf="$ad.ex" -v nwf="$ad.nw" -v srcf="$ad.src" -v dirf="$tmp/t.dirs" \
        -v linkf="$tmp/t.links" -v filef="$tmp/t.files" '
      function load(f, set,   l) { while ((getline l < f) > 0) set[l] = 1; close(f) }
      function ok(p,   n, i, parts, e) {
        if (p == "" || substr(p, 1, 1) == "/") return 0
        if (p ~ /\\/ || p ~ /[[:cntrl:]]/) return 0
        if (index(p, "/") == 0) return 0
        n = split(p, parts, "/")
        for (i = 1; i <= n; i++) if (parts[i] == "" || parts[i] == "." || parts[i] == "..") return 0
        e = p; if (!sub(/^.*\./, "", e)) return 0
        for (i = 1; i <= nx; i++) if (xs[i] == e) return 1
        return 0
      }
      function skip(p, why) { print mt " skipped" >> results; print why ": " p >> warnf }
      BEGIN {
        nx = split(exts, xs, " ")
        load(srcf, src); load(dirf, dirs); load(linkf, links); load(filef, files)
      }
      { sub(/\r$/, "") }
      FNR == 1 && /^target=/ { next }
      $0 == "" || $0 == "MANIFEST.txt" { next }
      {
        p = $0
        if (!ok(p)) { skip(p, "skipping unsafe or unsupported path"); next }
        if (!(p in src)) { skip(p, "skipping (missing, not a regular file, or a symlink)"); next }
        d = p; sub(/\/[^\/]*$/, "", d); s = p; sub(/\/.*$/, "", s)
        if (p in links) { skip(p, "skipping (destination in trials/ is a symlink)"); next }
        if (!(s in dirs) || !(d in dirs)) {
          skip(p, "skipping (trial folder does not exist in trials/)"); next
        }
        if (p in files) print p >> exf; else print p >> nwf
      }' "$man"
    local w
    while IFS= read -r w; do warn "$n: $w"; done < "$ad.warn"
    # Compare existing goldens by checksum, in batches (no process per file).
    : > "$ad.hs"; : > "$ad.hd"
    if [ -s "$ad.ex" ]; then
      progress_run "$i" "$total" "comparing $n" golden_hash "$ad" "$trials"
    fi
    : > "$ad.cp"
    awk -v mt="$mt" -v dry="$dry" -v results="$results" -v cpf="$ad.cp" -v hs="$ad.hs" -v hd="$ad.hd" -v nwf="$ad.nw" '
      function hp(l) { return substr(l, index(l, "  ") + 2) }
      function hash(l) { return substr(l, 1, index(l, "  ") - 1) }
      function note(st, p) {
        print mt " " st >> results
        if (st != "unchanged") {
          print p >> cpf
          if (dry == 1) print "would " (st == "new" ? "add" : "update") " " p
        }
      }
      BEGIN {
        while ((getline l < hs) > 0) { p = hp(l); sub(/^\.\//, "", p); sh[p] = hash(l) }
        while ((getline l < hd) > 0) { p = hp(l); sub(/^\.\//, "", p); dh[p] = hash(l) }
        for (p in sh) note((p in dh && dh[p] == sh[p]) ? "unchanged" : "updated", p)
        while ((getline p < nwf) > 0) note("new", p)
      }'
    if [ "$dry" = 0 ] && [ -s "$ad.cp" ]; then
      if ! progress_run "$i" "$total" "installing $n" golden_copy "$ad" "$trials"; then
        warn "$n: could not write some files into $trials"; golden_fail=1
      fi
    fi
    rm -rf "$ad" "$ad".*
  done <<EOT
$wanted
EOT

  [ "$found" -gt 0 ] || die "no golden-* artifacts${targets:+ for target(s):$targets} in run $run of $repo (did the Trials run finish, and have the artifacts expired?)"

  [ "$dry" = 1 ] && echo "Dry run: nothing was written."
  echo "Golden files from run $run into $trials:"
  awk '{ t[$1]=1; c[$1" "$2]++ }
       END { for (k in t) print k }' "$results" | sort | while IFS= read -r t; do
    awk -v t="$t" -v dry="$dry" '$1==t { c[$2]++ }
      END { printf "  %-18s %d %s, %d unchanged, %d new, %d skipped\n", t, c["updated"], (dry ? "to update" : "updated"), c["unchanged"], c["new"], c["skipped"] }' "$results"
  done
  [ -s "$results" ] || echo "  (the artifacts listed no files)"
  return "$golden_fail"
}

update_help() {
  cat <<'EOF'
Usage: silica update [--host <platform>] [--target <target>]
       silica update --golden [--run <id|url>] [--target <name>]... [--repo <owner/name>]
                              [--silica-dir <path>] [--dry-run]

Without --golden: update silica-cli itself (when install.sh installed it into
~/.silica/cli; a checkout is left to git), then the installed compilers,
specification and stdlib. SILICA_SKIP_CLI_UPDATE=1 leaves the CLI as it is.

With --golden: download the golden assembly (*.ascomp, *.scout) that a GitHub
Actions "Trials" run generated (artifacts golden-<target>-shard-<n>) and install
it into <silica-dir>/trials, overwriting existing files. Needs gh, logged in.
  --run <id|url>        Run to pull from (default: latest completed trials.yml run
                        on the checkout's current branch, else on any branch)
  --target <name>       Only this target (apple_silicon_mac, linux_aarch64,
                        linux_x86_64, ESP32-S3_raw); repeat or comma-separate
  --repo <owner/name>   Default: Silica-Language-and-Compiler/silica
  --silica-dir <path>   The silica checkout (default: $SILICA_DIR, else the git
                        toplevel of the current folder if it has trials/)
  --dry-run             List what would change; write nothing
Only files listed in each artifact's MANIFEST.txt are installed, and only into
trial folders that already exist.
EOF
}

# The running script's real path, symlinks resolved.
script_path() {
  local p="${BASH_SOURCE[0]}" d
  while [ -L "$p" ]; do
    d="$(cd "$(dirname "$p")" && pwd -P)"
    p="$(readlink "$p")"
    case "$p" in /*) ;; *) p="$d/$p" ;; esac
  done
  printf '%s/%s\n' "$(cd "$(dirname "$p")" && pwd -P)" "$(basename "$p")"
}

# The latest GitHub release tag of <owner/repo>, or empty on any failure. A short timeout so a
# background check never hangs a build, run or spec.
latest_github_tag() { # latest_github_tag <owner/repo>
  local json tag auth=()
  command -v curl >/dev/null 2>&1 || return 1
  if [ -n "${GITHUB_TOKEN:-}" ]; then auth=(-H "Authorization: Bearer $GITHUB_TOKEN"); fi
  json="$(curl -fsSL --max-time 4 -H "Accept: application/vnd.github+json" \
    ${auth[@]+"${auth[@]}"} "https://api.github.com/repos/$1/releases/latest" 2>/dev/null)" || return 1
  tag="$(printf '%s\n' "$json" | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -n 1)"
  [ -n "$tag" ] || return 1
  printf '%s\n' "$tag"
}

# True when this process is the install.sh copy in $SILICA_HOME/cli, so a newer silica-cli
# release is something the user can pick up with `silica update`.
cli_is_release_install() {
  local self managed
  self="$(script_path)"
  managed="$(cd "$SILICA_HOME/cli/src" 2>/dev/null && pwd -P)/silica.sh"
  [ "$self" = "$managed" ]
}

# Look up the latest CLI and compiler releases and print a yellow notice when either is newer.
# Failures are silent: a missing network must not affect build, run or spec.
notify_updates() {
  local cli_repo="${SILICA_CLI_REPO:-Silica-Language-and-Compiler/silica-cli}"
  local cli_latest="" comp_latest="" have_comp=""

  if [ "$SILICA_CLI_VERSION" != "dev" ] && cli_is_release_install; then
    cli_latest="$(latest_github_tag "$cli_repo" || true)"
    if [ -n "$cli_latest" ] && [ "$cli_latest" != "$SILICA_CLI_VERSION" ]; then
      notice "silica-cli $cli_latest is available (you have $SILICA_CLI_VERSION). Run: silica update"
    fi
  fi

  if [ -z "${SILICA_COMPILER:-}" ] && [ -f "$SILICA_VERSION_FILE" ]; then
    have_comp="$(cut -d' ' -f1 "$SILICA_VERSION_FILE")"
    if [ -n "$have_comp" ]; then
      comp_latest="$(latest_github_tag "$SILICA_REPO" || true)"
      if [ -n "$comp_latest" ] && [ "$comp_latest" != "$have_comp" ]; then
        notice "compiler $comp_latest is available (you have $have_comp). Run: silica update"
      fi
    fi
  fi
}

# Start notify_updates in the background for `silica build`, `run` and `spec`. Skipped when
# stderr is not a terminal (tests, pipes), when SILICA_SKIP_UPDATE_CHECK=1, and when a check
# already ran recently (default 24 hours). SILICA_UPDATE_CHECK=1 forces a check;
# SILICA_UPDATE_CHECK_SYNC=1 runs it in this process (tests).
schedule_update_check() {
  [ "${SILICA_SKIP_UPDATE_CHECK:-0}" != 1 ] || return 0
  if [ "${SILICA_UPDATE_CHECK:-0}" != 1 ]; then
    [ -t 2 ] || return 0
  fi
  command -v curl >/dev/null 2>&1 || return 0

  local stamp="$SILICA_HOME/update-check" now last
  now="$(date +%s)"
  if [ "${SILICA_UPDATE_CHECK:-0}" != 1 ] && [ -f "$stamp" ]; then
    last="$(head -n 1 "$stamp" 2>/dev/null || true)"
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    [ $((now - last)) -lt "${SILICA_UPDATE_CHECK_INTERVAL:-86400}" ] && return 0
  fi
  mkdir -p "$SILICA_HOME" 2>/dev/null || return 0
  printf '%s\n' "$now" > "$stamp" 2>/dev/null || return 0

  if [ "${SILICA_UPDATE_CHECK_SYNC:-0}" = 1 ]; then
    notify_updates
    return 0
  fi
  # HUP is ignored so the lookup can finish after this command returns (spec is often instant).
  ( trap '' HUP; notify_updates ) </dev/null &
}

# `silica update` first brings the CLI itself up to the latest silica-cli release, when it was
# installed from one (into $SILICA_HOME/cli, as install.sh does). It then re-runs the update with
# the new CLI, so the rest of the update uses the new code. A CLI that runs from a checkout is
# left alone. SILICA_SKIP_CLI_UPDATE=1 skips this step. A failure is a warning: the compilers
# are still updated.
#   SILICA_CLI_REPO          repository to update from (as for install.sh)
#   SILICA_CLI_DOWNLOAD_URL  base URL holding silica-cli.tar.gz(.sha256); always installed (tests)
update_cli() { # update_cli <update args...>
  [ "${SILICA_SKIP_CLI_UPDATE:-0}" != 1 ] || return 0
  local cli_repo="${SILICA_CLI_REPO:-Silica-Language-and-Compiler/silica-cli}"
  local cli_dir="$SILICA_HOME/cli" self managed base tag json tmp want got

  self="$(script_path)"
  managed="$(cd "$cli_dir/src" 2>/dev/null && pwd -P)/silica.sh"
  if [ "$self" != "$managed" ]; then
    local root; root="$(dirname "$(dirname "$self")")"
    if [ -e "$root/.git" ]; then
      info "silica-cli runs from the checkout at $root; update it with: git -C $root pull"
    else
      info "silica-cli at $self was not installed by install.sh; not updating it"
    fi
    return 0
  fi

  command -v curl >/dev/null 2>&1 || { warn "curl is required to update silica-cli"; return 1; }
  command -v tar >/dev/null 2>&1 || { warn "tar is required to update silica-cli"; return 1; }
  if [ -n "${SILICA_CLI_DOWNLOAD_URL:-}" ]; then
    base="${SILICA_CLI_DOWNLOAD_URL%/}"; tag="$base"
  else
    if ! json="$(http_get "https://api.github.com/repos/$cli_repo/releases/latest")"; then
      warn "could not query https://github.com/$cli_repo/releases/latest; keeping silica-cli $SILICA_CLI_VERSION"
      return 1
    fi
    tag="$(printf '%s\n' "$json" | sed -n 's/^ *"tag_name": *"\([^"]*\)".*/\1/p' | head -n 1)"
    [ -n "$tag" ] || { warn "the latest release of $cli_repo has no tag name"; return 1; }
    if [ "$tag" = "$SILICA_CLI_VERSION" ]; then
      step "Up to date" "silica-cli $tag"
      return 0
    fi
    base="https://github.com/$cli_repo/releases/download/$tag"
  fi

  step Downloading "silica-cli $tag"
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/silica-cli-update.XXXXXX")"
  if ! curl -fsSL -o "$tmp/silica-cli.tar.gz" "$base/silica-cli.tar.gz" \
     || ! curl -fsSL -o "$tmp/silica-cli.tar.gz.sha256" "$base/silica-cli.tar.gz.sha256"; then
    rm -rf "$tmp"; warn "could not download silica-cli from $base"; return 1
  fi
  want="$(cut -d' ' -f1 < "$tmp/silica-cli.tar.gz.sha256")"
  got="$("${SHA256[@]}" "$tmp/silica-cli.tar.gz" | cut -d' ' -f1)"
  if [ -z "$want" ] || [ "$want" != "$got" ]; then
    rm -rf "$tmp"; warn "checksum mismatch for silica-cli.tar.gz (expected $want, got $got)"; return 1
  fi
  mkdir -p "$tmp/unpacked"
  if ! tar -C "$tmp/unpacked" -xzf "$tmp/silica-cli.tar.gz" || [ ! -f "$tmp/unpacked/silica-cli/src/silica.sh" ]; then
    rm -rf "$tmp"; warn "the silica-cli archive has no silica-cli/src/silica.sh"; return 1
  fi
  chmod +x "$tmp/unpacked/silica-cli/src/silica.sh"

  # Swap whole folders. This bash keeps reading its script through an open file, so moving the
  # old folder away does not disturb it; the new CLI takes over at the exec below.
  mv "$cli_dir" "$tmp/old" || { rm -rf "$tmp"; warn "could not replace $cli_dir"; return 1; }
  if ! mv "$tmp/unpacked/silica-cli" "$cli_dir"; then
    mv "$tmp/old" "$cli_dir"; rm -rf "$tmp"; warn "could not replace $cli_dir"; return 1
  fi
  rm -rf "$tmp"
  step Installed "silica-cli $tag in $cli_dir"
  SILICA_SKIP_CLI_UPDATE=1 exec bash "$cli_dir/src/silica.sh" update "$@"
}

# `silica update [--host <platform>] [--target <target>]`, or `silica update --golden ...`
cmd_update() {
  local host_opt="" target_opt="" arg
  local args=("$@")
  local rest=() golden=0
  for arg in "$@"; do
    if [ "$arg" = --golden ]; then golden=1; else rest+=("$arg"); fi
  done
  if [ "$golden" = 1 ]; then
    case " ${rest[*]:-} " in *" -h "*|*" --help "*) update_help; return 0 ;; esac
    cmd_update_golden ${rest[@]+"${rest[@]}"}; return $?
  fi
  while [ $# -gt 0 ]; do
    case "$1" in
      --target|--host)
        [ $# -ge 2 ] || die "$1 needs a platform name"
        if [ "$1" = --target ]; then target_opt="$2"; else host_opt="$2"; fi
        shift 2 ;;
      --target=*) target_opt="${1#--target=}"; shift ;;
      --host=*)   host_opt="${1#--host=}"; shift ;;
      -h|--help) update_help; return 0 ;;
      *) die "unknown option for update: $1 (expected --host or --target)" ;;
    esac
  done
  SEL_LINK=""
  if [ -n "$host_opt$target_opt" ]; then select_compiler "$host_opt" "$target_opt"; fi
  local ec=0
  update_cli ${args[@]+"${args[@]}"} || ec=1
  install_latest_release || ec=1
  return "$ec"
}

# ---------------------------------------------------------------------------
# silica test: build and run the test programs under a folder

# A test is a .silica file whose name ends in _test.silica (a file given on its own is a test
# too). It is built as its own unit, with the sibling files it uses, and passes when it exits
# with the status of :ok. The README says a main that returns an atom exits with that atom's
# index, and :ok is 2.
TEST_OK_STATUS=2

cmd_test() {
  local target="" verbose=0 rebuild=0 base abs list path shown exe ec out_file
  local passed=0 failed=0
  while [ $# -gt 0 ]; do
    case "$1" in
      -v|--verbose) verbose=1; shift ;;
      --rebuild) rebuild=1; shift ;;
      -h|--help) usage; exit 0 ;;
      -*) die "unknown option: $1 (see: silica help)" ;;
      *) [ -z "$target" ] || die "unexpected argument: $1"; target="$1"; shift ;;
    esac
  done
  [ -n "$target" ] || die "silica test needs a folder, or a .silica test file"
  [ -e "$target" ] || die "no such file or folder: $target"

  abs="$(abs_path "$target")"
  if [ -d "$abs" ]; then
    base="$abs"
    list="$(cd "$abs" && find . \( -name "$BUILD_DIR_NAME" -o -name .git \) -prune \
              -o -type f -name '*_test.silica' -print | LC_ALL=C sort -u | sed "s|^\./|$abs/|")"
  else
    case "$abs" in *.silica) ;; *) die "$target is not a .silica file or a folder" ;; esac
    base="$(dirname "$abs")"
    list="$abs"
  fi
  [ -n "$list" ] || die "no tests in $target (a test is a .silica file whose name ends in _test)"

  select_compiler "" ""
  out_file="$(mktemp "${TMPDIR:-/tmp}/silica-test.XXXXXX")" || die "cannot create a temporary file"
  step Testing "$target"
  # The list is read from fd 3: the builds and programs read stdin, which must not eat the list.
  while IFS= read -r -u 3 path; do
    [ -n "$path" ] || continue
    shown="${path#"$base"/}"
    BUILT_EXE=""
    if ! exe="$(build_project "$path" "" "$verbose" "$rebuild" 1>&2 && printf '%s' "$BUILT_EXE")"; then
      printf 'FAIL %s (did not build)\n' "$shown"
      failed=$((failed + 1))
      continue
    fi
    ec=0
    "$exe" </dev/null >"$out_file" 2>&1 || ec=$?
    if [ "$ec" = "$TEST_OK_STATUS" ]; then
      printf 'ok   %s\n' "$shown"
      passed=$((passed + 1))
    else
      printf 'FAIL %s (exit %s, wanted %s for :ok)\n' "$shown" "$ec" "$TEST_OK_STATUS"
      sed -n '1,40p' "$out_file" | sed 's/^/     /'
      failed=$((failed + 1))
    fi
  done 3<<< "$list"
  rm -f "$out_file"

  printf '\n%d passed, %d failed\n' "$passed" "$failed"
  [ "$failed" -eq 0 ] || exit 1
}

# ---------------------------------------------------------------------------
# silica compiler: the compiler's source checkout, and building it

SILICA_SOURCE_DIR="$SILICA_HOME/src/silica"

cmd_compiler() {
  local build=0 checkout="$SILICA_SOURCE_DIR" built
  while [ $# -gt 0 ]; do
    case "$1" in
      --build) build=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "unknown option for compiler: $1 (see: silica help)" ;;
    esac
  done
  command -v git >/dev/null 2>&1 || die "git is required to clone the compiler"

  if [ -d "$checkout/.git" ]; then
    step Updating "$checkout"
    git -C "$checkout" pull --ff-only --quiet || die "could not update $checkout (fix it, or delete it and run again)"
  elif [ -e "$checkout" ]; then
    die "$checkout exists but is not a git checkout; move it aside and run again"
  else
    mkdir -p "$(dirname "$checkout")" || die "cannot create $(dirname "$checkout")"
    step Cloning "https://github.com/$SILICA_REPO"
    git clone --quiet "https://github.com/$SILICA_REPO.git" "$checkout" || die "git clone failed: https://github.com/$SILICA_REPO.git"
  fi

  if [ "$build" = 0 ]; then
    printf '%s\n' "$checkout"
    return 0
  fi

  command -v make >/dev/null 2>&1 || die "make is required to build the compiler"
  command -v clang >/dev/null 2>&1 || command -v cc >/dev/null 2>&1 || die "a C compiler (clang or cc) is required to build the compiler"
  # The seed is the compiler this CLI already uses: the latest release, downloaded if needed.
  select_compiler "" ""
  local seed log
  seed="$(resolve_compiler)" || die "no Silica compiler to build with; run a build once, or set SILICA_COMPILER"
  log="$checkout/compiler/silica-cli-build.log"
  step Building "the compiler in $checkout/compiler (log: $log)"
  if ! make -C "$checkout/compiler" SILICA_COMPILER="$seed" >"$log" 2>&1; then
    tail -n 25 "$log" >&2
    die "compiler build failed; full log: $log"
  fi
  built="$checkout/binaries/silica-compiler"
  [ -x "$built" ] || die "the build finished but produced no $built; full log: $log"
  step Built "$built"
  info "use it with: SILICA_COMPILER=$built silica build <path>"
  printf '%s\n' "$built"
}

# ---------------------------------------------------------------------------
# silica install: a package's release zip, unpacked into ./ext/<name>/, <name> without the
# extension- prefix (extension-path installs into ./ext/path/), and listed in ./silica.bom

SILICA_OFFICIAL_OWNER="Silica-Language-and-Compiler"
INSTALL_RECORD=".silica-install"

# A folder name for a package, owner or repository: letters, digits, dot, dash and underscore.
valid_name() {
  case "$1" in ''|.|..|*[!A-Za-z0-9._-]*) return 1 ;; esac
  return 0
}

# Downloads (or copies) a zip to <file>. <source> is an http(s) or file URL, or a path to a zip.
# Returns 1, with a message, on failure.
fetch_zip() { # fetch_zip <source> <file>
  case "$1" in
    http://*|https://*|file://*)
      step Downloading "$1"
      curl -fsSL -o "$2" "$1" || { warn "download failed: $1"; return 1; }
      ;;
    *)
      [ -f "$1" ] || { warn "no such zip file: $1"; return 1; }
      cp "$1" "$2" || { warn "cannot read $1"; return 1; }
      ;;
  esac
}

# Checks a downloaded file against the checksum that its release publishes at <sha-url>, the
# output of sha256sum. Returns 1, with a message, when it differs or cannot be read.
verify_sha256() { # verify_sha256 <file> <sha-url>
  local want got
  want="$(curl -fsSL "$2")" || { warn "download failed: $2"; return 1; }
  want="$(lowercase "${want%%[[:space:]]*}")"
  got="$("${SHA256[@]}" < "$1" | cut -d' ' -f1)"
  [ -n "$want" ] && [ "$want" = "$got" ] || { warn "checksum mismatch: $2 does not match what was downloaded"; return 1; }
}

# Where every package keeps its cryptography bill of materials (CBOM).
CBOM_FILE="contract/cbom.cdx.json"

# Whether the unpacked package in <folder> holds a CycloneDX CBOM. A link does not count: it
# could name any file on this machine.
has_cbom() { # has_cbom <folder>
  [ ! -L "$1/${CBOM_FILE%/*}" ] && [ ! -L "$1/$CBOM_FILE" ] && [ -f "$1/$CBOM_FILE" ] \
    && grep -Eq '"bomFormat"[[:space:]]*:[[:space:]]*"CycloneDX"' "$1/$CBOM_FILE"
}

# Downloads (or copies) a zip and unpacks its contents into ./ext/<name>/, replacing what was
# there; <name> loses an extension- prefix. <source> is an http(s) or file URL, or a path to a
# zip file. <recorded> is how silica.bom names the source; ext/<name>/.silica-install keeps it,
# followed by the files installed, so that a build can tell whether what silica.bom asks for is
# there. Sets INSTALLED_NAME to <name> without the prefix. Stops, with nothing changed, when the
# zip holds no CBOM or does not match the checksum at <sha-url> (empty: there is none).
install_zip() { # install_zip <source> <name> <recorded> [<sha-url>]
  local src="$1" name="${2#"$SILICA_EXTENSION_PREFIX"}" recorded="$3" sha_url="${4:-}" tmp dest
  valid_name "$name" || die "cannot install into ext/$name: not a plain folder name"
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/silica-install.XXXXXX")" || die "cannot create a temporary folder"
  fetch_zip "$src" "$tmp/package.zip" || { rm -rf "$tmp"; exit 1; }
  [ -z "$sha_url" ] || verify_sha256 "$tmp/package.zip" "$sha_url" \
    || { rm -rf "$tmp"; die "refusing to install $name: cannot verify $src. Nothing was changed."; }
  mkdir -p "$tmp/unpacked"
  unzip_to "$tmp/package.zip" "$tmp/unpacked" || { rm -rf "$tmp"; die "could not unpack $src"; }
  has_cbom "$tmp/unpacked" || { rm -rf "$tmp"; die "refusing to install $name: $src has no CBOM
  Every package must list the cryptography it uses in $CBOM_FILE (CycloneDX).
  Use a release that has one, or ask its publisher for one. Nothing was changed."; }

  dest="ext/$name"
  mkdir -p ext || { rm -rf "$tmp"; die "cannot create ./ext"; }
  rm -rf "$dest"
  mv "$tmp/unpacked" "$dest" || { rm -rf "$tmp"; die "cannot write $dest"; }
  rm -rf "$tmp"
  rm -rf "${dest:?}/$INSTALL_RECORD"  # the zip may hold anything, a link by that name included
  { printf '%s\n' "$recorded"
    (cd "$dest" && find . -type f | sed 's|^\./||' | LC_ALL=C sort)
  } > "$tmp.record" && mv "$tmp.record" "$dest/$INSTALL_RECORD" || { rm -f "$tmp.record"; die "cannot write $dest/$INSTALL_RECORD"; }
  INSTALLED_NAME="$name"
  step Installed "$dest"
}

# Finds a .zip asset of a GitHub release of owner/repo: the latest release, or the one for
# <version> (tried as given, then with a v in front). The asset named <preferred> wins over any
# other zip; with <exact> set to 1, no other zip will do. Sets FOUND_TAG, FOUND_ZIP_URL, and
# FOUND_SHA_URL (the asset <zip>.sha256, or empty when the release has none).
find_release_zip() { # find_release_zip <owner> <repo> <version-or-empty> <preferred> <exact>
  local owner="$1" repo="$2" version="$3" preferred="$4" exact="$5" api json urls u t
  valid_name "$owner" && valid_name "$repo" || die "not a GitHub package name: $owner/$repo"
  api="https://api.github.com/repos/$owner/$repo/releases"

  if [ -z "$version" ]; then
    json="$(http_get "$api/latest")" \
      || die "no latest release found for $owner/$repo (check the name; a private repository needs GITHUB_TOKEN)"
  else
    json=""
    for t in "$version" "v${version#v}"; do
      json="$(http_get "$api/tags/$t" 2>/dev/null)" && break
      json=""
    done
    [ -n "$json" ] || die "no release $version of $owner/$repo"
  fi

  FOUND_TAG="$(printf '%s\n' "$json" | sed -n 's/^ *"tag_name": *"\([^"]*\)".*/\1/p' | head -n 1)"
  FOUND_ZIP_URL=""
  FOUND_SHA_URL=""
  urls="$(printf '%s\n' "$json" | sed -n 's/^ *"browser_download_url": *"\([^"]*\)".*/\1/p')"
  while IFS= read -r u; do
    case "${u##*/}" in
      "$preferred") FOUND_ZIP_URL="$u" ;;
      *.zip) if [ "$exact" != 1 ] && [ -z "$FOUND_ZIP_URL" ]; then FOUND_ZIP_URL="$u"; fi ;;
    esac
  done <<< "$urls"
  if [ -z "$FOUND_ZIP_URL" ]; then
    if [ "$exact" = 1 ]; then die "release ${FOUND_TAG:-?} of $owner/$repo has no $preferred"; fi
    die "release ${FOUND_TAG:-?} of $owner/$repo has no .zip asset"
  fi
  while IFS= read -r u; do
    [ "${u##*/}" = "${FOUND_ZIP_URL##*/}.sha256" ] && FOUND_SHA_URL="$u"
  done <<< "$urls"
  return 0
}

# Every extension's repository is named extension-<name>. A plain package name is that name, with
# the prefix optional: `example` and `extension-example` both mean extension-example.
SILICA_EXTENSION_PREFIX="extension-"
extension_name() { # extension_name <name>
  case "$1" in
    "$SILICA_EXTENSION_PREFIX"*) printf '%s\n' "$1" ;;
    *) printf '%s\n' "$SILICA_EXTENSION_PREFIX$1" ;;
  esac
}

# Installs a GitHub release's zip for owner/repo. The zip named <repo>.zip wins over any other.
# <name> (default: the repository) is the folder under ext/. <recorded> (default: worked out from
# the release) is the source as silica.bom has it; INSTALLED_SOURCE is set to it.
install_release() { # install_release <owner> <repo> <version-or-empty> [<name> <recorded>]
  local owner="$1" repo="$2"
  find_release_zip "$owner" "$repo" "$3" "$repo.zip" 0
  info "$owner/$repo ${FOUND_TAG:-}"
  if [ -n "${5:-}" ]; then
    INSTALLED_SOURCE="$5"
  else
    # An official extension is just its version; anything else also names its repository.
    INSTALLED_SOURCE="$owner/$repo@$FOUND_TAG"
    case "$owner/$repo/$FOUND_TAG" in
      */*/*[/@]*|*/*/*://*|*/*/*.zip) ;;
      "$SILICA_OFFICIAL_OWNER/$SILICA_EXTENSION_PREFIX"*) INSTALLED_SOURCE="$FOUND_TAG" ;;
    esac
  fi
  install_zip "$FOUND_ZIP_URL" "${4:-$repo}" "$INSTALLED_SOURCE" "$FOUND_SHA_URL"
}

# --- silica.bom [dependencies]: the extensions a project uses, one `name = "source"` line each
#
#   path = "v0.3.0"                  release v0.3.0 of Silica-Language-and-Compiler/extension-path
#   shapes = "someone/shapes@v1.0"   release v1.0 of that GitHub repository
#   tool = "https://x.test/tool.zip" a zip, by URL or by path (from silica.bom's folder)
#
# The name is the folder under ext/. The rest of silica.bom describes an extension for its
# release (see extension-example); a project that is no extension needs only this section.

# Prints the dependencies in <bom> as name<TAB>source lines. Returns 1, with a message, when a
# line is not one.
bom_dependencies() { # bom_dependencies <bom>
  awk -v bom="$1" '
    { sub(/\r$/, "") }
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    /^[[:space:]]*\[/ { s = $0; gsub(/^[[:space:]]*\[|\][[:space:]]*(#.*)?$/, "", s); section = s; next }
    section == "dependencies" {
      if ($0 !~ /^[[:space:]]*("[A-Za-z0-9._-]+"|[A-Za-z0-9._-]+)[[:space:]]*=[[:space:]]*"[^"]+"[[:space:]]*(#.*)?$/) {
        printf "error: %s line %d is not a dependency (wanted name = \"version\"): %s\n", bom, NR, $0 > "/dev/stderr"
        exit 1
      }
      k = $0; sub(/[[:space:]]*=.*$/, "", k); gsub(/^[[:space:]]+|"/, "", k)
      v = $0; sub(/^[^=]*=[[:space:]]*"/, "", v); sub(/".*$/, "", v)
      printf "%s\t%s\n", k, v
    }' "$1"
}

# Records a dependency in ./silica.bom: replaces its line, or adds one to [dependencies], and
# leaves the rest of the file (comments too) as it is. Creates the file when there is none.
bom_add_dependency() { # bom_add_dependency <name> <source>
  local bom=silica.bom key="$1" verb=Updated
  case "$2" in
    *[\"\\]*|*$'\n'*|*$'\t'*) warn "cannot list ext/$1 in $bom: its source holds a quote, backslash, tab or newline"; return 0 ;;
  esac
  # TOML would read a dot in a bare key as a nested table.
  case "$key" in *.*) key="\"$key\"" ;; esac
  if [ ! -e "$bom" ]; then
    verb=Created
    cat > "$bom" <<'EOF' || die "cannot write ./$bom"
# silica.bom: the extensions this project uses. Commit this file.
#
# `silica install <name>` adds a line here, and `silica build`, `silica run` and `silica test`
# install into ./ext/ whatever is listed and missing. A line is one of:
#
#   name = "v1.2.3"               that release of Silica-Language-and-Compiler/extension-<name>
#   name = "owner/repo@v1.2.3"    that release of another GitHub repository
#   name = "https://.../x.zip"    a zip file, by URL or by path

[dependencies]
EOF
  fi
  BOM_NAME="$1" BOM_LINE="$key = \"$2\"" awk '
    { line[NR] = $0 }
    /^[[:space:]]*\[/ {
      s = $0; sub(/\r$/, "", s); gsub(/^[[:space:]]*\[|\][[:space:]]*(#.*)?$/, "", s)
      inside = (s == "dependencies")
      if (inside && !last) last = NR
    }
    inside && !/^[[:space:]]*\r?$/ { last = NR }
    inside && !/^[[:space:]]*#/ && /=/ {
      k = $0; sub(/[[:space:]]*=.*$/, "", k); gsub(/^[[:space:]]+|"/, "", k); sub(/^extension-/, "", k)
      if (k == ENVIRON["BOM_NAME"]) at = NR
    }
    END {
      for (i = 1; i <= NR; i++) {
        if (i == at) {
          rest = line[i]; comment = ""
          sub(/^[^=]*=[[:space:]]*"[^"]*"/, "", rest)
          if (rest ~ /^[[:space:]]*#/) comment = rest
          print ENVIRON["BOM_LINE"] comment
        } else print line[i]
        if (!at && i == last) print ENVIRON["BOM_LINE"]
      }
      if (!at && !last) { if (NR) print ""; print "[dependencies]"; print ENVIRON["BOM_LINE"] }
    }' "$bom" > "$bom.silica-install" \
    && cat "$bom.silica-install" > "$bom" && rm -f "$bom.silica-install" \
    || die "cannot write ./$bom"
  step "$verb" "$bom ($key = \"$2\")"
}

# A dependency's source without the v that a version may or may not start with.
bare_source() { # bare_source <source>
  case "$1" in
    *://*|*.zip) printf '%s\n' "$1" ;;
    *@v[0-9]*)   printf '%s@%s\n' "${1%%@*}" "${1#*@v}" ;;
    v[0-9]*)     printf '%s\n' "${1#v}" ;;
    *)           printf '%s\n' "$1" ;;
  esac
}

# Whether ./ext/<name>/ holds what <source> names, with none of its files missing.
dependency_installed() { # dependency_installed <name> <source>
  local dest="ext/$1" want line
  [ -d "$dest" ] || return 1
  [ ! -L "$dest" ] || return 0  # a link to an extension's checkout, put there by its developer
  want="$(bare_source "$2")"
  if [ -f "$dest/$INSTALL_RECORD" ]; then
    {
      IFS= read -r line && [ "$(bare_source "$line")" = "$want" ] || return 1
      while IFS= read -r line; do
        [ -e "$dest/$line" ] || return 1
      done
    } < "$dest/$INSTALL_RECORD"
    return 0
  fi
  # Installed before there were records: the release version is in the extension's silica.bom.
  case "$want" in *://*|*.zip) return 1 ;; esac
  [ -f "$dest/silica.bom" ] && [ "$(bom_string "$dest/silica.bom" package version)" = "${want#*@}" ]
}

# Installs what ./silica.bom lists and ./ext/ lacks, or holds from another source, and then what
# those extensions list in their own silica.bom. The first one to list a name decides its
# version, so the project's silica.bom overrides an extension's. Nothing is downloaded when all
# is in place.
install_dependencies() {
  local bom deps name src repo seen=$'\n' next=0
  local boms=(silica.bom)
  while [ "$next" -lt "${#boms[@]}" ]; do
    bom="${boms[$next]}"; next=$((next + 1))
    deps="$(bom_dependencies "$bom")" || exit 1
    while IFS=$'\t' read -r -u 4 name src; do
      [ -n "$name" ] || continue
      name="${name#"$SILICA_EXTENSION_PREFIX"}"
      valid_name "$name" || die "$bom: \"$name\" cannot name an extension"
      case "$seen" in *$'\n'"$name"$'\n'*) continue ;; esac
      seen="$seen$name"$'\n'
      if ! dependency_installed "$name" "$src"; then
        info "$bom lists $name = \"$src\", which is not in ext/$name; installing it"
        case "$src" in
          *://*|*.zip)
            # A path is relative to the silica.bom that gives it.
            case "$src" in *://*|/*) repo="$src" ;; *) repo="$(dirname "$bom")/$src" ;; esac
            install_zip "$repo" "$name" "$src" ;;
          */*@?*)
            repo="${src%%@*}"
            install_release "${repo%%/*}" "${repo#*/}" "${src#*@}" "$name" "$src" ;;
          */*|*@*) die "$bom: $name = \"$src\" needs a version, as in \"owner/repo@v1.2.3\"" ;;
          *) install_release "$SILICA_OFFICIAL_OWNER" "$SILICA_EXTENSION_PREFIX$name" "$src" "$name" "$src" ;;
        esac
      fi
      if [ -f "ext/$name/silica.bom" ]; then boms+=("ext/$name/silica.bom"); fi
    done 4<<< "$deps"
  done
}

cmd_install() {
  local pkg="" version="" base
  while [ $# -gt 0 ]; do
    case "$1" in
      -v|--version) [ $# -ge 2 ] || die "$1 needs a version"; version="$2"; shift 2 ;;
      --version=*) version="${1#--version=}"; shift ;;
      -h|--help) usage; exit 0 ;;
      -*) die "unknown option: $1 (see: silica help)" ;;
      *) [ -z "$pkg" ] || die "unexpected argument: $1"; pkg="$1"; shift ;;
    esac
  done
  [ -n "$pkg" ] || die "silica install needs a package name, owner/name, or a .zip URL or path"
  command -v curl >/dev/null 2>&1 || die "curl is required to download packages"

  case "$pkg" in
    http://*|https://*|file://*|*.zip)
      [ -z "$version" ] || die "-v applies to a release of a package, not to a zip file"
      base="${pkg%%\?*}"; base="${base##*/}"; base="${base%.zip}"
      valid_name "$base" || die "cannot name the package from $pkg (its file name must be plain letters, digits, - _ .)"
      install_zip "$pkg" "$base" "$pkg"
      INSTALLED_SOURCE="$pkg"
      case "$pkg" in
        /*|../*|file://*) warn "silica.bom will name a zip on this machine ($pkg), which a clone of this project elsewhere may not find" ;;
      esac
      ;;
    */*) install_release "${pkg%%/*}" "${pkg#*/}" "$version" ;;
    *)   install_release "$SILICA_OFFICIAL_OWNER" "$(extension_name "$pkg")" "$version" ;;
  esac
  bom_add_dependency "$INSTALLED_NAME" "$INSTALLED_SOURCE"
}

# ---------------------------------------------------------------------------
# silica init --extension: a new extension project, from the extension template's release

SILICA_TEMPLATE_REPO="${SILICA_TEMPLATE_REPO:-Silica-Language-and-Compiler/extension-example}"
SILICA_TEMPLATE_ASSET="extension-template.zip"

# The value of key in [section] of a silica.bom, unquoted (a "string" value only).
bom_string() { # bom_string <file> <section> <key>
  awk -v want_section="$2" -v want_key="$3" '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    /^[[:space:]]*\[/ { s = $0; gsub(/^[[:space:]]*\[|\][[:space:]]*(#.*)?$/, "", s); section = s; next }
    section == want_section {
      k = $0; sub(/[[:space:]]*=.*$/, "", k); gsub(/^[[:space:]]+/, "", k)
      if (k != want_key) next
      v = $0; sub(/^[^=]*=[[:space:]]*/, "", v)
      if (v ~ /^"/) { sub(/^"/, "", v); sub(/".*$/, "", v) } else { sub(/[[:space:]]*#.*$/, "", v) }
      print v; exit
    }' "$1"
}

# Prints <path> as a basic regular expression that matches it literally.
bre_escape() { printf '%s' "$1" | sed 's/[][\.*^$/]/\\&/g'; }

init_help() {
  cat <<'EOF'
Usage: silica init [<folder>] [options]
       silica init --extension [<folder>] [options]

silica init creates a new Silica project in <folder> (default: the current folder). It
writes no file that is already there, so it can be run in a folder that holds other files;
it stops before writing anything when one of its files exists. The project gets:

  main.silica              the program (`silica run .`)
  calc.silica              a sample module, used by main.silica
  calc_test.silica         its test (`silica test .`)
  README.md, .gitignore
  AGENTS.md, CLAUDE.md     how AI agents should work on Silica code
  .claude/commands/silica/ Claude Code: /silica:implement, /silica:debug, /silica:test
  .agents/skills/          Codex: $silica-implement, $silica-debug, $silica-test
  .grok/skills/            Grok: /silica-implement, /silica-debug, /silica-test

The skills make agents look things up with `silica spec` instead of guessing: implement
reads the sections a change needs before writing code, debug looks up each compiler error
code and cited section, and test writes *_test.silica programs.

Options for a project:
  --name <name>          Name the project <name> instead of after the folder
  --no-skills            Leave out AGENTS.md, CLAUDE.md and the agent skills
  --no-git               Do not run `git init` in the new folder
  -h, --help             Show this message

silica init --extension instead creates an extension, as below.

Creates a new Silica extension (a library that projects add with `silica install`) in <folder>,
from the latest release of the extension template (Silica-Language-and-Compiler/extension-example).
<folder> defaults to the current folder, and must be new or empty (a .git folder is allowed). Its
name becomes the extension's name: [package].name in silica.bom, the release zip <name>.zip, and
the name in README.md and SPEC.md. Every extension's name starts with extension-, which is added
when missing: `silica init --extension sensor-filters` names it extension-sensor-filters, the
GitHub repository it is released from, and `silica install sensor-filters` installs it.

The project gets a sample module (src/example_math.silica) and its test, SPEC.md (the
specification users and AI agents read), silica.bom (the bill of materials), a default
cryptography bill of materials (contract/cbom.cdx.json, with a serial number of its own, and
contract/cryptography.md; `silica install` requires the first), an example program,
tools/package.sh, and a GitHub workflow that tests every push and releases each merge into main.

Options for an extension:
  --name <name>          Name the extension <name> instead of after the folder
  -v, --version <ver>    Use that release of the template instead of the latest
  --from <zip>           Use this template zip (an http, https or file URL, or a path) instead
  --no-git               Do not run `git init` in the new folder
  -h, --help             Show this message

Environment:
  SILICA_TEMPLATE_REPO   The template's GitHub repository (owner/name)

Examples:
  silica init
  silica init my-app --no-git
  silica init --extension my-extension
  silica init --extension . --name sensor-filters   # extension-sensor-filters
  silica init --extension my-extension -v v0.1.0
EOF
}

# Prints a new UUID in lowercase, as CycloneDX wants it. Returns 1 when the system has none to give.
new_uuid() {
  local uuid
  uuid="$(uuidgen 2>/dev/null || cat /proc/sys/kernel/random/uuid 2>/dev/null)"
  [ -n "$uuid" ] || return 1
  lowercase "$uuid"
}

cmd_init() {
  local kind="" dest="" name="" version="" from="" git=1 skills=1 tmp root entry entries old uuid f
  while [ $# -gt 0 ]; do
    case "$1" in
      --extension) kind=extension; shift ;;
      --name) [ $# -ge 2 ] || die "$1 needs a name"; name="$2"; shift 2 ;;
      --name=*) name="${1#--name=}"; shift ;;
      -v|--version) [ $# -ge 2 ] || die "$1 needs a version"; version="$2"; shift 2 ;;
      --version=*) version="${1#--version=}"; shift ;;
      --from) [ $# -ge 2 ] || die "$1 needs a zip URL or path"; from="$2"; shift 2 ;;
      --from=*) from="${1#--from=}"; shift ;;
      --no-git) git=0; shift ;;
      --no-skills) skills=0; shift ;;
      -h|--help) init_help; exit 0 ;;
      -*) die "unknown option: $1 (see: silica init --help)" ;;
      *) [ -z "$dest" ] || die "unexpected argument: $1"; dest="$1"; shift ;;
    esac
  done
  if [ "$kind" != extension ]; then
    [ -z "$from" ] && [ -z "$version" ] || die "--from and -v apply to silica init --extension"
    init_project "${dest:-.}" "$name" "$git" "$skills"
    return
  fi
  [ "$skills" = 1 ] || die "--no-skills applies to a project, not to silica init --extension"
  [ -z "$from" ] || [ -z "$version" ] || die "-v applies to a release of the template, not to --from"
  dest="${dest:-.}"

  if [ -e "$dest" ]; then
    [ -d "$dest" ] || die "$dest exists and is not a folder"
    entries="$(cd "$dest" && ls -A)"
    while IFS= read -r entry; do
      case "$entry" in ''|.git|.DS_Store) ;; *) die "$dest is not empty (found $entry); silica init --extension needs a new or empty folder" ;; esac
    done <<< "$entries"
  fi
  if [ -z "$name" ]; then
    if [ -d "$dest" ]; then name="$(basename "$(abs_path "$dest")")"; else name="$(basename "$dest")"; fi
  fi
  valid_name "$name" || die "\"$name\" cannot name an extension: use letters, digits, - _ . (or pass --name)"
  name="$(extension_name "$name")"
  command -v curl >/dev/null 2>&1 || die "curl is required to download the template"

  if [ -z "$from" ]; then
    case "$SILICA_TEMPLATE_REPO" in */*) ;; *) die "SILICA_TEMPLATE_REPO must be owner/name" ;; esac
    find_release_zip "${SILICA_TEMPLATE_REPO%%/*}" "${SILICA_TEMPLATE_REPO#*/}" "$version" "$SILICA_TEMPLATE_ASSET" 1
    info "$SILICA_TEMPLATE_REPO ${FOUND_TAG:-}"
  fi
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/silica-init.XXXXXX")" || die "cannot create a temporary folder"
  if [ -n "$from" ]; then
    fetch_zip "$from" "$tmp/template.zip" || { rm -rf "$tmp"; exit 1; }
  else
    fetch_zip "$FOUND_ZIP_URL" "$tmp/template.zip" || { rm -rf "$tmp"; exit 1; }
    if [ -n "$FOUND_SHA_URL" ]; then
      verify_sha256 "$tmp/template.zip" "$FOUND_SHA_URL" \
        || { rm -rf "$tmp"; die "cannot verify $SILICA_TEMPLATE_ASSET"; }
    fi
  fi
  mkdir -p "$tmp/unpacked"
  unzip_to "$tmp/template.zip" "$tmp/unpacked" || { rm -rf "$tmp"; die "could not unpack the template"; }

  # A zip that holds one folder (as GitHub's source archives do) is that folder's contents.
  root="$tmp/unpacked"
  entries="$(cd "$root" && ls -A)"
  if [ "$(printf '%s\n' "$entries" | sed '/^$/d' | wc -l | tr -d ' ')" = 1 ] && [ -d "$root/$entries" ]; then
    root="$root/$entries"
  fi
  [ -f "$root/silica.bom" ] || { rm -rf "$tmp"; die "the template has no silica.bom; it is not an extension template"; }

  # Rename: the template's name becomes the new one in every text file but the workflows (whose
  # check for the template repository must keep its name) and the license. The new extension
  # starts at version 0.1.0.
  old="$(bom_string "$root/silica.bom" package name)"
  if [ -n "$old" ] && [ "$old" != "$name" ]; then
    (cd "$root" && grep -rlI --exclude-dir=.git --exclude-dir=.github --exclude=LICENSE --exclude=NOTICE -F -- "$old" . 2>/dev/null) \
      | while IFS= read -r f; do
          sed "s/$(bre_escape "$old")/$name/g" "$root/$f" > "$root/$f.silica-init" && mv "$root/$f.silica-init" "$root/$f"
        done
  fi
  sed 's/^\([[:space:]]*version[[:space:]]*=[[:space:]]*\)"[^"]*"/\1"0.1.0"/' "$root/silica.bom" > "$root/silica.bom.silica-init" \
    && mv "$root/silica.bom.silica-init" "$root/silica.bom"
  # Every CBOM has a serial number of its own, so the new extension's cannot be the template's.
  if [ -f "$root/$CBOM_FILE" ] && [ ! -L "$root/$CBOM_FILE" ]; then
    if uuid="$(new_uuid)"; then
      sed "s/\(\"serialNumber\"[[:space:]]*:[[:space:]]*\)\"[^\"]*\"/\1\"urn:uuid:$uuid\"/" "$root/$CBOM_FILE" \
        > "$root/$CBOM_FILE.silica-init" && mv "$root/$CBOM_FILE.silica-init" "$root/$CBOM_FILE"
    else
      warn "cannot make a UUID here; give $CBOM_FILE a new serialNumber yourself"
    fi
  fi
  # Not every unzip keeps the executable bit.
  find "$root" -type f -name '*.sh' -exec chmod +x {} +

  mkdir -p "$dest" || { rm -rf "$tmp"; die "cannot create $dest"; }
  cp -R "$root/." "$dest/" || { rm -rf "$tmp"; die "cannot write $dest"; }
  rm -rf "$tmp"

  if [ "$git" = 1 ] && command -v git >/dev/null 2>&1 \
     && ! git -C "$dest" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git -C "$dest" init -q && info "initialized a git repository in $dest"
  fi
  step Created "extension $name in $dest"
  cat >&2 <<EOF

Next:
  cd $dest
  silica test src                  # run the sample module's tests
  tools/package.sh                 # build dist/$name.zip, as a release does

Then replace src/example_math.silica with your modules, list them in silica.bom
[modules].exports, describe them in SPEC.md, and check [package].repository in silica.bom.
List any cryptography they use in contract/cbom.cdx.json (the CBOM, which \`silica install\`
requires) and contract/cryptography.md.
Push it to a GitHub repository named $name. Each merge into main is released as
$name.zip, which \`silica install <owner>/$name\` downloads (or \`silica install
${name#"$SILICA_EXTENSION_PREFIX"}\` when the owner is Silica-Language-and-Compiler).
EOF
}

# ---------------------------------------------------------------------------
# silica init: a new project, with skills that teach AI agents to work from the specification
#
# The skills are written once (skill_body) and wrapped for each agent:
#   Claude Code  .claude/commands/silica/<skill>.md    → /silica:<skill>
#   Codex        .agents/skills/silica-<skill>/SKILL.md → $silica-<skill>
#   Grok         .grok/skills/silica-<skill>/SKILL.md   → /silica-<skill>
# Codex and Grok document no colon in a skill name, so theirs use a hyphen.

SILICA_SKILLS="implement debug test"

skill_description() { # skill_description <skill>
  case "$1" in
    implement) echo "Implement a feature or change in this Silica project, reading the Silica specification (silica spec) for every construct before writing code, then building and testing it." ;;
    debug)     echo "Fix Silica compiler errors: look up each error code (E1055, E2008, ...) and cited section (spec:sect3.6.3) with silica spec, then correct the code and rebuild until it compiles." ;;
    test)      echo "Write Silica tests: *_test.silica programs whose main returns :ok, run with silica test, covering normal cases, edge cases and failures of the code under test." ;;
  esac
}

skill_hint() { # skill_hint <skill>: what the user passes after the command
  case "$1" in
    implement) echo "<what to implement>" ;;
    debug)     echo "[file, folder or pasted error]" ;;
    test)      echo "[module or function to test]" ;;
  esac
}

# The instructions of a skill, the same for every agent.
skill_body() { # skill_body <skill>
  case "$1" in
    implement) cat <<'EOF'
# Implement a change in Silica

Silica is a new language and is unlikely to be in your training data. Do not write Silica from
memory or by analogy with Rust, Haskell, Erlang or any other language: every construct you use
must come from the specification. The compiler is strict: it rejects unused bindings, redundant
work, missing catch-all arms and effects that are not declared.

## 1. Understand the task

Restate what is to be built in one or two sentences. Read the files it touches (start with
main.silica and any module it `use`s) and the project's existing tests (*_test.silica). If the
request is ambiguous in a way that changes the design, ask before writing code.

## 2. Read the specification first

    silica spec --minimal

prints every section heading of the specification with its line range. Pick the sections the
change needs (functions, types, records, `case`, effects and `sequence proc`, modules and
`export`/`use`, actors, regions, the standard library, ...) and print just those, several at
once:

    silica spec --section 5.2.1 16.3.2

Also read the compiler's extra rules, the patterns it rejects even though they parse:

    silica spec --minimal silica-specification-additional
    silica spec --section <n> --doc silica-specification-additional

To find a construct or keyword anywhere: `grep -n '<word>' "$(silica spec --path)"/*.md`.
Run `silica spec` (no options) for the full guide to the documents.

Keep a short list of the section numbers you relied on; cite them in your summary.

## 3. Write the code

- Follow the style of the existing code and the examples in the sections you read.
- A module is a file: `calc.silica` is the module `calc`. Export what other files use with
  `export name/arity;`, import with `use calc;`, call as `calc@name(...)`.
- Effects (printing, I/O) happen only inside `sequence proc[...] ... produces ... end` blocks
  with the effects declared; keep the rest of the code pure.
- Every binding is used, or bound as `_`. A `case` over an integer or `string` ends with a
  catch-all arm.
- Prefer small functions that return a result the caller can check over code that can crash.

## 4. Build, fix, repeat

    silica build .

If it fails, follow the debug procedure: the error prints a code (E1055) and a section
(`See specification: spec:sect3`). Look both up before changing anything:

    silica spec --section 3
    grep -n 'E1055' "$(silica spec --path)"/*.md

Fix the cause the specification describes; never silence an error by deleting behaviour the
task needs. Rebuild until it compiles.

## 5. Test

Add or update *_test.silica programs for the new behaviour (see the test skill: each test's
`main` returns `:ok` when every check passes), then run:

    silica test .
    silica run .

## 6. Report

Summarise what changed (files and functions), the specification sections used, and the build
and test results. Say plainly if anything does not build or a test fails.
EOF
    ;;
    debug) cat <<'EOF'
# Debug Silica compiler errors

Fix errors from the specification, not from guesses: every Silica compiler error carries an
error code and points at the section of the specification that explains it.

## 1. Get the error

If the user pasted an error, start from it. Otherwise build the project (or the file or
folder named) and capture the output:

    silica build .            # or: silica build path/to/file.silica
    silica test .             # when a test fails to build or returns something other than :ok

A compile error looks like this:

    ❌ Compilation error:
    ParseError error at
    main.silica
     line: 2
     column: 5
    E1055

    unused variable 'x' in this scope; use it, pass it to a function, return it, or bind it as '_'
    See specification: spec:sect3

Note the file, line and column, the error code (E followed by four digits), the message and
the cited section (`spec:sect3`, `spec:sect3.6.3` or `(spec 19.3)`). The full log is at the
path printed after `full log:`; read it with `silica build -v` when the summary is not enough.

## 2. Look it up

Print the cited section (any spelling the compiler uses works):

    silica spec --section 3.6.3

Find every place the error code is explained, often with an example of the wrong and the
right code:

    grep -n 'E1055' "$(silica spec --path)"/*.md

then print the section around each hit. `silica spec --minimal` gives every section's line
range, so you can match a hit's line number to its section and run
`silica spec --section <n>`. Check the compiler's extra rules too:

    grep -n 'E1055' "$(silica spec --path)/silica-specification-additional.md"

## 3. Fix

- Read the code at the reported line and column (and the lines before it: a parse error is
  often caused just earlier).
- Change the code to what the specification prescribes. Keep the behaviour the code is meant
  to have: do not delete code, or bind a needed value as `_`, only to make an error go away.
- When an error is unclear, reduce it: copy the failing function into a scratch .silica file
  and build that alone.

## 4. Rebuild until clean

Rebuild after each fix. Errors are reported one at a time, so a fix often reveals the next
one; repeat steps 1–3 for each. Finish by running `silica test .` when the project has tests.

## 5. Report

For each error: the code, the location, the specification section that explains it, and the
fix. Then the final build and test result.
EOF
    ;;
    test) cat <<'EOF'
# Write Silica tests

A Silica test is a program: a file whose name ends in `_test.silica`, with its own
`fn main() -> atom`. The test passes when `main` returns `:ok` (exit status 2). `silica test`
builds and runs every *_test.silica file under a folder; ordinary builds leave them out.

    silica test .                     # every test in the project
    silica test calc_test.silica      # one test

## 1. Know what to test

Read the module or function the user named (or the whole project when none is named): its
exported functions (`export name/arity;`), their types and their comments. Check how the
existing *_test.silica files are written and follow them. Look up anything you are unsure of
before writing it:

    silica spec --minimal
    silica spec --section <n>

## 2. Write the test

Put the test next to the module it tests, named after it: `calc.silica` → `calc_test.silica`.
Use this shape, which reports every failing check by name:

    use calc;

    fn check(name: string, ok: boolean) -> boolean {
        case ok of {
            true -> true;
            false -> {
                sequence proc[device_io]
                    _: atom <- print("FAIL ");
                    _: atom <- println(name)
                produces
                    pure false
                end
            }
        }
    }

    fn main() -> atom {
        a1: boolean <- check("add", calc@add(2, 3) == 5);
        a2: boolean <- check("add negative", calc@add(0 - 2, 2) == 0);
        case a1 and a2 of {
            true -> :ok;
            false -> :fail
        }
    }

Every check is bound and combined in the final `case`, so none is skipped (the compiler
rejects unused bindings). For a function that returns a tuple or record, write a small helper
that destructures it and returns a boolean, as `check` does.

## 3. Cover

- Normal inputs, with expected values worked out by hand (not by calling the code under test).
- Edges: zero, negative numbers, the ends of a range, empty strings and lists, the largest
  and smallest values of the type.
- Failure paths: inputs the function refuses, and the value it returns for them.
- One behaviour per check, with a name that says what broke.

## 4. Run

    silica test .

A test that does not build is a failure: fix it with the debug procedure (look up the error
code and cited section with `silica spec --section`). If a test fails because the code under
test is wrong, report it; do not change the expected value to match the bug.

## 5. Report

List the tests added, what each covers, and the `silica test` summary (passed / failed).
EOF
    ;;
  esac
}

# The project's files. @NAME@ becomes the project's name.
project_file() { # project_file <path>
  case "$1" in
    main.silica) cat <<'EOF'
// @NAME@: the program. `silica run .` builds and runs it.
//
// Printing is a device_io effect, so it happens inside a `sequence proc[device_io]` block.
// main returns :ok, whose atom index (2) becomes the process exit status.

use calc;

fn main() -> atom {
    sequence proc[device_io]
        _: atom <- println("Hello from @NAME@!");
        _: atom <- print("2 + 3 = ");
        _: atom <- print_int64(calc@add(2, 3));
        _: atom <- println("");
        _: atom <- print("clamp(250, 0, 100) = ");
        _: atom <- print_int64(calc@clamp(250, 0, 100));
        _: atom <- println("")
    produces
        pure :ok
    end
}
EOF
    ;;
    calc.silica) cat <<'EOF'
// calc: a small module of pure integer functions. A file is a module: other files `use calc;`
// and call what it exports as calc@add(...). Replace it with your own modules.

export add/2;
export clamp/3;

// a + b.
fn add(a: int64, b: int64) -> int64 {
    a + b
}

// x, limited to the range lo..hi (both ends included). When lo > hi the result is lo.
fn clamp(x: int64, lo: int64, hi: int64) -> int64 {
    case x < lo of {
        true -> lo;
        false -> case x > hi of {
            true -> case hi < lo of {
                true -> lo;
                false -> hi
            };
            false -> x
        }
    }
}
EOF
    ;;
    calc_test.silica) cat <<'EOF'
// Tests for calc. `silica test .` builds and runs every *_test.silica file in the project; a
// test passes when its main returns :ok.

use calc;

fn check(name: string, ok: boolean) -> boolean {
    case ok of {
        true -> true;
        false -> {
            sequence proc[device_io]
                _: atom <- print("FAIL ");
                _: atom <- println(name)
            produces
                pure false
            end
        }
    }
}

fn main() -> atom {
    a1: boolean <- check("add", calc@add(2, 3) == 5);
    a2: boolean <- check("add negative", calc@add(0 - 2, 2) == 0);
    c1: boolean <- check("clamp below", calc@clamp(0 - 5, 0, 10) == 0);
    c2: boolean <- check("clamp above", calc@clamp(15, 0, 10) == 10);
    c3: boolean <- check("clamp inside", calc@clamp(7, 0, 10) == 7);
    c4: boolean <- check("clamp empty range", calc@clamp(5, 10, 0) == 10);
    case a1 and a2 and c1 and c2 and c3 and c4 of {
        true -> :ok;
        false -> :fail
    }
}
EOF
    ;;
    README.md) cat <<'EOF'
# @NAME@

A [Silica](https://github.com/Silica-Language-and-Compiler/silica) project.

    silica run .      # build and run main.silica
    silica test .     # build and run every *_test.silica program
    silica build .    # build only (output in .silica-build/)

`silica install <name>` adds an extension and lists it in `silica.bom`. Commit that file: a build
installs what it lists, so a fresh clone needs no other setup.

The language specification is installed with the compiler: `silica spec` explains how to
read it, `silica spec --minimal` lists its sections, and `silica spec --section <n>` prints one.
EOF
    ;;
    .gitignore) cat <<'EOF'
# Build output of `silica build`, `silica run` and `silica test`
.silica-build/
# Installed extensions: builds install the ones silica.bom lists
ext/
.DS_Store
EOF
    ;;
    AGENTS.md) cat <<'EOF'
# @NAME@: notes for AI agents

This is a project in Silica, a memory-safe functional systems language with explicit effects,
actors and region-based memory. Silica is new and unlikely to be in your training data: do not
guess its syntax. Before writing, changing or reviewing Silica code, read the relevant parts of
the specification with the `silica` command:

    silica spec                      # how the specification is organised
    silica spec --minimal            # every section heading with its line range
    silica spec --section 5.2.1      # print one section (several numbers at once work)

Build and test:

    silica build .
    silica run .
    silica test .                    # every *_test.silica; a test passes when main returns :ok

Compiler errors print a code (E1055) and a section (`See specification: spec:sect3`): look up
both (`silica spec --section 3`, `grep -n E1055 "$(silica spec --path)"/*.md`) before fixing.

Skills in this project (Claude Code `/silica:<name>`, Codex `$silica-<name>`, Grok
`/silica-<name>`):

- implement: implement a change, reading the specification first, then build and test
- debug: look up compiler errors in the specification and fix them
- test: write *_test.silica tests

Layout: main.silica is the program; every other .silica file is a module (`calc.silica` is
`calc`, used with `use calc;` and `calc@add(...)`); *_test.silica files are tests. Extensions are
listed in silica.bom (`silica install <name>` adds one) and installed into ext/, which is not
committed and not to be edited.
EOF
    ;;
    CLAUDE.md) cat <<'EOF'
@AGENTS.md
EOF
    ;;
  esac
}

# Writes one agent's copy of a skill to <path>.
write_skill() { # write_skill claude|codex|grok <skill> <path>
  local agent="$1" skill="$2" path="$3"
  mkdir -p "$(dirname "$path")" || return 1
  {
    printf -- '---\n'
    case "$agent" in
      claude)
        printf 'description: "%s"\n' "$(skill_description "$skill")"
        printf 'argument-hint: "%s"\n' "$(skill_hint "$skill")" ;;
      codex|grok)
        printf 'name: silica-%s\n' "$skill"
        printf 'description: "%s"\n' "$(skill_description "$skill")" ;;
    esac
    printf -- '---\n\n'
    skill_body "$skill"
    # Claude Code substitutes what the user typed after the command; the others pass it along
    # as part of the conversation.
    if [ "$agent" = claude ]; then printf '\n## The request\n\n$ARGUMENTS\n'; fi
  } > "$path"
}

init_project() { # init_project <folder> <name-or-empty> <git 0|1> <skills 0|1>
  local dest="$1" name="$2" git="$3" skills="$4" files f skill clash=""
  if [ -e "$dest" ] && [ ! -d "$dest" ]; then die "$dest exists and is not a folder"; fi
  if [ -z "$name" ]; then
    if [ -d "$dest" ]; then name="$(basename "$(abs_path "$dest")")"; else name="$(basename "$dest")"; fi
  fi
  valid_name "$name" || die "\"$name\" cannot name a project: use letters, digits, - _ . (or pass --name)"

  files="main.silica calc.silica calc_test.silica README.md .gitignore"
  if [ "$skills" = 1 ]; then
    files="$files AGENTS.md CLAUDE.md"
    for skill in $SILICA_SKILLS; do
      files="$files .claude/commands/silica/$skill.md .agents/skills/silica-$skill/SKILL.md .grok/skills/silica-$skill/SKILL.md"
    done
  fi
  # Nothing is overwritten: stop before writing anything when one of the files exists.
  for f in $files; do
    [ -e "$dest/$f" ] && clash="$clash
  $f"
  done
  [ -z "$clash" ] || die "$dest already has files that silica init would write:$clash"

  mkdir -p "$dest" || die "cannot create $dest"
  for f in $files; do
    case "$f" in
      .claude/commands/silica/*)   skill="${f##*/}"; write_skill claude "${skill%.md}" "$dest/$f" ;;
      .agents/skills/*)            skill="${f#.agents/skills/silica-}"; write_skill codex "${skill%%/*}" "$dest/$f" ;;
      .grok/skills/*)              skill="${f#.grok/skills/silica-}"; write_skill grok "${skill%%/*}" "$dest/$f" ;;
      *) project_file "$f" | sed "s/@NAME@/$name/g" > "$dest/$f" ;;
    esac || die "cannot write $dest/$f"
  done

  if [ "$git" = 1 ] && command -v git >/dev/null 2>&1 \
     && ! git -C "$dest" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git -C "$dest" init -q && info "initialized a git repository in $dest"
  fi
  step Created "project $name in $dest"
  {
    printf '\nNext:\n'
    [ "$dest" = . ] || printf '  cd %s\n' "$dest"
    printf '  silica run .                     # build and run main.silica\n'
    printf '  silica test .                    # run calc_test.silica\n'
    if [ "$skills" = 1 ]; then
      cat <<'EOF'

AI agent skills (each reads the specification with `silica spec` instead of guessing):
  Claude Code  /silica:implement  /silica:debug  /silica:test
  Codex        $silica-implement  $silica-debug  $silica-test
  Grok         /silica-implement  /silica-debug  /silica-test
EOF
    fi
  } >&2
}

main() {
  [ $# -gt 0 ] || { usage; exit 1; }
  SILICA_ARGS=("$@")  # for "Did you mean" suggestions
  local cmd="$1"; shift
  case "$cmd" in
    build|run)           cmd_build_or_run "$cmd" "$@" ;;
    sildat)              cmd_sildat "$@" ;;
    test)                cmd_test "$@" ;;
    compiler)            cmd_compiler "$@" ;;
    install)             cmd_install "$@" ;;
    init)                cmd_init "$@" ;;
    update)              cmd_update "$@" ;;
    spec)                cmd_spec "$@" ;;
    version|--version)   cmd_version ;;
    help|-h|--help)      usage ;;
    *) printf 'unknown command: %s\n\n' "$cmd" >&2; usage >&2; exit 1 ;;
  esac
}

main "$@"
