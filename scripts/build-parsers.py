#!/usr/bin/env python3
"""Build the prebuilt parsers, from any of the three hosts for all of them.

  build-parsers.py OUT [PLATFORM...]            build, fail if a hash differs from parsers.json
  build-parsers.py --update OUT [PLATFORM...]   build, write the hashes to parsers.json

New grammar: change "revision", set "release" to the tag you are about to push, run --update. Then, on
a Mac, as CI has none:  nvim --clean -l scripts/build-parsers.test.lua OUT macos-arm64
"""
import hashlib, json, os, pathlib, platform, subprocess, sys

LOCK = pathlib.Path(__file__).resolve().parent.parent / "lua/nvim-treesitter-locals/parsers.json"
CACHE = pathlib.Path(os.environ.get("XDG_CACHE_HOME") or pathlib.Path.home() / ".cache") / "tsl-build-parsers"
ZIG = "0.17.1"  # another version means other bytes: run --update and make a new release
ZIG_SHA256 = {
    "aarch64-macos": "75f1bc7a1e9852f17ec9a0c1895f767c4ec56d46bc8a834920eece1d0359dd8d",
    "aarch64-linux": "a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795",
    "x86_64-linux": "3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a",
}
# the oldest systems to run on; the version also keeps zig away from the host's own SDK and libc
TARGETS = {
    "macos-arm64": "aarch64-macos.11.0",
    "linux-arm64": "aarch64-linux-gnu.2.17",
    "linux-x86_64": "x86_64-linux-gnu.2.17",
}


def run(*cmd, **kw):
    return subprocess.run([str(c) for c in cmd], check=True, **kw)


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def get_zig():
    host = platform.machine().replace("arm64", "aarch64") + "-" + platform.system().lower().replace("darwin", "macos")
    name = f"zig-{host}-{ZIG}"
    if not (CACHE / name).exists():
        tar, tmp = CACHE / f"{name}.tar.xz", CACHE / "unpack"
        run("curl", "-fsSL", "--retry", 5, "-o", tar, f"https://ziglang.org/download/{ZIG}/{name}.tar.xz")
        if sha256(tar) != ZIG_SHA256[host]:
            sys.exit(f"{tar}: wrong checksum")
        tmp.mkdir(exist_ok=True)
        run("tar", "-xJf", tar, "-C", tmp)
        (tmp / name).rename(CACHE / name)  # last, so that an interrupted run starts again
        tar.unlink()
    return CACHE / name / "zig"


def get_source(url, revision):
    src = CACHE / revision
    head = subprocess.run(["git", "-C", src, "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    if not src.exists() or head != revision:
        run("git", "init", "-q", src)
        run("git", "-C", src, "fetch", "-q", "--depth", 1, url, revision)
        run("git", "-C", src, "checkout", "-qf", revision)
    return src


def main(args):
    update = "--update" in args
    args = [a for a in args if a != "--update"]
    if not args or set(args[1:]) - set(TARGETS):
        sys.exit(__doc__)
    out = pathlib.Path(args[0]).resolve()
    out.mkdir(parents=True, exist_ok=True)
    CACHE.mkdir(parents=True, exist_ok=True)
    lock, zig, bad = json.loads(LOCK.read_text()), get_zig(), []
    # a clean environment: CPATH, SDKROOT, CFLAGS and friends would change the result
    env = {"PATH": os.environ["PATH"], "HOME": str(CACHE), "ZIG_GLOBAL_CACHE_DIR": str(CACHE / "zig-cache"),
           "ZIG_LOCAL_CACHE_DIR": str(CACHE / "zig-cache")}
    for plat in args[1:] or TARGETS:
        for lang, p in lock["parsers"].items():
            # relative paths only, so that no host path gets into the file
            cwd = get_source(p["url"], p["revision"]) / p.get("location", ".")
            files = [f for f in ("src/parser.c", "src/scanner.c") if (cwd / f).exists()]
            so = out / f"{lang}-{plat}.so"
            # by default a macOS library records the full path it was linked to
            name = [f"-Wl,-install_name,@rpath/{so.name}"] if plat.startswith("macos") else []
            run(zig, "cc", "-target", TARGETS[plat], "-shared", "-fPIC", "-Os", "-DNDEBUG", "-s", "-std=c11",
                "-Isrc", *name, *files, "-o", so, cwd=cwd, env=env)
            hash, known = sha256(so), lock["sha256"].setdefault(plat, {})
            if not update and known.get(lang) != hash:
                bad.append(so.name)
            known[lang] = hash
            print(f"{hash}  {so.name}", flush=True)
    # the grammars' licenses ask for their text to come with every copy
    repos = {p["url"]: CACHE / p["revision"] / "LICENSE" for p in lock["parsers"].values()}
    (out / "LICENSES").write_text("\n".join(f"{url}\n\n{text.read_text()}" for url, text in repos.items()))
    if update:
        LOCK.write_text(json.dumps(lock, indent=2) + "\n")
    elif bad:
        sys.exit("hash differs from parsers.json: " + " ".join(bad))


main(sys.argv[1:])
