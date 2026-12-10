#!/usr/bin/env python3
"""本地复刻 CI 的 deb 断言逻辑（纯 Python，无 shell 管道）。

用法：
  python3 tools/verify_deb.py <deb路径> [--expect-root-plist]

退出码 0 = 全过；非 0 = 有断言失败。
"""
import sys
import os

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import deb_inspect as D


# 断言 A：面板本体必须在
REQUIRED = [
    'var/jb/Library/PreferenceBundles/MagpiePrefs.bundle/MagpiePrefs',
    'var/jb/Library/PreferenceBundles/MagpiePrefs.bundle/Info.plist',
    'var/jb/Library/PreferenceLoader/Preferences/Magpie.plist',
]
# 新版还必须带 Root.plist（specifiers 主体）
REQUIRED_STRICT = REQUIRED + [
    'var/jb/Library/PreferenceBundles/MagpiePrefs.bundle/Root.plist',
]

# engine 包必须包含的资源
ENGINE_REQUIRED = [
    'var/jb/Library/LaunchDaemons/com.ikingrepo.magpie.plist',
    'var/jb/usr/share/magpie/etc/proxy.py',
    'var/jb/usr/share/magpie/etc/shim.mjs',
    'var/jb/usr/share/magpie/etc/magpie-add.mjs',
    'var/jb/usr/share/magpie/etc/magpie-start',
    'var/jb/usr/share/magpie/bin/magpie',
    'var/jb/usr/share/magpie/bin/bunshim',
    'var/jb/usr/share/magpie/bin/jitrun',
]
# engine 包不得包含面板本体
ENGINE_FORBIDDEN = [
    'var/jb/Library/PreferenceBundles/MagpiePrefs.bundle/MagpiePrefs',
    'var/jb/Library/PreferenceLoader/Preferences/Magpie.plist',
]

# 断言 B：不得包含引擎侧资源（归 com.ikingrepo.magpie.engine）
FORBIDDEN = [
    'var/jb/Library/LaunchDaemons/com.ikingrepo.magpie.plist',
    'var/jb/usr/share/magpie/etc/proxy.py',
    'var/jb/usr/share/magpie/etc/shim.mjs',
    'var/jb/usr/share/magpie/etc/magpie-add.mjs',
    'var/jb/usr/share/magpie/etc/magpie-start',
    'var/jb/usr/share/magpie/bin/magpie',
    # 面板 bundle 内也不得混入引擎运行时（2026-12-10 重构门禁）
    'var/jb/Library/PreferenceBundles/MagpiePrefs.bundle/magpie-start',
    'var/jb/Library/PreferenceBundles/MagpiePrefs.bundle/proxy.py',
    'var/jb/Library/PreferenceBundles/MagpiePrefs.bundle/shim.mjs',
    'var/jb/Library/PreferenceBundles/MagpiePrefs.bundle/magpie-add.mjs',
]


def payload_set(deb):
    """返回 data 包内所有路径集合（去 ./ 前缀）"""
    members = D.ar_members(deb)
    name, data = D.find_member(members, 'data.tar')
    tf = D.open_tar(name, data)
    out = set()
    for m in tf.getmembers():
        out.add(m.name.lstrip('./'))
    return out


def control_text(deb):
    members = D.ar_members(deb)
    name, data = D.find_member(members, 'control.tar')
    tf = D.open_tar(name, data)
    for m in tf.getmembers():
        if m.name.lstrip('./') == 'control':
            return tf.extractfile(m).read().decode('utf-8', 'replace')
    raise SystemExit('control 文件缺失')


def control_script(deb, target):
    """取 control 包内某个脚本内容，不存在返回 None"""
    members = D.ar_members(deb)
    name, data = D.find_member(members, 'control.tar')
    tf = D.open_tar(name, data)
    for m in tf.getmembers():
        if m.name.lstrip('./') == target:
            return tf.extractfile(m).read().decode('utf-8', 'replace')
    return None


def depends_line(control_text):
    """只取 Depends: 续行拼成的依赖串（control 支持以空格缩进的续行）"""
    out = []
    grabbing = False
    for line in control_text.split('\n'):
        if line.startswith('Depends:'):
            out.append(line[len('Depends:'):].strip())
            grabbing = True
        elif grabbing and line[:1] in (' ', '\t') and line.strip():
            out.append(line.strip())
        elif grabbing:
            break
    return ' '.join(out)


def has_set_e(text):
    """是否用了 set -e（含 set -eu / set -euxo pipefail）"""
    for line in text.split('\n'):
        t = line.strip()
        if t.startswith('#') or not t.startswith('set'):
            continue
        # set 后面跟带 e 的短选项
        rest = t[3:].strip()
        if rest.startswith('-') and not rest.startswith('--'):
            flags = rest.split()[0][1:]
            if 'e' in flags:
                return True
        if rest.startswith('-o errexit') or rest.startswith('-o  errexit'):
            return True
    return False


def main():
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    deb = sys.argv[1]
    strict = '--expect-root-plist' in sys.argv
    kind = 'engine' if '--kind=engine' in sys.argv else 'prefs'
    global REQUIRED, FORBIDDEN
    if kind == 'engine':
        REQUIRED, FORBIDDEN = ENGINE_REQUIRED, ENGINE_FORBIDDEN
        strict = False

    fails = []
    print('deb: %s' % deb)
    print('size: %d bytes' % os.path.getsize(deb))

    payload = payload_set(deb)
    print('payload entries: %d' % len(payload))

    # --- 断言 A ---
    print('\n[断言A] 面板本体必须存在')
    need = REQUIRED_STRICT if strict else REQUIRED
    for f in need:
        if f in payload:
            print('  OK   %s' % f)
        else:
            print('  MISS %s' % f)
            fails.append('MISSING %s' % f)

    # --- 断言 B ---
    print('\n[断言B] 不得包含引擎侧资源')
    for f in FORBIDDEN:
        if f in payload:
            print('  CONFLICT %s' % f)
            fails.append('CONFLICT %s' % f)
        else:
            print('  OK(不含) %s' % f)

    # --- 断言 C ---
    ctl = control_text(deb)
    if kind == 'engine':
        print('\n[断言C] engine control 必须依赖 python3 与 node')
        dep = depends_line(ctl)
        if 'python3' in dep:
            print('  OK python3')
        else:
            print('  MISSING python3')
            fails.append('MISSING python3 dependency')
        if 'nodejs' in dep:
            print('  OK nodejs')
        else:
            print('  MISSING nodejs')
            fails.append('MISSING nodejs dependency')
        # 不得反向依赖面板
        if 'com.ikingrepo.magpie.prefs' in dep:
            print('  ERROR engine 不应依赖面板包')
            fails.append('engine 反向依赖面板')
        else:
            print('  OK(不依赖面板)')
    else:
        print('\n[断言C] control 必须依赖 com.ikingrepo.magpie.engine')
        if 'com.ikingrepo.magpie.engine' in depends_line(ctl):
            print('  OK')
        else:
            print('  MISSING dependency')
            fails.append('MISSING dependency on engine')

    # --- 断言 D ---
    print('\n[断言D] 控制脚本不得 set -e / 不得硬编码 .jbroot')
    for s in ('postinst', 'prerm'):
        txt = control_script(deb, s)
        if txt is None:
            print('  %s: 不存在（跳过）' % s)
            continue
        if has_set_e(txt):
            print('  %s: 使用了 set -e  ❌' % s)
            fails.append('%s 使用 set -e' % s)
        else:
            print('  %s: 无 set -e  OK' % s)
        if '.jbroot-' in txt:
            print('  %s: 含硬编码 .jbroot  ❌' % s)
            fails.append('%s 硬编码 .jbroot' % s)
        else:
            print('  %s: 无 .jbroot 硬编码  OK' % s)

    # --- 断言 E ---
    print('\n[断言E] 归档布局必须全部 var/jb 开头（rootless scheme）')
    bad = [p for p in payload
           if p and p not in ('var', 'var/jb') and not p.startswith('var/')]
    if bad:
        print('  非 var/ 开头: %s' % bad[:8])
        fails.append('归档布局异常 %d 项' % len(bad))
    else:
        print('  OK（%d 项全部在 var/ 下）' % len(payload))

    # --- 结论 ---
    print('\n' + '=' * 50)
    if fails:
        print('失败 %d 项：' % len(fails))
        for f in fails:
            print('  - %s' % f)
        return 1
    print('全部断言通过 ✅')
    return 0


if __name__ == '__main__':
    sys.exit(main())
