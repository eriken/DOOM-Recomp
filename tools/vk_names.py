#!/usr/bin/env python3
"""Regenerate src/render/rn_vk_names.h: every Vulkan command name in the exe. Usage: vk_names.py game.exe out.h"""
import re, sys
data = open(sys.argv[1], 'rb').read()
fns = sorted(set(m.decode() for m in re.findall(rb'\x00(vk[A-Z][A-Za-z0-9]+)\x00', data)))
with open(sys.argv[2], 'w') as f:
    f.write("// Every Vulkan command name DOOMx64vk.exe contains (imported or loaded through vkGet*ProcAddr), as an\n"
            "// X-macro: X(name). Used by rn_trap.c to give each command its own trap. Regenerate with tools/vk_names.py.\n")
    for n in fns: f.write("X(%s)\n" % n)
print(len(fns))
