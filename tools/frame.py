import sys

msg = open(sys.argv[1], "rb").read()
n = len(msg)
out = bytearray()
while True:
    b = n & 0x7F
    n >>= 7
    if n == 0:
        out.append(b)
        break
    out.append(b | 0x80)
out += msg
open(sys.argv[2], "wb").write(bytes(out))
