#!/usr/bin/env bash
# Collects the license texts of everything that ends up in the apps from client/, ffi/ and
# wasm/, for the page about the app. Fails if a text is missing.
# Usage: licenses.sh ios|android|web [output file]
#
# Result: [{"license": "MIT", "packages": ["name 1.0.0", …], "text": "…"}, …]
set -euo pipefail
cd "$(dirname "$0")/.."

case "${1:-}" in
ios) package=photo-ffi targets="aarch64-apple-ios" out=ios/Generated/licenses.json ;;
android)
    package=photo-ffi targets="aarch64-linux-android x86_64-linux-android"
    out=android/core-bindings/generated/licenses.json
    ;;
web) package=photo-wasm targets="wasm32-unknown-unknown" out=web/src/wasm/licenses.json ;;
*)
    echo "Usage: $0 ios|android|web [output file]" >&2
    exit 2
    ;;
esac
out="${2:-$out}"
mkdir -p "$(dirname "$out")"

{
    for target in $targets; do
        cargo tree -p "$package" --target "$target" -e normal,no-proc-macro \
            --prefix none --locked --format '{p}|{l}'
        # Packages with C code that is compiled in during the build.
        cargo tree -p "$package" --target "$target" -e normal,build \
            --prefix none --locked --format '{p}|{l}' |
            awk '/^(sqlcipher|openssl)-src /'
    done
} | RUST_DOC="$(rustc --print sysroot)/share/doc/rust" python3 -c '
import collections, html, json, os, pathlib, re, subprocess, sys

metadata = json.loads(subprocess.check_output(
    ["cargo", "metadata", "--format-version", "1", "--locked"]))
folders = {(p["name"], p["version"]): pathlib.Path(p["manifest_path"]).parent
           for p in metadata["packages"]}
own = {p["name"] for p in metadata["packages"] if p["source"] is None}
name_of_text = re.compile(r"(un)?licen[sc]e|copying|copyright|notice", re.I)
source_code = {".rs", ".c", ".h", ".py", ".pl", ".html", ".toml", ".pm"}

found = collections.defaultdict(set)
packages = set()
for line in sys.stdin:
    package, license = line.strip().removesuffix(" (*)").split("|")
    name, version = package.split(" ")[:2]
    license = license.removesuffix(" (*)")
    if name not in own:
        packages.add((name, version.removeprefix("v"), license))
if not packages:
    sys.exit("no packages found")

for name, version, license in sorted(packages):
    folder = folders[name, version]
    texts = [path for path in sorted(folder.rglob("*"))
             if path.is_file() and name_of_text.match(path.name)
             and path.suffix not in source_code
             and not {"test", "tests", "fuzz", "external"} & set(path.relative_to(folder).parts)]
    if not texts:
        # Of several licenses to choose from, one is enough.
        choices = re.split(r" OR |/", license)
        texts = [path for choice in choices
                 if (path := pathlib.Path("scripts/license-texts", choice + ".txt")).is_file()]
        if not texts:
            sys.exit(f"no license text for {name} {version} ({license})")
    for path in texts:
        text = path.read_text("utf-8", "replace").replace("\r\n", "\n").strip()
        found[license, text].add(f"{name} {version}")

page = pathlib.Path(os.environ["RUST_DOC"], "COPYRIGHT-library.html").read_text("utf-8")
page = re.sub(r"<(head|style|script)\b.*?</\1>", "", page, flags=re.S)
text = re.sub(r"\n\s*\n+", "\n\n", html.unescape(re.sub(r"<[^>]+>", "", page))).strip()
found["MIT OR Apache-2.0", text].add("Rust standard library")

result = [{"license": license, "packages": sorted(names), "text": text}
          for (license, text), names in found.items()]
result.sort(key=lambda entry: entry["packages"])
pathlib.Path(sys.argv[1]).write_text(json.dumps(result, ensure_ascii=False, indent=1) + "\n")
print(f"{sys.argv[1]}: {len(packages) + 1} packages, {len(result)} texts")
' "$out"
