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


# 断言 A：面板本体必须在（路径用「相对安装根」书写，运行时按实际布局加前缀）
#
# 三种 Theos scheme 的归档布局完全不同：
#   rootless : var/jb/Library/...        （固定 /var/jb 前缀）
#   roothide : Library/...              （无前缀，roothide 自己就是隐根）
#   rootful  : Library/...
# 旧脚本硬编码 var/jb/，改用 roothide scheme 后全部断言 MISS —— 那是脚本问题不是包问题。
REQUIRED_REL = [
    'Library/PreferenceBundles/MagpiePrefs.bundle/MagpiePrefs',
    'Library/PreferenceBundles/MagpiePrefs.bundle/Info.plist',
    'Library/PreferenceLoader/Preferences/Magpie.plist',
]
# 新版还必须带 Root.plist（specifiers 主体）
REQUIRED_STRICT_REL = REQUIRED_REL + [
    'Library/PreferenceBundles/MagpiePrefs.bundle/Root.plist',
]

# engine 包必须包含的资源（相对安装根）
ENGINE_REQUIRED_REL = [
    'Library/LaunchDaemons/com.ikingrepo.magpie.plist',
    'usr/share/magpie/etc/proxy.py',
    'usr/share/magpie/etc/shim.mjs',
    'usr/share/magpie/etc/magpie-add.mjs',
    'usr/share/magpie/etc/magpie-start',
    'usr/share/magpie/bin/magpie',
    'usr/share/magpie/bin/bunshim',
    'usr/share/magpie/bin/jitrun',
]
# engine 包不得包含面板本体（相对安装根）
ENGINE_FORBIDDEN_REL = [
    'Library/PreferenceBundles/MagpiePrefs.bundle/MagpiePrefs',
    'Library/PreferenceLoader/Preferences/Magpie.plist',
]

# 断言 B：不得包含引擎侧资源（归 com.ikingrepo.magpie.engine）（相对安装根）
FORBIDDEN_REL = [
    'Library/LaunchDaemons/com.ikingrepo.magpie.plist',
    'usr/share/magpie/etc/proxy.py',
    'usr/share/magpie/etc/shim.mjs',
    'usr/share/magpie/etc/magpie-add.mjs',
    'usr/share/magpie/etc/magpie-start',
    'usr/share/magpie/bin/magpie',
    # 面板 bundle 内也不得混入引擎运行时（2026-12-10 重构门禁）
    'Library/PreferenceBundles/MagpiePrefs.bundle/magpie-start',
    'Library/PreferenceBundles/MagpiePrefs.bundle/proxy.py',
    'Library/PreferenceBundles/MagpiePrefs.bundle/shim.mjs',
    'Library/PreferenceBundles/MagpiePrefs.bundle/magpie-add.mjs',
]


def detect_layout(payload):
    """按归档内容自动判定安装根前缀。

    返回 (prefix, scheme)：
      ('var/jb/', 'rootless')  —— 所有路径都在 var/jb 下
      ('',        'roothide'|'rootful') —— 路径直接挂在安装根下
    roothide 与 rootful 的归档布局一致（无前缀），区分只体现在 control/依赖上，
    所以这里合并处理；scheme 仅用于日志说明。
    """
    tops = {p.split('/')[0] for p in payload if p and '/' in p}
    if 'var' in tops:
        # 确认确实是 var/jb 布局（有 var/jb/ 开头的成员）
        if any(p.startswith('var/jb/') for p in payload):
            return 'var/jb/', 'rootless'
    return '', 'roothide'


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
    prefix, scheme = detect_layout(payload)
    print('payload entries: %d' % len(payload))
    print('layout: %s (prefix=%r)' % (scheme, prefix))

    # 按实际布局给断言路径加前缀
    if kind == 'engine':
        REQUIRED = [prefix + x for x in ENGINE_REQUIRED_REL]
        FORBIDDEN = [prefix + x for x in ENGINE_FORBIDDEN_REL]
    else:
        REQUIRED = [prefix + x for x in REQUIRED_REL]
        REQUIRED_STRICT = [prefix + x for x in REQUIRED_STRICT_REL]
        FORBIDDEN = [prefix + x for x in FORBIDDEN_REL]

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
    # 布局必须自洽：要么全在 var/jb/ 下（rootless），要么全在安装根下（roothide/rootful）。
    # 混着来才是异常（说明打包时两种 scheme 串了）。
    print('\n[断言E] 归档布局自洽（%s）' % scheme)
    if prefix:
        bad = [p for p in payload
               if p and p not in ('var', 'var/jb') and not p.startswith(prefix)]
        label = 'var/jb/ 前缀'
    else:
        bad = [p for p in payload if p.startswith('var/jb/')]
        label = '无前缀'
    if bad:
        print('  不符合 %s 的成员: %s' % (label, bad[:8]))
        fails.append('归档布局混杂 %d 项' % len(bad))
    else:
        print('  OK（%d 项布局自洽）' % len(payload))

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
