#!/usr/bin/env python3
"""Conservative publish-candidate check. Never prints candidate secret content."""
from pathlib import Path
import re, subprocess, sys

ROOT = Path(__file__).resolve().parents[1]
TOP = {'.gitignore','AGENTS.md','ARCHITECTURE.md','CHANGELOG.md','DECISIONS.md','PROGRESS.md','Package.swift','README.md','ROADMAP.md','RELEASE.md','THIRD_PARTY_NOTICES.md','LICENSE','CONTRIBUTING.md','SECURITY.md'}
GITHUB = {'.github/workflows/ci.yml','.github/ISSUE_TEMPLATE/bug_report.yml','.github/ISSUE_TEMPLATE/feature_request.yml','.github/ISSUE_TEMPLATE/config.yml','.github/pull_request_template.md'}
TREES = {'Docs','Resources','Scripts','Sources','Tests'}
TEXT = {'.md','.swift','.py','.sh','.lock','.plist','.txt','.h','.c','.json','.yml','.yaml','.toml','.sha256'}
BINARY = {'.icns','.png'}
FORBIDDEN = re.compile(r'(?i)(?:^\.env(?:\.|$)|^id_(?:rsa|ed25519|ecdsa)|^credentials?\b|\.(?:p12|pfx|pem|key|mobileprovision|cer|db|db-wal|sqlite\d?|sqlite-wal|safetensors|gguf|bin|pt|pth|onnx|npz|dmg|zip|log)$)')
RULES = {
    'possible API token': r'(?<![\w-])(?:sk-[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{28,}|github_pat_[A-Za-z0-9_]{25,}|xox[baprs]-[A-Za-z0-9-]{15,}|AKIA[0-9A-Z]{16})(?![\w-])',
    'possible private key': r'-----BEGIN (?:RSA |OPENSSH |EC |DSA |ENCRYPTED )?PRIVATE KEY-----',
    'possible credential literal': r'(?i)\b(?:api[_-]?key|access[_-]?token|password|secret|client_secret)\s*[:=]\s*["\x27][A-Za-z0-9_./+\-=]{18,}["\x27]',
    'private conversation link': r'https://chatgpt\.com/(?:s|c)/[A-Za-z0-9_-]{12,}',
    'personal absolute home path': r'/Users/(?!example(?:/|\b)|test(?:/|\b)|alice(?:/|\b)|USER(?:/|\b)|path(?:/|\b)|<|\*|\$|\.)([A-Za-z][A-Za-z0-9_.-]{1,30})(?:/|\b)',
    'local development home path': r'/home/(?!example(?:/|\b)|test(?:/|\b)|alice(?:/|\b)|USER(?:/|\b)|<|\*)[A-Za-z][A-Za-z0-9_.-]{1,30}(?:/|\b)',
}
COMPILED={k: re.compile(v) for k,v in RULES.items()}

MAX_BYTES = 5 * 1024 * 1024

def paths():
    data=subprocess.check_output(['git','ls-files','-z','--cached','--others','--exclude-standard'],cwd=ROOT)
    return sorted(set(Path(x.decode('utf-8','strict')) for x in data.split(b'\0') if x))

def candidate(rel):
    """Validate the exact bytes the exporter will write, not an earlier read."""
    path = ROOT / rel
    if rel.is_absolute() or '..' in rel.parts or not rel.parts or any(ord(c) < 32 or c == '\\' for c in str(rel)):
        raise ValueError('unsafe path')
    if not (rel.name in TOP and len(rel.parts)==1 or len(rel.parts)>1 and rel.parts[0] in TREES or str(rel) in GITHUB):
        raise ValueError('outside explicit source allowlist')
    if any(FORBIDDEN.search(part) for part in rel.parts) or any((ROOT/Path(*rel.parts[:i])).is_symlink() for i in range(1,len(rel.parts)+1)):
        raise ValueError('credential/artifact filename or symlink')
    if not path.is_file(): raise ValueError('not a regular file')
    with path.open('rb') as f: data=f.read(MAX_BYTES+1)
    if len(data)>MAX_BYTES: raise ValueError('larger than source threshold')
    if path.suffix not in BINARY:
        if path.suffix not in TEXT and rel.name not in {'.gitignore','LICENSE'}:
            raise ValueError('unexpected file format')
        try: contents=data.decode('utf-8')
        except UnicodeError: raise ValueError('unexpected non-text content') from None
        for line_no,line in enumerate(contents.splitlines(),1):
            for label,pattern in COMPILED.items():
                if pattern.search(line): raise ValueError(f'line {line_no}: {label}')
    return data

def main():
    problems=[]; total=0; checked=0
    for rel in paths():
        checked+=1
        try: total+=len(candidate(rel))
        except (ValueError, OSError) as e: problems.append((str(rel),str(e)))
    for where,label in problems: print(f'{where}: {label}',file=sys.stderr)
    print(f'Publish candidates checked: {checked}; total bytes: {total}; flagged locations: {len(problems)}')
    print('No candidate contents, token values or credentials printed. Manual review still required.')
    return 1 if problems else 0

if __name__=='__main__': sys.exit(main())
