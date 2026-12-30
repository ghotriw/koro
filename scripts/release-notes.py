"""Write Markdown for HEAD, including older subjects without a Conventional Commit prefix."""

import re
import subprocess
import sys


def git(*args):
    return subprocess.check_output(["git", *args], encoding="utf-8").strip()


def version(tag):
    match = re.fullmatch(r"v([0-9]+)\.([0-9]+)\.([0-9]+)(?:-beta\.([0-9]+))?", tag)
    if not match:
        return None
    major, minor, patch, beta = match.groups()
    return int(major), int(minor), int(patch), beta is None, int(beta or 0)


def previous_tag(target):
    tags = git("tag", "--merged", "HEAD", "--list", "v*").splitlines()
    versions = {tag: key for tag in tags if (key := version(tag))}
    if target:
        current = version(target)
        if not current:
            raise SystemExit(f"Invalid version: {target}")
        versions = {tag: key for tag, key in versions.items() if key < current}
    else:
        for tag in git("tag", "--points-at", "HEAD").splitlines():
            versions.pop(tag, None)
    if not versions:
        return None

    # Let Git choose the nearest commit, then use release order to break ties.
    matches = [f"--match={tag}" for tag in versions]
    nearest = git("describe", "--tags", "--abbrev=0", *matches, "HEAD")
    same_commit = git("tag", "--points-at", f"refs/tags/{nearest}^{{commit}}").splitlines()
    return max(versions.keys() & set(same_commit), key=versions.get)


def notes(history):
    groups = {title: [] for title in ("Breaking changes", "Features", "Fixes", "Other changes")}
    for record in history.split("\0"):
        if not record.strip():
            continue
        sha, subject, body = record.strip("\n").split("\x1f", 2)
        match = re.fullmatch(r"([\w-]+)(?:\(([^)]+)\))?(!)?: (.+)", subject)
        title = "Other changes"
        if match:
            kind, scope, breaking, description = match.groups()
            title = {"feat": "Features", "fix": "Fixes"}.get(kind, title)
            subject = f"**{scope}**: {description}" if scope else description
            if breaking or re.search(r"^BREAKING[ -]CHANGE: ", body, re.MULTILINE):
                title = "Breaking changes"
        groups[title].append(f"- {subject} ({sha})")
    return "\n\n".join(f"## {title}\n\n" + "\n".join(items) for title, items in groups.items() if items)


if __name__ == "__main__":
    previous = previous_tag(sys.argv[1] if len(sys.argv) > 1 else None)
    revision = f"{previous}..HEAD" if previous else "HEAD"
    history = git("log", "--no-merges", "--format=%h%x1f%s%x1f%b%x00", revision)
    if previous:
        print(f"Changes since {previous}\n")
    print(notes(history) or "No new changes.")
