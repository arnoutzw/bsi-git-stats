#!/usr/bin/env bash
# collect-git-stats.sh — Collect git statistics from all BSI workspace repos
#
# Usage:
#   ./scripts/collect-git-stats.sh [options]
#
# Options:
#   --workspace PATH   Workspace root (default: auto-detect)
#   --output PATH      Write JSON to file (default: stdout)
#   --upload URL       POST JSON to dashboard API endpoint

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# Default workspace: three levels up (repos/bsi-git-stats/scripts -> repos -> workspace)
WORKSPACE="${WORKSPACE:-$(cd "$APP_ROOT/../.." && pwd)}"
REPOS_DIR="$WORKSPACE/repos"
DEVOPS_DIR="$REPOS_DIR/bsi-devops"
MANIFEST="$DEVOPS_DIR/release-manifest.json"
RELEASES="$DEVOPS_DIR/RELEASES.md"

OUTPUT=""
UPLOAD=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --workspace)  WORKSPACE="$2"; REPOS_DIR="$WORKSPACE/repos"; DEVOPS_DIR="$REPOS_DIR/bsi-devops"; MANIFEST="$DEVOPS_DIR/release-manifest.json"; RELEASES="$DEVOPS_DIR/RELEASES.md"; shift 2 ;;
    --output)     OUTPUT="$2"; shift 2 ;;
    --upload)     UPLOAD="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: $0 [--workspace PATH] [--output PATH] [--upload URL]"
      exit 0 ;;
    *) echo "Unknown option: $1"; exit 1 ;;
  esac
done

python3 - "$REPOS_DIR" "$MANIFEST" "$RELEASES" "$OUTPUT" "$UPLOAD" << 'PYEOF'
import json, os, subprocess, sys, re
from datetime import datetime, date, timezone
from collections import defaultdict

repos_dir = sys.argv[1]
manifest_path = sys.argv[2]
releases_path = sys.argv[3]
output_path = sys.argv[4]
upload_url = sys.argv[5]

def git(repo_path, *args):
    """Run a git command and return stdout."""
    try:
        return subprocess.check_output(
            ["git", "-C", repo_path] + list(args),
            stderr=subprocess.DEVNULL
        ).decode("utf-8", errors="replace").strip()
    except subprocess.CalledProcessError:
        return ""

def count_loc_by_ext(repo_path):
    """Count lines of code grouped by file extension."""
    files_raw = git(repo_path, "ls-files")
    if not files_raw:
        return {}, 0
    files = files_raw.split("\n")
    loc_by_ext = defaultdict(int)
    total = 0
    for f in files:
        full = os.path.join(repo_path, f)
        if not os.path.isfile(full):
            continue
        ext = os.path.splitext(f)[1].lstrip(".").lower() or "other"
        # Skip binary files
        if ext in ("png", "jpg", "jpeg", "gif", "ico", "woff", "woff2", "ttf", "eot",
                    "pdf", "zip", "gz", "tar", "bin", "exe", "dll", "so", "dylib",
                    "mp3", "mp4", "wav", "webm", "ogg", "mov"):
            continue
        try:
            with open(full, "r", errors="replace") as fh:
                lines = sum(1 for _ in fh)
            loc_by_ext[ext] += lines
            total += lines
        except (OSError, UnicodeDecodeError):
            pass
    return dict(loc_by_ext), total

def parse_commits(repo_path):
    """Parse full commit log for dates, authors, messages."""
    raw = git(repo_path, "log", "--format=%aI|%an|%s", "--all")
    if not raw:
        return []
    commits = []
    for line in raw.split("\n"):
        if not line.strip():
            continue
        parts = line.split("|", 2)
        if len(parts) < 3:
            continue
        commits.append({
            "date": parts[0],
            "author": parts[1],
            "message": parts[2]
        })
    return commits

def parse_churn(repo_path):
    """Parse total additions/deletions from shortstat."""
    raw = git(repo_path, "log", "--shortstat", "--format=")
    if not raw:
        return 0, 0
    total_add = 0
    total_del = 0
    for line in raw.split("\n"):
        line = line.strip()
        if not line:
            continue
        m_add = re.search(r"(\d+) insertion", line)
        m_del = re.search(r"(\d+) deletion", line)
        if m_add:
            total_add += int(m_add.group(1))
        if m_del:
            total_del += int(m_del.group(1))
    return total_add, total_del

def parse_releases(releases_md):
    """Parse RELEASES.md for release entries."""
    if not os.path.exists(releases_md):
        return []
    with open(releases_md) as f:
        content = f.read()
    releases = []
    current_date = None
    current_version = None
    for line in content.split("\n"):
        # Match date headers: ## 2026-03-21 — v1.2.14  or  ## 2026-02-22
        m = re.match(r"^## (\d{4}-\d{2}-\d{2})(?:\s*—\s*v?([\d.]+))?", line)
        if m:
            current_date = m.group(1)
            current_version = m.group(2) or None
            continue
        # Match commit entries: ### `hash` (repo) — description  or  ### `hash` - description
        m2 = re.match(r"^### `([^`]+)`\s*(?:\(([^)]+)\))?\s*[-—]\s*(.*)", line)
        if m2 and current_date:
            releases.append({
                "date": current_date,
                "version": current_version,
                "commit": m2.group(1),
                "repo": m2.group(2) or "",
                "description": m2.group(3).strip()
            })
    return releases

# --- Read manifest ---
manifest_version = ""
manifest_date = ""
if os.path.exists(manifest_path):
    with open(manifest_path) as f:
        mf = json.load(f)
        manifest_version = mf.get("version", "")
        manifest_date = mf.get("date", "")

print("╔══════════════════════════════════════════════════╗", file=sys.stderr)
print("║  BSI Git Stats Collection                        ║", file=sys.stderr)
print("╚══════════════════════════════════════════════════╝", file=sys.stderr)
print(file=sys.stderr)

# --- Collect per-repo stats ---
all_repos = []
global_commits_by_date = defaultdict(int)
global_commits_by_hour = defaultdict(int)
global_commits_by_dow = defaultdict(int)
global_loc_by_ext = defaultdict(int)
total_commits = 0
total_loc = 0
total_files = 0
total_additions = 0
total_deletions = 0
global_first = None
global_last = None

repo_names = sorted(os.listdir(repos_dir))
for i, name in enumerate(repo_names):
    repo_path = os.path.join(repos_dir, name)
    git_dir = os.path.join(repo_path, ".git")
    if not os.path.isdir(git_dir):
        continue

    print(f"  [{i+1}/{len(repo_names)}] {name}...", file=sys.stderr, end="", flush=True)

    # Basic info
    commit_count = git(repo_path, "rev-list", "--count", "HEAD")
    if not commit_count:
        print(" skip", file=sys.stderr)
        continue
    commit_count = int(commit_count)

    branch = git(repo_path, "rev-parse", "--abbrev-ref", "HEAD")
    try:
        remote_url = git(repo_path, "config", "--get", "remote.origin.url")
        gh_repo = remote_url.replace("https://github.com/", "").replace(".git", "")
    except Exception:
        gh_repo = ""

    # Files
    files_raw = git(repo_path, "ls-files")
    file_count = len(files_raw.split("\n")) if files_raw else 0

    # LOC by extension
    loc_by_ext, repo_loc = count_loc_by_ext(repo_path)

    # Commits
    commits = parse_commits(repo_path)
    commits_by_date = defaultdict(int)
    for c in commits:
        try:
            dt = datetime.fromisoformat(c["date"])
            day_key = dt.strftime("%Y-%m-%d")
            commits_by_date[day_key] += 1
            global_commits_by_date[day_key] += 1
            global_commits_by_hour[dt.hour] += 1
            global_commits_by_dow[dt.strftime("%A")] += 1
        except (ValueError, AttributeError):
            pass

    # First/last commit dates
    first_commit = commits[-1]["date"] if commits else ""
    last_commit = commits[0]["date"] if commits else ""
    if first_commit:
        fc_dt = datetime.fromisoformat(first_commit)
        if global_first is None or fc_dt < global_first:
            global_first = fc_dt
    if last_commit:
        lc_dt = datetime.fromisoformat(last_commit)
        if global_last is None or lc_dt > global_last:
            global_last = lc_dt

    # Churn
    additions, deletions = parse_churn(repo_path)

    # Aggregate
    total_commits += commit_count
    total_loc += repo_loc
    total_files += file_count
    total_additions += additions
    total_deletions += deletions
    for ext, loc in loc_by_ext.items():
        global_loc_by_ext[ext] += loc

    all_repos.append({
        "name": name,
        "github": gh_repo,
        "branch": branch,
        "commits": commit_count,
        "linesOfCode": repo_loc,
        "filesTracked": file_count,
        "firstCommit": first_commit,
        "lastCommit": last_commit,
        "totalAdditions": additions,
        "totalDeletions": deletions,
        "languages": dict(sorted(loc_by_ext.items(), key=lambda x: -x[1])),
        "commitsByDate": dict(sorted(commits_by_date.items()))
    })

    print(f" {commit_count} commits, {repo_loc} LOC", file=sys.stderr)

# --- Build aggregate activity ---
commits_by_week = defaultdict(int)
commits_by_month = defaultdict(int)
for day_str, count in global_commits_by_date.items():
    try:
        dt = datetime.strptime(day_str, "%Y-%m-%d")
        week_key = dt.strftime("%Y-W%V")
        month_key = dt.strftime("%Y-%m")
        commits_by_week[week_key] += count
        commits_by_month[month_key] += count
    except ValueError:
        pass

# --- Parse releases ---
releases = parse_releases(releases_path)

# --- Build output ---
stats = {
    "generated": datetime.now(timezone.utc).isoformat(),
    "manifestVersion": manifest_version,
    "manifestDate": manifest_date,
    "totals": {
        "repos": len(all_repos),
        "commits": total_commits,
        "linesOfCode": total_loc,
        "filesTracked": total_files,
        "totalAdditions": total_additions,
        "totalDeletions": total_deletions,
        "firstCommit": global_first.isoformat() if global_first else "",
        "lastCommit": global_last.isoformat() if global_last else ""
    },
    "repos": sorted(all_repos, key=lambda r: -r["commits"]),
    "activity": {
        "commitsByDate": dict(sorted(global_commits_by_date.items())),
        "commitsByWeek": dict(sorted(commits_by_week.items())),
        "commitsByMonth": dict(sorted(commits_by_month.items())),
        "commitsByHour": {str(h): global_commits_by_hour.get(h, 0) for h in range(24)},
        "commitsByDayOfWeek": {
            d: global_commits_by_dow.get(d, 0)
            for d in ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
        }
    },
    "languages": dict(sorted(global_loc_by_ext.items(), key=lambda x: -x[1])),
    "releases": releases
}

json_out = json.dumps(stats, indent=2)

# --- Output ---
if output_path:
    with open(output_path, "w") as f:
        f.write(json_out)
        f.write("\n")
    print(f"\n✓ Stats written to {output_path}", file=sys.stderr)
else:
    print(json_out)

print(f"\n  Summary:", file=sys.stderr)
print(f"    Repos:     {len(all_repos)}", file=sys.stderr)
print(f"    Commits:   {total_commits:,}", file=sys.stderr)
print(f"    LOC:       {total_loc:,}", file=sys.stderr)
print(f"    Files:     {total_files:,}", file=sys.stderr)
print(f"    Releases:  {len(releases)}", file=sys.stderr)

# --- Upload ---
if upload_url:
    import urllib.request
    req = urllib.request.Request(
        upload_url,
        data=json_out.encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST"
    )
    try:
        with urllib.request.urlopen(req) as resp:
            print(f"    Upload:    {resp.status} {resp.reason}", file=sys.stderr)
    except Exception as e:
        print(f"    Upload:    FAILED — {e}", file=sys.stderr)

PYEOF
