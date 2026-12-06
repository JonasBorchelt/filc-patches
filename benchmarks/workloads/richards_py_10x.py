# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
# Group 6 (interpreters/python): wrapper running pinned upstream richards.py 10x
import os
import sys

if len(sys.argv) != 2:
    sys.stderr.write("usage: richards_py_10x.py <benchmarkData_dir>\n")
    sys.exit(2)

sys.path.insert(0, os.path.abspath(sys.argv[1]))
import richards

for _ in range(10):
    rc = richards.bench()
    assert rc == 0, f"richards failed: rc={rc}"
print("RESULT python_richards_10x OK")
