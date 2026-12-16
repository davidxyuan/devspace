"""Check a new or pending Hermes GPT install against the exact bundled build."""
from hashlib import sha256
from importlib.metadata import distributions
from io import BytesIO
import json
from pathlib import Path
import sys
import sysconfig
from zipfile import ZipFile


def verify(source, version, digest, *, before_install=False):
    source = Path(source).resolve(strict=True)
    name = f"hermes_gpt-{version}"
    raw = (Path(__file__).parent / "wheels" / f"{name}-py3-none-any.whl").read_bytes()
    if sha256(raw).hexdigest() != digest:
        raise ValueError("Bundled Hermes GPT wheel digest mismatch")
    if sys.prefix == sys.base_prefix:
        raise ValueError("Pinned Hermes GPT installation requires a virtual environment")

    # pip may report success without replacing a different build of the same version.
    builds = list(distributions(name="hermes-gpt"))
    if len(builds) > 1 or (not builds and not before_install):
        raise ValueError("Expected one installed Hermes GPT build")
    installed = builds[0] if builds else None
    if installed is not None:
        archive = json.loads(installed.read_text("direct_url.json") or "{}").get("archive_info", {})
        actual = archive.get("hashes", {}).get("sha256") or archive.get("hash", "").removeprefix("sha256=")
        if installed.version != version or actual != digest:
            raise ValueError("Installed Hermes GPT build differs from the release manifest")

    library = Path(sysconfig.get_path("purelib"))
    data = Path(sysconfig.get_path("data"))
    prefix = f"{name}.data/data/share/hermes-gpt/web/"
    with ZipFile(BytesIO(raw)) as wheel:
        modules = {p for p in wheel.namelist() if p.endswith(".py")}
        pages = [p for p in wheel.namelist() if p.startswith(prefix) and not p.endswith("/")]
        if ("server.py" not in modules or prefix + "index.html" not in pages
                or not {".js", ".css"} <= {Path(p).suffix for p in pages}):
            raise ValueError("Bundled Hermes GPT server or web assets missing")
        for member in sorted(modules) + pages:
            expected = wheel.read(member)
            if member in modules:
                # Git for Windows can check out CRLF while the wheel contains LF.
                if (source / member).read_bytes().replace(b"\r\n", b"\n") != expected.replace(b"\r\n", b"\n"):
                    raise ValueError(f"Hermes GPT checkout differs from the wheel: {member}")
                path = library / member
            else:
                path = data / "share/hermes-gpt/web" / member.removeprefix(prefix)
            if member in pages and not expected:
                raise ValueError(f"Empty Hermes GPT web asset: {path.name}")
            if installed is None:
                if path.exists():
                    raise ValueError(f"Unrecognized existing Hermes GPT file: {path.name}")
            elif path.read_bytes() != expected:
                raise ValueError(f"Installed Hermes GPT file differs from the wheel: {path.name}")
    return installed


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source")
    parser.add_argument("version")
    parser.add_argument("digest")
    parser.add_argument("--before-install", action="store_true")
    args = parser.parse_args()
    verify(**vars(args))
