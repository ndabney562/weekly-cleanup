"""Build sunday-mac-checkup.html: page/template.html with weekly-cleanup.sh embedded.

Run after changing the script or the template, then republish the page:
    python3 page/build.py
"""
import html
import pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
TEMPLATE = ROOT / "page" / "template.html"
SCRIPT = ROOT / "weekly-cleanup.sh"
OUT = ROOT / "sunday-mac-checkup.html"


def build():
    page = TEMPLATE.read_text()
    assert page.count("__SCRIPT__") == 1, "template needs exactly one __SCRIPT__ marker"
    return page.replace("__SCRIPT__", html.escape(SCRIPT.read_text(), quote=False))


if __name__ == "__main__":
    OUT.write_text(build())
    print(f"Wrote {OUT.name}")
