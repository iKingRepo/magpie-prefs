#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
用 Git Data API 一次性提交多个文件（单个 commit，不产生多次触发）。

之前的做法是 contents API 逐个 put，每个文件一个 commit，
配合 on: push 就会产生 N 个 workflow run，把 macOS runner 队列打满。
现在 workflow 已改成仅 workflow_dispatch，本脚本也不会再触发构建。

用法:
    python3 gh_commit.py --message "A6: ..." \
        Preferences/control Preferences/Makefile ... [--delete 路径 ...]
"""
import os
import sys
import json
import base64
import argparse
import urllib.request
import urllib.error

TOKEN_ENV = "GITHUB_TOKEN_1"
REPO = "iKingRepo/magpie-prefs"
BRANCH = "main"
ROOT = os.path.dirname(os.path.abspath(__file__))


def api(url, method="GET", body=None):
    data = json.dumps(body).encode() if body is not None else None
    r = urllib.request.Request(url, data=data, method=method)
    r.add_header("Authorization", "Bearer " + os.environ[TOKEN_ENV])
    r.add_header("User-Agent", "magpie-prefs")
    r.add_header("Accept", "application/vnd.github+json")
    if data is not None:
        r.add_header("Content-Type", "application/json")
    try:
        raw = urllib.request.urlopen(r, timeout=120).read()
        return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        print("HTTP %s %s\n%s" % (e.code, url, e.read().decode("utf-8", "replace")[:800]),
              file=sys.stderr)
        raise


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--message", required=True)
    ap.add_argument("files", nargs="*", help="要提交的本地文件（相对仓库根）")
    ap.add_argument("--delete", nargs="*", default=[], help="要删除的仓库路径")
    a = ap.parse_args()

    if not a.files and not a.delete:
        print("没有要提交的内容")
        return

    base = "https://api.github.com/repos/" + REPO

    # 1. 当前分支 head
    ref = api("%s/git/ref/heads/%s" % (base, BRANCH))
    head_sha = ref["object"]["sha"]
    head_commit = api("%s/git/commits/%s" % (base, head_sha))
    base_tree = head_commit["tree"]["sha"]
    print("head: %s" % head_sha[:12])

    # 2. 为每个文件创建 blob
    entries = []
    for rel in a.files:
        local = os.path.join(ROOT, rel)
        if not os.path.isfile(local):
            print("跳过（本地不存在）: %s" % rel, file=sys.stderr)
            continue
        data = open(local, "rb").read()
        blob = api("%s/git/blobs" % base, "POST", {
            "content": base64.b64encode(data).decode(),
            "encoding": "base64",
        })
        mode = "100755" if (os.stat(local).st_mode & 0o111) else "100644"
        entries.append({"path": rel, "mode": mode, "type": "blob", "sha": blob["sha"]})
        print("  blob %-58s %s %s" % (rel, blob["sha"][:10], mode))

    # 3. 删除项：GitHub tree API 不接受 sha=null，改为不带 sha 的条目
    for rel in a.delete:
        entries.append({"path": rel, "mode": "100644", "type": "blob"})
        print("  del  %s" % rel)

    # 4. 新 tree
    tree = api("%s/git/trees" % base, "POST", {"base_tree": base_tree, "tree": entries})
    print("tree: %s (%d 项)" % (tree["sha"][:12], len(entries)))

    # 5. commit
    commit = api("%s/git/commits" % base, "POST", {
        "message": a.message, "tree": tree["sha"], "parents": [head_sha],
    })
    print("commit: %s" % commit["sha"][:12])

    # 6. 移动分支
    api("%s/git/refs/heads/%s" % (base, BRANCH), "PATCH", {"sha": commit["sha"]})
    print("已推送到 %s: %s" % (BRANCH, commit["sha"]))
    print("（workflow 已改为仅 workflow_dispatch，本次推送不会触发构建）")


if __name__ == "__main__":
    main()
