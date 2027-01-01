import struct
d=open('payload/libHeiTaoA.dylib','rb').read()
cpu, sub = struct.unpack('<II', d[4:12])
print('cputype/sub', hex(cpu), hex(sub))
load=[0x100000c,0x1000009,0x0100000c,0x01000009]
print({0x100000c:'arm64',0x1000009:'arm64e',0x0100000c:'arm64_32'}.get(cpu,'?'))
