#!/usr/bin/env bash
# Osmium local pre-push checks (Linux, no iOS SDK needed).
#
# Catches, before CI does:
#   1. Swift syntax errors            (swiftc -parse on every .swift file)
#   2. Localization drift             (en vs zh-Hans key parity, duplicate
#                                      keys, format-specifier mismatch)
#   3. Dead accessibility identifiers (UITests reference an identifier that
#                                      no app code defines any more)
#   4. Style drift                    (swift-format lint / SwiftLint,
#                                      advisory only: reported, never fatal;
#                                      counts use each tool's default config
#                                      until the repo adopts its own)
#
# What this cannot catch: type errors, Swift 6 concurrency errors, and
# anything needing the iOS SDK or simulator. CI remains the first real
# compile; this just stops the cheap failures from burning a CI round.
#
# Toolchain location (override via environment):
#   SWIFTLY_HOME_DIR / SWIFTLY_BIN_DIR   default ~/workspace/tools/swiftly
#   SWIFTLINT                            default ~/workspace/tools/swiftlint/swiftlint-static
#   TMPDIR                               default ~/workspace/tools/swift-tmp
#                                        (swiftly needs >512 MiB of temp
#                                        space; a small tmpfs /tmp makes
#                                        toolchain installs fail silently)
#
# Usage: scripts/prepush-check.sh [--strict-style]
# Exit:  0 = all fatal checks passed, 1 = a fatal check failed.

set -u

STRICT_STYLE=0
[ "${1:-}" = "--strict-style" ] && STRICT_STYLE=1

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1

export SWIFTLY_HOME_DIR="${SWIFTLY_HOME_DIR:-$HOME/workspace/tools/swiftly}"
export SWIFTLY_BIN_DIR="${SWIFTLY_BIN_DIR:-$SWIFTLY_HOME_DIR/bin}"
export TMPDIR="${TMPDIR:-$HOME/workspace/tools/swift-tmp}"
mkdir -p "$TMPDIR" 2>/dev/null

# Prefer the toolchain's real binaries over the swiftly shims: the shims
# resolve toolchains relative to the passwd home directory, which is not
# where a relocated/persistent swiftly home lives.
TOOLCHAIN_BIN=""
for d in "$SWIFTLY_HOME_DIR"/toolchains/*/usr/bin; do
    [ -x "$d/swiftc" ] && TOOLCHAIN_BIN="$d"
done

SWIFTC=""
if [ -n "$TOOLCHAIN_BIN" ]; then
    SWIFTC="$TOOLCHAIN_BIN/swiftc"
elif [ -x "$SWIFTLY_BIN_DIR/swiftc" ]; then
    SWIFTC="$SWIFTLY_BIN_DIR/swiftc"
elif command -v swiftc >/dev/null 2>&1; then
    SWIFTC="$(command -v swiftc)"
fi

SWIFT_FORMAT=""
if [ -n "$TOOLCHAIN_BIN" ] && [ -x "$TOOLCHAIN_BIN/swift-format" ]; then
    SWIFT_FORMAT="$TOOLCHAIN_BIN/swift-format"
elif [ -x "$SWIFTLY_BIN_DIR/swift-format" ]; then
    SWIFT_FORMAT="$SWIFTLY_BIN_DIR/swift-format"
elif command -v swift-format >/dev/null 2>&1; then
    SWIFT_FORMAT="$(command -v swift-format)"
fi

SWIFTLINT="${SWIFTLINT:-$HOME/workspace/tools/swiftlint/swiftlint-static}"
[ -x "$SWIFTLINT" ] || SWIFTLINT="$(command -v swiftlint || true)"

FAIL=0
say() { printf '%s\n' "$*"; }

# ---------------------------------------------------------------- 1. parse
say "== 1. swiftc -parse (syntax) =="
if [ -z "$SWIFTC" ]; then
    say "FAIL: no swiftc found (install: swiftly install latest, TMPDIR on a big disk)"
    FAIL=1
else
    say "swiftc: $("$SWIFTC" --version 2>/dev/null | head -1)"
    PARSE_LOG="$(mktemp "$TMPDIR/prepush-parse.XXXXXX")" || {
        say "FAIL: mktemp failed"
        FAIL=1
        PARSE_LOG=""
    }
    # -parse only: no type checking, no SDK needed. Parallel, collect failures.
    if [ -n "$PARSE_LOG" ]; then
        find . -name '*.swift' -not -path './.git/*' -print0 |
            xargs -0 -P 4 -I{} sh -c '"$1" -parse "$2" 2>&1 | sed "s|^|[$2] |"' _ "$SWIFTC" {} \
            >"$PARSE_LOG" 2>&1 || FAIL=1
    fi
    FILE_COUNT="$(find . -name '*.swift' -not -path './.git/*' | wc -l)"
    if [ -n "$PARSE_LOG" ] && [ -s "$PARSE_LOG" ]; then
        say "FAIL: parse errors in $FILE_COUNT files:"
        head -50 "$PARSE_LOG"
        FAIL=1
    elif [ -n "$PARSE_LOG" ]; then
        say "OK: $FILE_COUNT Swift files parse clean"
    fi
    rm -f "$PARSE_LOG"
fi

# ------------------------------------------------------- 2 + 3. python checks
say "== 2. localization parity (en vs zh-Hans) =="
say "== 3. UITest accessibility identifiers exist in app code =="
python3 - <<'PYEOF'
import glob
import re
import sys

fail = False

# --- localization -----------------------------------------------------------
def load_strings(path):
    entries = {}
    dupes = []
    for line in open(path, encoding="utf-8"):
        m = re.match(r'^"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)";', line)
        if m:
            key, value = m.groups()
            if key in entries:
                dupes.append(key)
            entries[key] = value
    return entries, dupes

en, en_dupes = load_strings("Resources/en.lproj/Localizable.strings")
zh, zh_dupes = load_strings("Resources/zh-Hans.lproj/Localizable.strings")
print(f"en keys: {len(en)}, zh-Hans keys: {len(zh)}")
for label, dupes in (("en", en_dupes), ("zh-Hans", zh_dupes)):
    if dupes:
        fail = True
        print(f"FAIL: duplicate keys in {label}: {sorted(set(dupes))[:10]}")
only_en = sorted(set(en) - set(zh))
only_zh = sorted(set(zh) - set(en))
if only_en:
    fail = True
    print(f"FAIL: {len(only_en)} keys missing in zh-Hans: {only_en[:10]}")
if only_zh:
    fail = True
    print(f"FAIL: {len(only_zh)} keys missing in en: {only_zh[:10]}")

def specifiers(value):
    # %@, %d, %lld, %1$@ ... but not literal %%
    return re.findall(r"%(?:\d+\$)?[-+ #0]*\d*(?:\.\d+)?(?:ll|l|h|hh)?[@dDuUxXoOfeEgGcCsSpaA]", value.replace("%%", ""))

mismatch = [k for k in set(en) & set(zh) if specifiers(en[k]) != specifiers(zh[k])]
if mismatch:
    fail = True
    print(f"FAIL: format-specifier mismatch on {len(mismatch)} keys: {sorted(mismatch)[:10]}")
    for k in sorted(mismatch)[:5]:
        print(f"  {k}: en={specifiers(en[k])} zh={specifiers(zh[k])}")
if not (only_en or only_zh or mismatch or en_dupes or zh_dupes):
    print("OK: localization parity, no duplicates, specifiers match")

# Every shipped language pack must match en exactly too.
for path in sorted(glob.glob("Resources/*.lproj/Localizable.strings")):
    if path in ("Resources/en.lproj/Localizable.strings",
                "Resources/zh-Hans.lproj/Localizable.strings"):
        continue
    pack, pack_dupes = load_strings(path)
    missing = sorted(set(en) - set(pack))
    extra = sorted(set(pack) - set(en))
    pack_mismatch = [k for k in set(en) & set(pack)
                     if specifiers(en[k]) != specifiers(pack[k])]
    print(f"{path}: {len(pack)} keys")
    if pack_dupes or missing or extra or pack_mismatch:
        fail = True
        print(f"FAIL: {path} dupes={pack_dupes[:5]} "
              f"missing={missing[:5]} extra={extra[:5]} "
              f"specifier mismatch={pack_mismatch[:5]}")

# --- accessibility identifiers ---------------------------------------------
# Positive references must resolve to app code. An identifier that only ever
# appears inside XCTAssertFalse(...) is a deliberate "must be absent" check
# and is allowed to not exist. Bundle IDs (com.apple.*) are not identifiers.
positive, negative_only = set(), set()
for path in glob.glob("UITests/*.swift"):
    for line in open(path, encoding="utf-8"):
        ids = re.findall(r'\["([A-Za-z][\w.-]*\.[A-Za-z][\w.-]*)"\]', line)
        ids = [i for i in ids if not i.startswith("com.apple.")]
        if "XCTAssertFalse" in line:
            negative_only.update(ids)
        else:
            positive.update(ids)
negative_only -= positive

app_code = ""
for top in ("App", "DesignSystem", "Domain", "Features",
            "Infrastructure", "UseCases", "Native"):
    for path in glob.glob(f"{top}/**/*.swift", recursive=True):
        app_code += open(path, encoding="utf-8", errors="ignore").read()

# Dynamic identifiers: accessibilityIdentifier("files.row.\(id)") defines the
# whole "files.row." prefix family.
dynamic_prefixes = re.findall(r'accessibilityIdentifier\("([^"]*?)\\\(', app_code)

missing = []
for ident in sorted(positive):
    if f'"{ident}"' in app_code:
        continue
    if any(ident.startswith(p) for p in dynamic_prefixes):
        continue
    missing.append(ident)

print(f"UITest identifiers: {len(positive)} positive, "
      f"{len(negative_only)} negative-only (allowed absent: "
      f"{', '.join(sorted(negative_only)) or 'none'})")
if missing:
    fail = True
    print(f"FAIL: {len(missing)} identifiers referenced by UITests but "
          f"defined nowhere in app code:")
    for ident in missing:
        print(f"  {ident}")
else:
    print("OK: every UITest identifier is defined in app code")

sys.exit(1 if fail else 0)
PYEOF
[ $? -ne 0 ] && FAIL=1

# ---------------------------------------------------------------- 4. style
say "== 4. style (advisory) =="
STYLE_FAIL=0
if [ -n "$SWIFT_FORMAT" ]; then
    FMT_OUT="$("$SWIFT_FORMAT" lint --recursive \
        App DesignSystem Domain Features Infrastructure UseCases Tests UITests \
        2>&1)"
    FMT_COUNT="$(printf '%s\n' "$FMT_OUT" | grep -c ': warning:' || true)"
    say "swift-format lint: $FMT_COUNT warnings (first 5:)"
    printf '%s\n' "$FMT_OUT" | head -5
    [ "$FMT_COUNT" -gt 0 ] && STYLE_FAIL=1
else
    say "SKIP: no swift-format found"
fi
if [ -n "$SWIFTLINT" ]; then
    LINT_OUT="$("$SWIFTLINT" lint --quiet \
        App DesignSystem Domain Features Infrastructure UseCases Tests UITests \
        2>&1)"
    LINT_COUNT="$(printf '%s\n' "$LINT_OUT" | grep -cE ': (warning|error):' || true)"
    say "SwiftLint: $LINT_COUNT violations (first 5:)"
    printf '%s\n' "$LINT_OUT" | head -5
    [ "$LINT_COUNT" -gt 0 ] && STYLE_FAIL=1
else
    say "SKIP: no SwiftLint found"
fi
if [ "$STRICT_STYLE" -eq 1 ] && [ "$STYLE_FAIL" -eq 1 ]; then
    say "FAIL: style violations under --strict-style"
    FAIL=1
fi

say "=================================================="
if [ "$FAIL" -eq 0 ]; then
    say "PREPUSH OK (fatal checks passed; style is advisory unless --strict-style)"
else
    say "PREPUSH FAILED"
fi
exit "$FAIL"
