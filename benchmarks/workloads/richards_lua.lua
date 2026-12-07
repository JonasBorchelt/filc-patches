-- SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
-- Group 6 (interpreters/lua): wrapper running pinned upstream richards.lua
--
-- Upstream richards.lua exits 1 when results ~= "correct" and prints nothing
-- when tracing == false. Executing the unmodified pinned script via dofile
-- preserves the exact upstream workload while emitting a deterministic stdout
-- line on success for Fil-C vs. host-clang parity checks.

local script = arg[1]
if not script or script == "" then
  io.stderr:write("usage: richards_lua.lua <path-to-upstream-richards.lua>\n")
  os.exit(2)
end

dofile(script)
print("RESULT lua_richards OK")
