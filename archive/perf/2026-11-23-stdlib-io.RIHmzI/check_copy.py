import argparse
import filecmp
import os
from pathlib import Path
import subprocess
import tempfile


def run(binary, src, dst, *, ok=True, cap=None):
    def limit_memory():
        import resource
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
        resource.setrlimit(resource.RLIMIT_AS, (cap, cap))

    argv = [str(binary), str(src), str(dst)]
    if cap:
        argv = ["/usr/bin/time", "-f", "%M", "-o", str(src.parent / "max-rss"), *argv]
    completed = subprocess.run(
        argv,
        capture_output=True, timeout=90, preexec_fn=limit_memory if cap else None,
        env={**os.environ, "GC_MARKERS": "1", "GC_INITIAL_HEAP_SIZE": "1048576"},
    )
    if ok:
        assert completed.returncode == 0, (completed.returncode, completed.stderr)
    else:
        assert completed.returncode == 1 and completed.stderr, completed


def check(binary, large):
    with tempfile.TemporaryDirectory() as td:
        folder = Path(td)
        src, dst = folder / "source", folder / "target"
        original = bytes(range(256)) * 1087 + b"\x80\x00"
        src.write_bytes(original)
        dst.write_bytes(b"x" * (len(original) + 10))
        run(binary, src, dst)
        assert dst.read_bytes() == original
        run(binary, folder / "absent", dst, ok=False)
        assert dst.read_bytes() == original
        run(binary, src, src)
        assert src.read_bytes() == original
        alias = folder / "alias"
        os.link(src, alias)
        run(binary, src, alias)
        assert os.path.samefile(src, alias) and alias.read_bytes() == original
        symlink = folder / "symlink"
        symlink.symlink_to(dst)
        run(binary, src, symlink)
        assert symlink.is_symlink() and dst.read_bytes() == original
        src.write_bytes(b"")
        run(binary, src, dst)
        assert dst.read_bytes() == b""
        print("Binary bytes, overwrite, absent source, same path, hard link, symlink, and empty source passed.")
        if large:
            run(binary, src, dst, cap=448 * 1024 * 1024)
            with src.open("wb") as writer:
                writer.write(original)
                writer.seek(256 * 1024 * 1024 - len(original))
                writer.write(original)
            run(binary, src, dst, cap=448 * 1024 * 1024)
            assert filecmp.cmp(src, dst, shallow=False)
            rss = int((folder / "max-rss").read_text())
            assert rss < 64 * 1024, rss
            print(f"256 MiB copied byte-for-byte. Peak resident memory was {rss} KiB.")


parser = argparse.ArgumentParser()
parser.add_argument("binary", type=Path)
parser.add_argument("--large", action="store_true")
options = parser.parse_args()
check(options.binary.absolute(), options.large)
