#!/usr/bin/env python3
"""Parallel compile: compile.py <objdir> <cc and flags...> -- <sources...>

Skips objects newer than their source and built with the same command (each object's command is recorded in
<obj>.cmd, so changing a flag such as -DMEM_HOST_BASE rebuilds). Prints the first failing command's output and exits
1 on any failure.
"""
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

objdir = Path(sys.argv[1])
sep = sys.argv.index("--")
cmd, srcs = sys.argv[2:sep], sys.argv[sep + 1:]
objdir.mkdir(parents=True, exist_ok=True)
cmdline = "\0".join(cmd)


def one(src):
    s = Path(src)
    o = objdir / (s.stem + ".o")
    stamp = objdir / (s.stem + ".o.cmd")
    if (o.exists() and o.stat().st_mtime > s.stat().st_mtime and stamp.exists()
            and stamp.read_text() == cmdline):
        return None
    r = subprocess.run([*cmd, str(s), "-o", str(o)], capture_output=True, text=True)
    if r.returncode:
        o.unlink(missing_ok=True)
        stamp.unlink(missing_ok=True)
        return f"FAILED: {src}\n{r.stderr[-4000:]}"
    stamp.write_text(cmdline)
    return None


with ThreadPoolExecutor(os.cpu_count()) as ex:
    errs = [e for e in ex.map(one, srcs) if e]
for e in errs[:5]:
    print(e)
sys.exit(1 if errs else 0)
