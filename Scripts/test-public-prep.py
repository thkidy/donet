#!/usr/bin/env python3
"""Public release packaging regressions using only synthetic files and local tools."""
import os, shutil, stat, subprocess, sys, tempfile, unittest, zipfile
from pathlib import Path
S = Path(__file__).resolve().parent
class PublicPrepTests(unittest.TestCase):
    def setUp(self):
        t=tempfile.TemporaryDirectory(); self.addCleanup(t.cleanup)
        self.tmp=Path(t.name);self.src=self.tmp/'src'; (self.src/'Scripts').mkdir(parents=True)
        for n in ('prepare-github.py','audit-public-source.py'):
            shutil.copyfile(S/n,self.src/'Scripts'/n)
        self.names=['README.md','Scripts/audit-public-source.py','Scripts/github-files.txt','Scripts/prepare-github.py']
        (self.src/'README.md').write_text('Synthetic test source.\n')
        (self.src/'Scripts/prepare-github.py').chmod(0o755)
        self.manifest=self.src/'Scripts/github-files.txt';self.list(self.names)
    def list(self,names): self.manifest.write_text('\n'.join(names)+'\n')
    def runprep(self,name,ok=True):
        res=subprocess.run([sys.executable,'-B',self.src/'Scripts/prepare-github.py',self.tmp/name],capture_output=True,text=True)
        if ok:self.assertEqual(res.returncode,0,res.stderr)
        else:self.assertNotEqual(res.returncode,0)
        return self.tmp/name
    def test_deterministic_no_history_keeps_exec(self):
        (self.src/'PROGRESS.md').write_text('Excluded internal ledger.')
        (self.src/'.private').write_text('Not listed.')
        first=self.runprep('one')
        os.utime(self.src/'README.md',(1750000000,1750000000))
        second=self.runprep('two')
        self.assertEqual((first/'donet-github-source.zip').read_bytes(),(second/'donet-github-source.zip').read_bytes())
        with zipfile.ZipFile(first/'donet-github-source.zip') as z:
            self.assertEqual(z.namelist(),['Donet/'+s for s in self.names])
            self.assertEqual(stat.S_IMODE(z.getinfo('Donet/Scripts/prepare-github.py').external_attr>>16),0o755)
    def test_preexisting_output_not_touched(self):
        t=self.tmp/'used';t.mkdir();(t/'keep').write_text('original')
        self.runprep('used',False);self.assertEqual(list(t.iterdir()),[t/'keep'])
    def test_rejects_missing_member_no_partial_output(self):
        self.list(sorted(self.names+['LICENSE']));self.assertFalse(self.runprep('bad',False).exists())
    def test_rejects_symlink_or_duplicate_or_outside(self):
        p=self.src/'README.md';p.unlink();p.symlink_to(self.manifest);self.assertFalse(self.runprep('bad',False).exists())
        self.list(self.names+self.names[:1]);self.assertFalse(self.runprep('bad',False).exists())
        self.list(sorted(self.names+['../file']));self.assertFalse(self.runprep('bad',False).exists())
if __name__=='__main__':unittest.main()
