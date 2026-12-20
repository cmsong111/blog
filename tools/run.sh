#!/usr/bin/env bash
#
# Run Jekyll local preview server with safe caching and Dev Container support.

set -euo pipefail

prod=false
incremental=false
clean=false
drafts=false
english=false
limit_posts=""
host="127.0.0.1"
port="4000"

help() {
  cat <<'EOF'
Usage:
  ./tools/run.sh [options]

Options:
  -H, --host [HOST]     Host to bind to (default: 127.0.0.1).
  -P, --port [PORT]     Port to listen on (default: 4000).
  -i, --incremental     Enable Jekyll incremental rebuild (fast for single-post edits;
                        disabled by default so index/pagination always reflects new posts).
  -f, --full            Force full rebuild (default; kept for backward compatibility).
  -c, --clean           Remove destination dir, .jekyll-metadata, and .jekyll-cache
                        before starting (preserves _cache/ for jekyll-linkpreview).
  -d, --drafts          Include posts in _drafts/ (or en/_drafts/ with --en).
  -n, --limit [N]       Build only the latest N posts (--limit_posts N) for fast startup.
  -e, --en              Serve the English site (_config_en.yml) instead of Korean.
  -p, --production      Run with JEKYLL_ENV=production (enables AdSense/SEO hooks).
  -h, --help            Print this help information.
EOF
}

while (($#)); do
  case "$1" in
    -H | --host)
      host="$2"
      shift 2
      ;;
    -P | --port)
      port="$2"
      shift 2
      ;;
    -i | --incremental)
      incremental=true
      shift
      ;;
    -f | --full)
      incremental=false
      shift
      ;;
    -c | --clean)
      clean=true
      shift
      ;;
    -d | --drafts)
      drafts=true
      shift
      ;;
    -n | --limit)
      limit_posts="$2"
      shift 2
      ;;
    -e | --en)
      english=true
      shift
      ;;
    -p | --production)
      prod=true
      shift
      ;;
    -h | --help)
      help
      exit 0
      ;;
    *)
      echo -e "> Unknown option: '$1'\n" >&2
      help >&2
      exit 1
      ;;
  esac
done

# Use container-local ext4 for build output in Dev Container for faster I/O
if [ -f /.dockerenv ]; then
  dest="/tmp/_site"
  if $english; then
    dest="/tmp/_site_en"
  fi
else
  dest="_site"
  if $english; then
    dest="_site_en"
  fi
fi

# Ensure linkpreview cache directory exists (never deleted by --clean)
mkdir -p _cache

# Prevent stale .jekyll-metadata from hiding new posts on index/pagination pages
if $clean; then
  echo "> Cleaning build artifacts ($dest, .jekyll-metadata, .jekyll-cache); keeping _cache/"
  rm -rf "$dest" .jekyll-metadata .jekyll-cache
elif ! $incremental; then
  rm -f .jekyll-metadata
elif [ ! -d "$dest" ] && [ -f .jekyll-metadata ]; then
  echo "> Destination '$dest' is missing; resetting stale .jekyll-metadata before incremental build"
  rm -f .jekyll-metadata
fi

# Report linkpreview cache warmness so Generating... pauses are transparent
if command -v python3 >/dev/null 2>&1; then
  post_root="_posts"
  if $english; then
    post_root="en/_posts"
  fi
  python3 - "$post_root" <<'PY' || true
import glob, hashlib, os, re, sys

root = sys.argv[1]
urls = set()
for p in glob.glob(f"{root}/**/*.md", recursive=True):
    try:
        txt = open(p, encoding="utf-8").read()
    except OSError:
        continue
    for u in re.findall(r'\{%\s*linkpreview\s+"([^"]+)"\s*%\}', txt):
        urls.add(u)

cached = {f[:-5] for f in os.listdir("_cache") if f.endswith(".json")} if os.path.isdir("_cache") else set()
missing = sum(1 for u in urls if hashlib.md5(u.encode()).hexdigest() not in cached)
if urls:
    if missing > 0:
        print(f"> Linkpreview cache ({root}): {len(urls) - missing}/{len(urls)} cached — fetching {missing} uncached URL(s) over HTTP...")
    else:
        print(f"> Linkpreview cache ({root}): {len(urls)}/{len(urls)} cached (0 network fetches needed)")
PY
fi

cmd=(bundle exec jekyll s -l -H "$host" -P "$port" -d "$dest")

if $english; then
  cmd+=(--config _config.yml,_config_en.yml)
fi

if $incremental; then
  cmd+=(--incremental)
fi

if $drafts; then
  cmd+=(--drafts)
fi

if [ -n "$limit_posts" ]; then
  cmd+=(--limit_posts "$limit_posts")
fi

if [ -f /.dockerenv ] || { [ -e /proc/1/cgroup ] && grep -q docker /proc/1/cgroup; }; then
  cmd+=(--force_polling)
fi

if $prod; then
  echo -e "\n> JEKYLL_ENV=production ${cmd[*]}\n"
  exec env JEKYLL_ENV=production "${cmd[@]}"
else
  echo -e "\n> ${cmd[*]}\n"
  exec "${cmd[@]}"
fi
