#!/usr/bin/env python3
"""Build a local, audited ZIP, member manifest and checksum. No Git remote."""
from pathlib import Path
from hashlib import sha256
import datetime, os, runpy, shutil, sys, tempfile, zipfile

ROOT = Path(__file__).resolve().parents[1]

def promote(staged, dist):
    """Build/validate first; replace ZIP last. Undo an incomplete installation on I/O errors."""
    old = {}
    changed = []
    for p in staged:
        target = dist/p.name
        if target.exists():
            backup = p.with_name(p.name+'.previous')
            shutil.copy2(target, backup)
            old[target] = backup
    try:
        for p in staged:
            target = dist/p.name
            os.replace(p,target)
            changed.append(target)
        if (dist/'donet-source.zip') in old:
            backups = dist/'Backups.noindex'
            backups.mkdir(exist_ok=True)
            name = f'donet-source.previous-{datetime.datetime.now():%Y%m%d-%H%M%S-%f}.zip'
            os.link(old[dist/'donet-source.zip'],backups/name)
    except OSError:
        for target in reversed(changed):
            if target in old: os.replace(old[target],target)
            else: target.unlink()
        raise

def main():
    audit=runpy.run_path(str(ROOT/'Scripts/audit-public-source.py'))
    entries=audit['paths']()
    dist=ROOT/'dist'; dist.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.donet-source-',dir=dist) as tmp:
        candidate=Path(tmp)/'donet-source.zip'
        manifest=Path(tmp)/'donet-source.manifest.sha256'
        sidecar=Path(tmp)/'donet-source.zip.sha256'
        records=[]
        with zipfile.ZipFile(candidate,'w',compression=zipfile.ZIP_DEFLATED,compresslevel=9) as z:
            for path in entries:
                try: data=audit['candidate'](path)
                except (ValueError,OSError) as e: raise SystemExit(f'{path}: {e}') from None
                info=zipfile.ZipInfo.from_file(ROOT/path,'donet/'+path.as_posix())
                info.compress_type=zipfile.ZIP_DEFLATED
                z.writestr(info,data)
                records.append(f'{sha256(data).hexdigest()}  {path.as_posix()}')
            content='\n'.join(records)+'\n'
            z.writestr('donet/SOURCE_MANIFEST.sha256',content)
        with zipfile.ZipFile(candidate) as z:
            expected=['donet/'+p.as_posix() for p in entries]+['donet/SOURCE_MANIFEST.sha256']
            if z.namelist()!=expected or z.testzip() is not None:
                raise SystemExit('Invalid source archive')
        size=candidate.stat().st_size
        digest=sha256(candidate.read_bytes()).hexdigest()
        manifest.write_text(content,encoding='utf-8')
        sidecar.write_text(f'{digest}  {candidate.name}\n',encoding='ascii')
        promote([manifest,sidecar,candidate],dist)
    print(f'Local review archive: {candidate.name} ({size} bytes, {len(entries)} audited files)')
    print(f'SHA-256: {digest}')
    print('Licence and publication approval are separate; nothing uploaded.')
    return 0

if __name__=='__main__':sys.exit(main())
