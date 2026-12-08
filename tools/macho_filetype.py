import struct, sys

def slices(d):
    magic = struct.unpack(">I", d[:4])[0]
    if magic == 0xcafebabe:
        n = struct.unpack(">I", d[4:8])[0]
        for i in range(n):
            off = struct.unpack(">I", d[8 + i * 20 + 8:8 + i * 20 + 12])[0]
            yield i, off
    else:
        yield 0, 0

def main(path):
    d = open(path, "rb").read()
    ok = True
    for i, off in slices(d):
        ft = struct.unpack("<I", d[off + 12:off + 16])[0]
        print("slice %d filetype=%d (%s)" % (i, ft, "DYLIB" if ft == 6 else "BUNDLE" if ft == 8 else "other"))
        if ft != 6:
            ok = False
    if not ok:
        print("FAIL: iOS 15+ 要求 MH_DYLIB(6)，BUNDLE(8) 会导致设置页空列表")
        sys.exit(1)
    print("OK: MH_DYLIB")

if __name__ == "__main__":
    main(sys.argv[1])
