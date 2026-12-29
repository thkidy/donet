#!/usr/bin/env python3
"""Construct a fresh public repo and deterministic ZIP from an explicit, reviewed list."""
import argparse
from hashlib import sha256
import os
from pathlib import Path, PurePosixPath
import re
import runpy
import stat
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
LIST = Path("Scripts/github-files.txt")
FIXED_TIME = (1980, 1, 1, 0, 0, 0)


def members(root=ROOT):
    lines = (root/LIST).read_text(encoding="utf-8").splitlines()
    names = [s for s in lines if s and not s.startswith("#")]
    if not names or names != sorted(set(names)) or str(LIST) not in names:
        raise ValueError("the public manifest must be sorted, unique and list itself")
    for name in names:
        p = PurePosixPath(name)
        if not re.fullmatch(r"[a-zA-Z0-9._/-]+", name) or p.as_posix() != name or p.is_absolute() or ".." in p.parts or ".git" in p.parts:
            raise ValueError("invalid manifest member")
    return [Path(s) for s in names]


def emit(info_path, data, mode, archive):
    # Avoid host timestamps, user/group names, extra attributes or UID metadata.
    info = zipfile.ZipInfo("Donet/"+info_path.as_posix(), FIXED_TIME)
    info.create_system = 3
    info.external_attr = (stat.S_IFREG | mode) << 16
    archive.writestr(info, data, compress_type=zipfile.ZIP_DEFLATED, compresslevel=9)


def prepare(output, root=ROOT):
    paths = members(root)
    read = runpy.run_path(str(root/'Scripts/audit-public-source.py'))['candidate']
    output = output.absolute()
    if os.path.lexists(output):
        raise ValueError("choose a new output directory; existing paths are never replaced")
    if not output.parent.is_dir():
        raise ValueError("output parent must already exist")
    with tempfile.TemporaryDirectory(prefix=".donet-public-", dir=output.parent) as workdir:
        staged = Path(workdir)/'result'
        tree = staged/'Donet'
        tree.mkdir(parents=True)
        zpath = staged/'donet-github-source.zip'
        records = []
        with zipfile.ZipFile(zpath, 'x') as archive:
            for p in paths:
                try:
                    data = read(p)
                except (OSError, ValueError) as e:
                    raise ValueError(f"{p}: {e}") from None
                mode = 0o755 if stat.S_IMODE((root/p).stat().st_mode) & 0o111 else 0o644
                dest = tree/p
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_bytes(data)
                dest.chmod(mode)
                emit(p, data, mode, archive)
                records.append(f'{sha256(data).hexdigest()}  {p.as_posix()}')
        with zipfile.ZipFile(zpath) as archive:
            expected = ['Donet/'+p.as_posix() for p in paths]
            if archive.namelist() != expected or archive.testzip() is not None:
                raise ValueError("public source ZIP verification failed")
        (staged/'SOURCE_MANIFEST.sha256').write_text('\n'.join(records)+'\n',encoding='utf-8')
        (staged/(zpath.name+'.sha256')).write_text(f'{sha256(zpath.read_bytes()).hexdigest()}  {zpath.name}\n',encoding='ascii')
        if os.path.lexists(output):
            raise ValueError("destination appeared during export; refusing to overwrite")
        staged.rename(output)
    return len(paths)


if __name__ == '__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('new_output_directory', type=Path)
    args=parser.parse_args()
    try:
        count=prepare(args.new_output_directory)
    except (ValueError, OSError) as e:
        parser.exit(1,f"Public export failed: {e}\n")
    print(f'{count} audited files; clean Donet/ tree, source archive and SHA-256 manifests ready. Nothing published.')
