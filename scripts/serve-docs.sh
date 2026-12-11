#!/usr/bin/env bash
# Kabo docs site: render every docs/*.md to docs/*.html and serve the
# docs directory, so in-page links to the markdown docs work.
#
#   ./scripts/serve-docs.sh          # render + serve on :8088
#   PORT=9000 ./scripts/serve-docs.sh
#   RENDER_ONLY=1 ./scripts/serve-docs.sh   # just regenerate the HTML
set -u

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOCS="$REPO_ROOT/docs"
PORT="${PORT:-8088}"

python3 - "$DOCS" <<'EOF'
import markdown, pathlib, re, sys

docs = pathlib.Path(sys.argv[1])
pages = sorted(docs.glob("*.md"))

STYLE = """<style>
  body { font-family: -apple-system, "Segoe UI", Roboto, sans-serif;
         max-width: 920px; margin: 0 auto 2rem; padding: 0 1.5rem; color: #1a1a2e; line-height: 1.55; }
  h1 { border-bottom: 3px solid #16213e; padding-bottom: .3rem; }
  h2 { border-bottom: 1px solid #ddd; padding-bottom: .25rem; margin-top: 2.2rem; color: #16213e; }
  h3 { color: #0f3460; margin-top: 1.6rem; }
  table { border-collapse: collapse; width: 100%; margin: 1rem 0; font-size: 14px; }
  th, td { border: 1px solid #d5d8dc; padding: 6px 10px; text-align: left; vertical-align: top; }
  th { background: #16213e; color: #fff; }
  tr:nth-child(even) { background: #f6f8fa; }
  code { background: #eef1f5; padding: 1px 5px; border-radius: 4px;
         font-family: ui-monospace, "Courier New", monospace; font-size: 13px; }
  pre { background: #16213e; color: #e8e8e8; padding: 14px 16px; border-radius: 8px; overflow-x: auto; }
  pre code { background: none; color: inherit; padding: 0; }
  a { color: #0f3460; }
  .nav { background: #16213e; padding: 10px 16px; margin: 0 -1.5rem 1.5rem; font-size: 13px; }
  .nav a { color: #9fd3ff; margin-right: 14px; text-decoration: none; }
  .nav .brand { color: #fff; font-weight: bold; margin-right: 18px; }
</style>"""

nav_items = [(p.stem, f"{p.stem}.html") for p in pages]
nav_extra = [("Swagger", "swagger.html"), ("Postman", "kabo.postman_collection.json")]
nav = '<div class="nav"><a class="brand" href="index.html">Kabo docs</a>' + "".join(
    f'<a href="{href}">{name}</a>' for name, href in nav_items + nav_extra) + "</div>"

for p in pages:
    body = markdown.markdown(p.read_text(), extensions=["tables", "fenced_code"])
    # In-page links to the markdown docs point at the rendered pages.
    body = re.sub(r'href="([^"]*?)([A-Za-z0-9_-]+)\.md(#[^"]*)?"', r'href="\1\2.html\3"', body)
    title = body.split("<h1>")[1].split("</h1>")[0] if "<h1>" in body else p.stem
    (docs / f"{p.stem}.html").write_text(
        f"<!doctype html><html><head><meta charset='utf-8'><title>Kabo — {p.stem}</title>{STYLE}"
        f"</head><body>{nav}{body}</body></html>")
    print(f"rendered {p.name} -> {p.stem}.html")
print(f"{len(pages)} pages rendered")
EOF

if [ "${RENDER_ONLY:-0}" = "1" ]; then
  exit 0
fi

# Serve the docs directory itself so .md, .html, openapi.yaml and the
# Postman collection are all reachable.
fuser -k "$PORT"/tcp 2>/dev/null || true
echo "serving $DOCS on http://127.0.0.1:$PORT (Ctrl-C to stop)"
cd "$DOCS" && exec python3 -m http.server "$PORT" --bind 127.0.0.1
