#!/usr/bin/env python3
"""Check that the packaged MLX setup and Swift app agree, using only synthetic HOME folders."""
from pathlib import Path
import os, platform, subprocess, tempfile, unittest

ROOT = Path(__file__).resolve().parents[1]

class ProfileSelectionTests(unittest.TestCase):
    @unittest.skipUnless(platform.machine()=="arm64","MLX setup requires Apple Silicon")
    def test_cli_first_run_and_reuse_with_offline_uv_stub(self):
        # Exercise the actual packaged installer, not a reimplemented command.
        # A local executable records venv/sync calls; no Python/model download.
        with tempfile.TemporaryDirectory(prefix="donet-setup-qa-") as tmp:
            tmp=Path(tmp)
            home=tmp/'home'; home.mkdir()
            tools=tmp/'tools'; tools.mkdir()
            trace=tmp/'trace'
            uv=tools/'uv'
            uv.write_text('#!/bin/sh\nprintf "%s\\n" "$1" >> "$DONET_QA_TRACE"\n'
                          'case "$1" in\n'
                          'venv) test "$2" = --python && test "$3" = 3.12 && '
                          'mkdir -p "$4/bin" && touch "$4/bin/python" && chmod +x "$4/bin/python";;\n'
                          'pip) test "$2" = sync && test "$3" = --python && test -x "$4" && '
                          'test "$5" = requirements-mlx.lock && test -f "$5";;\n'
                          '*) exit 1;;\nesac\n')
            uv.chmod(0o755)
            env={'HOME':str(home),'PATH':f'{tools}:/usr/bin:/bin','DONET_QA_TRACE':str(trace)}
            setup=str(ROOT/'Scripts/install-mlx-runtime.sh')
            # No opt-in: no calls, profile creation, or network.
            result=subprocess.run([setup],env=env,capture_output=True,text=True)
            self.assertEqual(result.returncode,2)
            self.assertFalse(trace.exists())
            self.assertFalse((home/'Library').exists())
            for _ in range(2):
                result=subprocess.run([setup,'--confirm-install'],env=env,capture_output=True,text=True)
                self.assertEqual(result.returncode,0,result.stderr)
            self.assertEqual(trace.read_text().splitlines(),['venv','pip','pip'])
            self.assertTrue((home/'Library/Application Support/Donet/Runtime/mlx-qwen35/venv/bin/python').is_file())
            self.assertFalse((home/'Library/Application Support/Donet/Models').exists())

    def test_setup_and_native_app_agree_without_touching_profiles(self):
        with tempfile.TemporaryDirectory(prefix="donet-profile-qa-") as tmp:
            temp=Path(tmp)
            main=temp/'main.swift'
            main.write_text("import Foundation\nlet base=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)\nprint(DonetStorage.root(in:base).path)\n")
            probe=temp/'probe'
            subprocess.run(["/usr/bin/swiftc",str(ROOT/"Sources/AuraAI/DonetStorage.swift"),str(main),"-o",str(probe)],check=True)
            cases=[
                ("none",None,"Donet"),("agent-v1.json","file","AURA"),
                ("archive.sqlite","directory","Donet"),("Models","file","Donet"),
                ("Models","directory","AURA"),("archive.sqlite","file","AURA"),
                ("Runtime","directory","AURA"),("spending-v1.json","file","AURA"),
                ("note.txt","file","Donet"),("agent-v1.json","symlink","Donet"),
            ]
            for idx,(name,kind,chosen) in enumerate(cases):
                with self.subTest(marker=name,type=kind):
                    home=temp/str(idx)
                    base=home/'Library/Application Support'
                    legacy=base/'AURA'
                    legacy.mkdir(parents=True)
                    marker=legacy/name
                    if kind=="file": marker.write_text("synthetic fixture")
                    elif kind=="directory": marker.mkdir()
                    elif kind=="symlink":
                        target=home/'fixture.json'; target.touch(); marker.symlink_to(target)
                    before=sorted(home.rglob("*"))
                    expected=str(base/chosen)
                    cmd=[str(ROOT/'Scripts/install-mlx-runtime.sh'),'--print-profile-root']
                    setup=subprocess.check_output(cmd,env=dict(os.environ,HOME=str(home)),text=True)
                    native=subprocess.check_output([str(probe),str(base)],text=True)
                    self.assertEqual(setup.rstrip("\n"),expected)
                    self.assertEqual(native.rstrip("\n"),expected)
                    self.assertEqual(sorted(home.rglob("*")),before)

if __name__=="__main__": unittest.main()
