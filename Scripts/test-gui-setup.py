#!/usr/bin/env python3
"""Packaged helper acceptance tests. No downloads (kernel-enforced) or personal files."""
import hashlib, os, shutil, subprocess, tempfile, unittest
from pathlib import Path
ROOT=Path(__file__).resolve().parent.parent

class SetupTests(unittest.TestCase):
    def setUp(self):
        self.d=tempfile.TemporaryDirectory(prefix='Donet-setup-test-')
        self.addCleanup(self.d.cleanup)
        self.base=Path(self.d.name).resolve()
        self.root=self.base/'profile'
        self.flag=self.base/'stage';self.flag.touch()
        self.helper=self.base/'install.sh';shutil.copy2(ROOT/'Scripts/gui-setup-mlx.sh',self.helper)
        self.model=self.root/'Models/Donet-Qwen35-Q6-76fe4065'
        self.stage=self.root/'Setup/model-76fe4065'
        self.small=b'synthetic-only'
        digest=hashlib.sha256(self.small).hexdigest()
        (self.base/'qwen35-q6-manifest.txt').write_text(f'{digest} {len(self.small)} config.json\n')
    def invoke(self,*argv):
        return subprocess.run(['/usr/bin/sandbox-exec','-p','(version 1)(allow default)(deny network*)','/bin/zsh','-f',str(self.helper),*map(str,argv)],stdout=subprocess.DEVNULL,stderr=subprocess.PIPE,timeout=10)
    def model_run(self):return self.invoke('--model','--confirmed',self.root,self.flag)
    def test_no_consent_makes_no_files(self):
        self.assertEqual(self.invoke('--model').returncode,2)
        self.assertFalse(self.root.exists())
    def test_partial_verified_promotes_and_reopens_offline(self):
        self.stage.mkdir(parents=True)
        (self.stage/'config.json.part').write_bytes(self.small)
        for _ in range(2):
            res=self.model_run();self.assertEqual(res.returncode,0,res.stderr.decode());self.assertEqual(self.flag.read_text().strip(),'ready')
            self.assertEqual((self.model/'config.json').read_bytes(),self.small)
    def test_bad_partial_never_promotes(self):
        self.stage.mkdir(parents=True);(self.stage/'config.json.part').write_bytes(b'x'*len(self.small))
        self.assertNotEqual(self.model_run().returncode,0);self.assertFalse(self.model.exists());self.assertEqual(self.flag.read_text().strip(),'connection')
    def test_existing_wrong_files_preserved(self):
        self.model.mkdir(parents=True);(self.model/'config.json').write_bytes(b'mine')
        self.assertNotEqual(self.model_run().returncode,0);self.assertEqual((self.model/'config.json').read_bytes(),b'mine');self.assertEqual(self.flag.read_text().strip(),'occupied')
    def test_symlink_parent_stops_before_side_effects(self):
        other=self.base/'other';other.mkdir()
        self.root.symlink_to(other,target_is_directory=True)
        self.assertNotEqual(self.model_run().returncode,0);self.assertFalse(list(other.iterdir()))
    def test_unsafe_member_never_written(self):
        other=self.base/'keep';other.write_bytes(b"mine")
        self.stage.mkdir(parents=True);(self.stage/'config.json.part').symlink_to(other)
        self.assertNotEqual(self.model_run().returncode,0);self.assertEqual(other.read_bytes(),b'mine');self.assertFalse(self.model.exists())
    def test_runtime_does_not_adopt_unowned_environment(self):
        runtime=self.root/'Runtime/donet-mlx-086';runtime.mkdir(parents=True);(runtime/'mine').write_bytes(b'keep')
        res=self.invoke('--runtime','--confirmed',self.root,self.flag);self.assertNotEqual(res.returncode,0);self.assertEqual(self.flag.read_text().strip(),'occupied');self.assertEqual((runtime/'mine').read_bytes(),b'keep')
if __name__=='__main__': unittest.main()
