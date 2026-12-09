#!/usr/bin/env python3
"""纯 Python 解析 .deb，不依赖 dpkg-deb（macOS runner 上没有）。

.deb 是 ar 归档：
  !<arch>\\n
  <60 字节头><数据>（2 字节对齐）
成员名形如 control.tar.gz / data.tar.xz / debian-binary。

用法：
  deb_inspect.py list  <deb>            # 列出 data 内所有路径
  deb_inspect.py control <deb>          # 打印 control 文件内容
  deb_inspect.py scripts <deb>          # 列出 control 脚本名
  deb_inspect.py cat <deb> <name>       # 打印 control 包内某文件
"""
import sys
import io
import tarfile
import lzma
import gzip
import bz2


def ar_members(path):
    """解析 ar 归档，返回 [(name, bytes), ...]"""
    with open(path, 'rb') as f:
        magic = f.read(8)
        if magic != b'!<arch>\n':
            raise SystemExit('不是 ar 归档: %r' % magic)
        out = []
        while True:
            hdr = f.read(60)
            if len(hdr) < 60:
                break
            name = hdr[0:16].decode('ascii', 'replace').strip()
            size = int(hdr[48:58].decode('ascii').strip() or 0)
            data = f.read(size)
            if size % 2 == 1:          # 成员按 2 字节对齐
                f.read(1)
            # GNU ar 用 "name/" 结尾，长名用 "//" 表
            if name.endswith('/'):
                name = name[:-1]
            out.append((name, data))
        return out


def open_tar(name, data):
    """按扩展名选择解压器，返回 tarfile 对象"""
    if name.endswith('.tar.gz') or name.endswith('.tgz'):
        return tarfile.open(fileobj=io.BytesIO(gzip.decompress(data)), mode='r:')
    if name.endswith('.tar.xz'):
        return tarfile.open(fileobj=io.BytesIO(lzma.decompress(data)), mode='r:')
    if name.endswith('.tar.lzma'):
        # 老式 .lzma（非 xz 容器）：lzma 模块用 FORMAT_ALONE 解
        return tarfile.open(
            fileobj=io.BytesIO(
                lzma.decompress(data, format=lzma.FORMAT_ALONE)),
            mode='r:')
    if name.endswith('.tar.bz2'):
        return tarfile.open(fileobj=io.BytesIO(bz2.decompress(data)), mode='r:')
    if name.endswith('.tar.zst'):
        try:
            import zstandard
        except ImportError:
            raise SystemExit('需要 zstandard 包来解 .tar.zst')
        return tarfile.open(
            fileobj=io.BytesIO(zstandard.ZstdDecompressor().decompress(data)),
            mode='r:')
    if name.endswith('.tar'):
        return tarfile.open(fileobj=io.BytesIO(data), mode='r:')
    raise SystemExit('未知成员类型: %s' % name)


def find_member(members, prefix):
    for name, data in members:
        if name.startswith(prefix):
            return name, data
    raise SystemExit('找不到 %s.* 成员' % prefix)


def cmd_list(deb):
    members = ar_members(deb)
    _, data = find_member(members, 'data.tar')
    tf = open_tar(_, data)
    for m in tf.getmembers():
        print(m.name.lstrip('./'))
    return 0


def cmd_control(deb):
    members = ar_members(deb)
    name, data = find_member(members, 'control.tar')
    tf = open_tar(name, data)
    for m in tf.getmembers():
        if m.name.lstrip('./') == 'control':
            print(tf.extractfile(m).read().decode('utf-8', 'replace'))
            return 0
    raise SystemExit('control 文件缺失')


def cmd_scripts(deb):
    members = ar_members(deb)
    name, data = find_member(members, 'control.tar')
    tf = open_tar(name, data)
    for m in tf.getmembers():
        n = m.name.lstrip('./')
        if n and n != 'control' and n != '.' and m.isfile():
            print(n)
    return 0


def cmd_cat(deb, target):
    members = ar_members(deb)
    name, data = find_member(members, 'control.tar')
    tf = open_tar(name, data)
    for m in tf.getmembers():
        if m.name.lstrip('./') == target:
            sys.stdout.write(tf.extractfile(m).read().decode('utf-8', 'replace'))
            return 0
    raise SystemExit('找不到 %s' % target)


def main():
    if len(sys.argv) < 3:
        raise SystemExit(__doc__)
    action, deb = sys.argv[1], sys.argv[2]
    if action == 'list':
        return cmd_list(deb)
    if action == 'control':
        return cmd_control(deb)
    if action == 'scripts':
        return cmd_scripts(deb)
    if action == 'cat' and len(sys.argv) >= 4:
        return cmd_cat(deb, sys.argv[3])
    raise SystemExit(__doc__)


if __name__ == '__main__':
    sys.exit(main())
