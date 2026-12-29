#!/usr/bin/env python3
"""Offline release regressions: synthetic Git worktree, never real local state or keys."""
from hashlib import sha256
from pathlib import Path
import os, runpy, shutil, subprocess, sys, tempfile, unittest, zipfile
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parent
NAMES = ('donet-source.manifest.sha256','donet-source.zip.sha256','donet-source.zip')

class SourceExportTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix='donet-source-qa-')
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.dist = self.root/'dist'
        (self.root/'Scripts').mkdir()
        for name in ('audit-public-source.py','export-source.py'):
            shutil.copyfile(SCRIPTS/name, self.root/'Scripts'/name)
        (self.root/'.gitignore').write_text('dist/\n')
        (self.root/'README.md').write_text('Donet, синтетическая заметка 1.\n')
        subprocess.run(['git','init','-q',str(self.root)],check=True)
    def export(self, success=True):
        p=subprocess.run([sys.executable,'-B','Scripts/export-source.py'],cwd=self.root,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
        if success: self.assertEqual(p.returncode,0,p.stderr)
        else: self.assertNotEqual(p.returncode,0)
    def verify(self):
        memberlist,checksum,archive = (self.dist/n for n in NAMES)
        data=archive.read_bytes()
        self.assertEqual(checksum.read_text(),f'{sha256(data).hexdigest()}  {archive.name}\n')
        with zipfile.ZipFile(archive) as z:
            self.assertIsNone(z.testzip())
            members=z.namelist()
            self.assertEqual(len(members), len(set(members)))
            manifest=z.read('donet/SOURCE_MANIFEST.sha256')
            self.assertEqual(memberlist.read_bytes(),manifest)
            entries=[s.split('  ',1) for s in manifest.decode().splitlines()]
            self.assertEqual({'donet/'+name for _,name in entries}, set(members)-{'donet/SOURCE_MANIFEST.sha256'})
            for digest,name in entries:
                self.assertEqual(sha256(z.read('donet/'+name)).hexdigest(),digest)
        return data
    def test_initial_and_repeated_exports_have_current_companion_files(self):
        self.export(); first=self.verify()
        (self.root/'README.md').write_text('Второй вариант.\n')
        self.export(); self.assertNotEqual(first,self.verify())
        backups=list((self.dist/'Backups.noindex').glob('*.zip'))
        self.assertEqual(len(backups),1)
        self.assertEqual(backups[0].read_bytes(),first)
    def test_rejected_candidate_preserves_entire_previous_release(self):
        self.export()
        before=[(self.dist/n).read_bytes() for n in NAMES]
        (self.root/'Unexpected.txt').write_text('fixture')
        self.export(success=False)
        self.assertEqual(before,[(self.dist/n).read_bytes() for n in NAMES])
        self.verify()
    def test_generated_manifest_name_is_reserved(self):
        (self.root/'SOURCE_MANIFEST.sha256').write_text('fixture\n')
        self.export(success=False)
        self.assertFalse((self.dist/NAMES[-1]).exists())
    def test_promotion_failure_restores_previous_files(self):
        self.export(); before=[(self.dist/n).read_bytes() for n in NAMES]
        stage=self.dist/'test-stage'; stage.mkdir()
        paths=[stage/n for n in NAMES]
        for p in paths: p.write_text('next synthetic artifact')
        real_replace=os.replace
        def replace(source, target):
            if source == paths[-1]: raise OSError('simulated disk I/O failure')
            return real_replace(source,target)
        promote=runpy.run_path(str(SCRIPTS/'export-source.py'))['promote']
        with patch('os.replace',side_effect=replace),self.assertRaises(OSError):
            promote(paths,self.dist)
        self.assertEqual(before,[(self.dist/n).read_bytes() for n in NAMES])
        self.verify()

if __name__=='__main__': unittest.main()
