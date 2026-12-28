#!/usr/bin/env python3
"""Prepares releases; .github/workflows/release.yml builds and publishes them.

release.py prepare X.Y.Z   move the changelog's Unreleased entries to X.Y.Z, set the version, commit and tag
release.py check vX.Y.Z    check that the tag names build.zig.zon's version and the changelog describes it
release.py notes X.Y.Z     print the changelog entries of X.Y.Z
"""
import datetime
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
REPOSITORY = "https://github.com/zemse/okcircom"
ZON, CHANGELOG, README = "build.zig.zon", "CHANGELOG.md", "README.md"
VERSION = re.compile(r"\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?")


def git(*args):
    return subprocess.run(["git", *args], cwd=ROOT, check=True, stdout=subprocess.PIPE, text=True).stdout.strip()


def read(name):
    return (ROOT / name).read_text()


def replace(name, pattern, replacement):
    text, count = re.subn(pattern, lambda _: replacement, read(name), flags=re.M)
    if count != 1:
        sys.exit(f"{name}: expected one match of {pattern}, found {count}")
    (ROOT / name).write_text(text)


def zon_version():
    return re.search(r'^    \.version = "(.*)",$', read(ZON), re.M).group(1)


def notes(version):
    """The entries under `## [version]`, up to the next version or the link list."""
    match = re.search(rf"^## \[{re.escape(version)}\].*\n((?:(?!## \[|\[[^\]]+\]: ).*\n?)*)", read(CHANGELOG), re.M)
    text = match.group(1).strip() if match else ""
    if not text:
        sys.exit(f"{CHANGELOG} has no entries for {version}")
    return text


def check(tag):
    if tag != f"v{zon_version()}":
        sys.exit(f"tag {tag} does not name the version of {ZON}, {zon_version()}")
    notes(tag[1:])


def prepare(version):
    if not VERSION.fullmatch(version):
        sys.exit(f"{version} is not a version like 1.2.3 or 1.2.3-rc.1")
    tag = f"v{version}"
    if git("branch", "--show-current") != "main":
        sys.exit("releases are cut from main")
    if git("diff", "--cached", "--name-only") or git("diff", "--name-only", "--", ZON, CHANGELOG, README):
        sys.exit(f"commit or unstage your changes to {ZON}, {CHANGELOG} and {README} and anything staged first")
    git("fetch", "--tags", "origin", "main")
    if git("rev-list", "HEAD..origin/main"):
        sys.exit("main is behind origin/main")
    if git("tag", "--list", tag):
        sys.exit(f"{tag} already exists")
    notes("Unreleased")

    previous = git("tag", "--list", "v*", "--sort=-v:refname").splitlines()
    changes = f"{REPOSITORY}/compare/{previous[0]}...{tag}" if previous else f"{REPOSITORY}/releases/tag/{tag}"
    replace(CHANGELOG, r"^## \[Unreleased\]$", f"## [Unreleased]\n\n## [{version}] - {datetime.date.today()}")
    replace(CHANGELOG, r"^\[Unreleased\]: .*$", f"[Unreleased]: {REPOSITORY}/compare/{tag}...HEAD\n[{version}]: {changes}")
    replace(ZON, r'^    \.version = ".*",$', f'    .version = "{version}",')
    replace(README, r"\(okcircom \d[^)]*\)", f"(okcircom {version})")
    check(tag)
    git("commit", "-m", f"chore: release {tag}", "--", ZON, CHANGELOG, README)
    git("tag", "-a", tag, "-m", f"okcircom {version}")
    print(f"committed and tagged {tag}. Review it with `git show`, then publish it with:\n")
    print(f"git push --atomic origin main {tag}")


def main():
    match sys.argv[1:]:
        case ["prepare", version]:
            prepare(version)
        case ["check", tag]:
            check(tag)
        case ["notes", version]:
            print(notes(version))
        case _:
            sys.exit(__doc__)


main()
