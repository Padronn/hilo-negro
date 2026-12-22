#!/bin/sh
# From the repo root, run ./scripts/verify.sh with Python 3.9+.
# Screenshots require Node.js and headless Chrome/Chromium (or VERIFY_CHROME=/path/to/chrome).
# Set SKIP_SCREENSHOTS=1 to explicitly run the site checks without taking screenshots.
# The checks publish a Jekyll-like copy of the site, confirm internal files stay unpublished,
# and confirm 404.html uses root-relative URLs that still work from a nested path.
set -eu

if ! command -v python3 >/dev/null 2>&1; then
    echo "FAIL: Python 3.9+ is required to verify the site (python3 was not found on PATH)." >&2
    exit 1
fi
# Check in a separate invocation so older interpreters can report the error before parsing the verifier.
python3 -c 'import sys
if sys.version_info < (3, 9):
    sys.exit("FAIL: Python 3.9+ is required to verify the site (found %s)." % sys.version.split()[0])'

root=$(CDPATH='' cd "$(dirname "$0")/.." && pwd)
exec python3 -u - "$root" <<'PY'
import io
import os
import re
import shutil
import signal
import subprocess
import sys
import threading
from collections import Counter
from functools import partial
from html import unescape
from html.parser import HTMLParser
from http.client import HTTPConnection, HTTPException
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from tempfile import TemporaryDirectory
from urllib.parse import quote, unquote, urljoin, urlsplit


ROOT = Path(sys.argv[1])
SITE = ROOT
PROOF = ROOT / ".site-verify-proof"
REQUIRED = (
    "/", "/menu/", "/privacidad/", "/terminos/", "/eliminar-cuenta/",
    "/404.html",
    "/menu/menu-hilo-negro.pdf", "/menu/vinos-postres.pdf",
    "/images/paquetes/black-christmas.webp",
    "/images/paquetes/brindis-negro.webp",
    "/images/paquetes/noche-de-gala.webp",
)
INTERNAL = (
    "/AGENTS.md", "/AGENTS.html", "/AGENTS/",
    "/CLAUDE.md", "/CLAUDE.html", "/CLAUDE/",
    "/README.md", "/README.html",
    "/scripts/", "/scripts/verify.sh", "/scripts/verify-screenshots.js",
    "/_config.yml",
)
NESTED_404 = "/foo/bar/baz"
CONFIG_EXCLUDES = (
    "AGENTS.md", "CLAUDE.md", "README.md", "scripts",
)
DRIVE = re.compile(
    rb"(?<![\w.@-])(?:drive\.google\.com|docs\.google\.com|"
    rb"drive\.usercontent\.google\.com|drive\.googleusercontent\.com|"
    rb"(?:[\w-]+\.)?googledrive\.com)(?![\w.-])",
    re.I,
)
CSS_LINK = re.compile(
    r"""(?:url\(\s*(?:"([^"]*)"|'([^']*)'|([^'")]*))\s*\)|@import\s+["']([^"']+)["']|/\*.*?\*/)""",
    re.I | re.S,
)
VOID_TAGS = set("area base br col embed hr img input link meta param source track wbr".split())
URL_ATTRIBUTES = {"action", "cite", "formaction", "href", "poster", "src", "xlink:href"}
TEXT_SUFFIXES = {".css", ".htm", ".html", ".js", ".json", ".md", ".svg", ".txt", ".xml"}


def css_links(source, line=1):
    for match in CSS_LINK.finditer(source):
        url = next((group for group in match.groups() if group is not None), None)
        if url is not None:
            yield url.strip(), line + source.count("\n", 0, match.start())


def srcset_urls(value):
    # A data URL can contain commas. URL tokens end at whitespace or a trailing comma.
    while value.strip(" ,\t\r\n\f"):
        url, *rest = value.lstrip(" ,\t\r\n\f").split(maxsplit=1)
        yield url.rstrip(",")
        value = rest[0] if rest else ""
        if not url.endswith(","):
            value = value.partition(",")[2]


class Page(HTMLParser):
    def __init__(self):
        super().__init__()
        self.stack = []
        self.tags = Counter()
        self.anchors = set()
        self.ids = set()
        self.references = []
        self.errors = []
        self.base = ""
        self.title = ""
        self.doctype = False
        self.viewport = False

    def handle_decl(self, declaration):
        self.doctype |= declaration.lower() == "doctype html"

    def handle_starttag(self, tag, attributes):
        attrs = {key: value or "" for key, value in attributes}
        line = self.getpos()[0]
        self.tags[tag] += 1
        if tag not in VOID_TAGS:
            self.stack.append(tag)
        if tag == "base" and not self.base:
            self.base = attrs.get("href", "")
        if tag == "meta" and attrs.get("name", "").lower() == "viewport":
            self.viewport |= bool(attrs.get("content", "").strip())
        if attrs.get("id"):
            anchor = attrs["id"]
            if anchor in self.ids:
                self.errors.append(f"line {line}: duplicate id {anchor!r}")
            self.ids.add(anchor)
            self.anchors.add(anchor)
        if tag == "a" and attrs.get("name"):
            self.anchors.add(attrs["name"])
        for key, value in attrs.items():
            if key in URL_ATTRIBUTES or (tag == "object" and key == "data"):
                self.references.append((value, line))
            if key in {"srcset", "imagesrcset"}:
                self.references.extend((url, line) for url in srcset_urls(value))
            if key == "style":
                self.references.extend(css_links(value, line))

    def handle_startendtag(self, tag, attributes):
        self.handle_starttag(tag, attributes)
        if tag not in VOID_TAGS:
            self.handle_endtag(tag)

    def handle_endtag(self, tag):
        if self.stack and self.stack[-1] == tag:
            self.stack.pop()
        else:
            self.errors.append(f"line {self.getpos()[0]}: unexpected </{tag}>")

    def handle_data(self, data):
        if self.stack and self.stack[-1] == "title":
            self.title += data
        if self.stack and self.stack[-1] == "style":
            self.references.extend(css_links(data, self.getpos()[0]))

    def finish(self):
        self.close()
        if self.stack:
            self.errors.append(f"unclosed tags: {', '.join(self.stack)}")
        if not self.doctype:
            self.errors.append("missing HTML5 doctype")
        for tag in ("html", "head", "title", "body"):
            if self.tags[tag] != 1:
                self.errors.append(f"expected one <{tag}>, found {self.tags[tag]}")
        if not self.title.strip():
            self.errors.append("missing page title")
        if not self.viewport:
            self.errors.append("missing viewport metadata")


def config_excludes():
    config = ROOT / "_config.yml"
    if not config.is_file():
        return []
    entries = []
    in_exclude = False
    for raw in config.read_text(encoding="utf-8").splitlines():
        line = raw.split("#", 1)[0].rstrip()
        if not line.strip():
            continue
        if re.match(r"^exclude:\s*$", line):
            in_exclude = True
            continue
        if in_exclude:
            match = re.match(r"^\s+-\s+(.+?)\s*$", line)
            if match:
                entries.append(match.group(1).strip("'\""))
                continue
            if not line.startswith((" ", "\t")):
                break
    return entries


def jekyll_hidden(relative):
    return any(
        part.startswith((".", "_", "~", "#")) or part.endswith("~")
        for part in relative.parts
    )


def excluded_by_config(relative, excludes):
    posix = relative.as_posix()
    for entry in excludes:
        item = entry.rstrip("/")
        if posix == item or posix.startswith(item + "/"):
            return True
    return False


def publish_site(destination, errors):
    if (ROOT / ".nojekyll").exists():
        errors.append(".nojekyll is present; GitHub Pages would skip Jekyll and publish internal files")
    excludes = config_excludes()
    missing = [name for name in CONFIG_EXCLUDES if name not in excludes and name.rstrip("/") not in excludes]
    if missing:
        errors.append("_config.yml exclude is missing: " + ", ".join(missing))

    jekyll = shutil.which("jekyll")
    if jekyll:
        result = subprocess.run(
            [jekyll, "build", "--source", str(ROOT), "--destination", str(destination)],
            check=False, capture_output=True, text=True,
        )
        if result.returncode:
            errors.append("jekyll build failed: " + (result.stderr or result.stdout).strip())
            return "jekyll-failed"
        print("PUBLISH jekyll build")
        return "jekyll"

    print("PUBLISH simulated Jekyll copy; install Jekyll 3.10 to match GitHub Pages exactly")
    for directory, folders, files in os.walk(ROOT):
        parent = Path(directory)
        relative_dir = parent.relative_to(ROOT)
        folders[:] = [
            folder for folder in folders
            if not jekyll_hidden(relative_dir / folder)
            and not excluded_by_config(relative_dir / folder, excludes)
            and folder not in {".git", PROOF.name}
        ]
        for name in files:
            relative = relative_dir / name if relative_dir != Path(".") else Path(name)
            if jekyll_hidden(relative) or excluded_by_config(relative, excludes):
                continue
            target = destination / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(parent / name, target)
    return "simulated"


def site_files():
    excluded = {".git", ".github", ".gitignore", ".DS_Store", PROOF.name}
    for directory, folders, files in os.walk(SITE):
        parent = Path(directory).relative_to(SITE)
        skip = excluded | ({"scripts", "node_modules"} if parent == Path(".") else set())
        folders[:] = sorted(folder for folder in folders if folder not in skip)
        for name in sorted(set(files) - excluded - {"AGENTS.md", "CLAUDE.md", "README.md", "CNAME"}):
            yield parent / name


def find_targets(errors):
    hostname = (ROOT / "CNAME").read_text().strip().lower()
    apex = hostname.removeprefix("www.")
    internal = {apex, f"www.{apex}"}
    targets = {path: "required path" for path in REQUIRED}
    pages = {}
    references = []
    for file in site_files():
        content = (SITE / file).read_bytes()
        suffix = file.suffix.lower()
        source = content.decode("utf-8") if suffix in TEXT_SUFFIXES else ""
        searchable = unescape(source).replace(r"\/", "/").encode("utf-8") if source else content
        if b"[PENDIENTE]" in searchable:
            errors.append(f"{file}: contains [PENDIENTE]")
        if DRIVE.search(searchable):
            errors.append(f"{file}: contains a Google Drive link")

        path = "/" + quote(file.as_posix())
        route = path[:-len("index.html")] if file.name == "index.html" else path
        targets.setdefault(route, str(file))
        if suffix in {".html", ".htm"}:
            page = Page()
            page.feed(source)
            page.finish()
            errors.extend(f"{file}: {error}" for error in page.errors)
            pages[path] = pages[route] = page
            base = urljoin(f"https://{hostname}{route}", page.base)
            references.extend((base, url, f"{file}:{line}") for url, line in page.references)
            if not page.errors:
                print(f"HTML OK {file}")
        elif suffix == ".css":
            references.extend(
                (f"https://{hostname}{path}", url, f"{file}:{line}")
                for url, line in css_links(source)
            )

    anchors = {}
    for base, url, source in references:
        try:
            parsed = urlsplit(urljoin(base, url.strip()))
            if parsed.scheme not in {"http", "https"} or parsed.hostname not in internal:
                continue
        except ValueError as error:
            errors.append(f"{source}: invalid link {url!r}: {error}")
            continue
        path = quote(parsed.path or "/", safe="/%:@!$&'()*+,;=-._~")
        query = "?" + quote(parsed.query, safe="%!$&'()*+,;=:/?@") if parsed.query else ""
        targets.setdefault(path + query, source)
        fragment = unquote(parsed.fragment.split(":~:", 1)[0])
        page = pages.get(quote(unquote(path)))
        if page and fragment and fragment.lower() != "top":
            anchors.setdefault((path, fragment), (page, source))

    for (path, fragment), (page, source) in sorted(anchors.items()):
        if fragment not in page.anchors:
            errors.append(f"{source}: missing fragment {path}#{fragment}")
        else:
            print(f"ANCHOR OK {path}#{fragment}")
    return targets, len(set(pages.values())), len(anchors)


class QuietHandler(SimpleHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def send_custom_404(self):
        page = Path(self.directory) / "404.html"
        if not page.is_file():
            self.send_error(404)
            return None
        body = page.read_bytes()
        self.send_response(404)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        return io.BytesIO(body)

    def send_head(self):
        # A directory without an index must not pass via a generated directory listing.
        path = Path(self.translate_path(self.path))
        exact = Path(self.directory)
        try:
            parts = path.relative_to(exact).parts
        except ValueError:
            return self.send_custom_404()
        for part in parts:
            # Match GitHub Pages on case-insensitive local file systems.
            if not exact.is_dir() or part not in os.listdir(exact):
                return self.send_custom_404()
            exact /= part
        if exact.is_dir() and "index.html" not in os.listdir(exact):
            return self.send_custom_404()
        if not exact.exists():
            return self.send_custom_404()
        return super().send_head()


def fetch(port, path):
    connection = HTTPConnection("127.0.0.1", port, timeout=10)
    try:
        connection.request("GET", path)
        with connection.getresponse() as response:
            return response.status, response.read()
    finally:
        connection.close()


def verify_http(port, targets, errors):
    for path, source in sorted(targets.items()):
        try:
            status, _body = fetch(port, path)
            print(f"HTTP {status} {path}")
            if status != 200:
                errors.append(f"{source}: GET {path} returned HTTP {status}")
        except (OSError, HTTPException) as error:
            errors.append(f"{source}: GET {path} failed: {error}")


def verify_unpublished(port, errors):
    for path in INTERNAL:
        try:
            status, _body = fetch(port, path)
            print(f"HTTP {status} {path}")
            if status != 404:
                errors.append(f"internal path {path} returned HTTP {status}; it must stay unpublished")
            else:
                print(f"UNPUBLISHED OK {path}")
        except (OSError, HTTPException) as error:
            errors.append(f"internal path {path} failed: {error}")
    for relative in ("AGENTS.md", "AGENTS.html", "CLAUDE.md", "CLAUDE.html", "scripts", "_config.yml"):
        if (SITE / relative).exists():
            errors.append(f"published output still contains {relative}")


def local_reference(url):
    parsed = urlsplit(url.strip())
    if parsed.scheme in {"http", "https", "mailto", "tel", "data"}:
        return False
    return bool(url.strip()) and not url.strip().startswith("#")


def verify_404(port, hostname, errors):
    page_path = SITE / "404.html"
    if not page_path.is_file():
        errors.append("published output is missing 404.html")
        return
    source = page_path.read_text(encoding="utf-8")
    page = Page()
    page.feed(source)
    page.finish()
    if "Página no encontrada" not in source:
        errors.append("404.html is missing the not-found heading")
    for needed in ('href="/"', 'href="/menu/"', 'href="/#sucursales"'):
        if needed not in source:
            errors.append(f"404.html is missing helpful link {needed}")

    nested_base = f"https://{hostname}{NESTED_404}"
    for url, line in page.references:
        raw = url.strip()
        if not local_reference(raw):
            continue
        if not raw.startswith("/"):
            errors.append(f"404.html:{line}: {raw!r} must be root-relative so nested 404 URLs keep working")
            continue
        resolved = urlsplit(urljoin(nested_base, raw))
        target = quote(resolved.path or "/", safe="/%:@!$&'()*+,;=-._~")
        try:
            status, _body = fetch(port, target)
            print(f"HTTP {status} {target} (from 404.html:{line} at {NESTED_404})")
            if status != 200:
                errors.append(f"404.html:{line}: {raw} resolved to {target} and returned HTTP {status}")
        except (OSError, HTTPException) as error:
            errors.append(f"404.html:{line}: GET {target} failed: {error}")

    try:
        status, body = fetch(port, NESTED_404)
        print(f"HTTP {status} {NESTED_404}")
        text = body.decode("utf-8", "replace")
        if status != 404:
            errors.append(f"{NESTED_404}: expected HTTP 404, got {status}")
        elif "Página no encontrada" not in text or 'href="/css/hilo.css"' not in text:
            errors.append(f"{NESTED_404}: response was not the custom 404.html page")
        else:
            print(f"NESTED 404 OK {NESTED_404}")
    except (OSError, HTTPException) as error:
        errors.append(f"{NESTED_404}: GET failed: {error}")


def screenshots(origin, errors):
    configured_browser = os.environ.get("VERIFY_CHROME")
    browser = shutil.which(configured_browser) if configured_browser else next(
        (path for name in ("google-chrome", "chromium", "chromium-browser", "chrome")
         if (path := shutil.which(name))),
        None,
    )
    mac_chrome = Path("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
    if not browser and not configured_browser:
        browser = shutil.which(str(mac_chrome))
    node = shutil.which("node")
    helper = ROOT / "scripts/verify-screenshots.js"
    if not node:
        errors.append("Node.js is required for screenshots (node was not found on PATH).")
    if not browser:
        errors.append("Chrome or Chromium is required for screenshots. Set VERIFY_CHROME to an executable browser path.")
    if not helper.is_file():
        errors.append(f"Screenshot helper is missing: {helper}")
    if errors:
        print("To run only the site checks, explicitly set SKIP_SCREENSHOTS=1.")
        return "unavailable"

    PROOF.mkdir(exist_ok=True)
    with TemporaryDirectory(prefix="hn-site-verify-") as profile:
        result = subprocess.run(
            [node, str(helper), browser, profile, origin, str(PROOF)],
            check=False,
        )
    if result.returncode:
        errors.append(f"headless screenshot capture exited with status {result.returncode}")
        return "failed"
    return "captured"


def main():
    global SITE
    errors = []
    skip_screenshots = os.environ.get("SKIP_SCREENSHOTS") == "1"
    if skip_screenshots:
        print("WARNING: SKIP_SCREENSHOTS=1; screenshots were not taken.")
    hostname = (ROOT / "CNAME").read_text().strip().lower()
    with TemporaryDirectory(prefix="hn-site-publish-") as published:
        SITE = Path(published)
        publish_status = publish_site(SITE, errors)
        targets, page_count, anchor_count = find_targets(errors)
        handler = partial(QuietHandler, directory=str(SITE))
        with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
            worker = threading.Thread(target=server.serve_forever, daemon=True)
            worker.start()
            origin = f"http://127.0.0.1:{server.server_port}"
            print(f"Serving published site {SITE} at {origin} ({publish_status})")
            try:
                verify_http(server.server_port, targets, errors)
                verify_unpublished(server.server_port, errors)
                verify_404(server.server_port, hostname, errors)
                if skip_screenshots:
                    screenshot_status = "skipped by request"
                elif errors:
                    screenshot_status = "skipped after failed checks"
                else:
                    screenshot_status = screenshots(origin, errors)
            finally:
                server.shutdown()
                worker.join()

    for error in errors:
        print(f"ERROR: {error}")
    status = f"FAIL ({len(errors)} errors)" if errors else "PASS"
    print(f"{status}: {page_count} HTML pages, {len(targets)} HTTP targets, "
          f"{anchor_count} HTML anchors; screenshots {screenshot_status}.")
    return bool(errors)


def interrupted(signum, frame):
    raise KeyboardInterrupt


signal.signal(signal.SIGTERM, interrupted)
try:
    sys.exit(main())
except KeyboardInterrupt:
    sys.exit("FAIL: verification interrupted.")
except (OSError, ValueError) as error:
    sys.exit(f"FAIL: {error}")
PY
