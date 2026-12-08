#!/usr/bin/env python3
"""Dart 侧敏感性验证（v0.2.7）：把实现改回「bug 形态」，对应单测必须变红。

用法：python3 tool/dart_sensitivity_check.py
每项：cp 备份 → patch 成 bug 形态 → 跑指定单测（必须失败）→ 用备份还原。
全程不用 git checkout --。
"""
import os
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BACKUP = "/home/ubuntu/.hermes/cache/scratch/jiajia_backup_20261208"

CASES = [
    {
        "name": "updateColors 不写 mc ⇒ 「落库后 mc 更新」必红",
        "rel": "lib/features/floorplan/state/lib_models_store.dart",
        "old": "    list[idx] = list[idx].copyWith(color: color, mc: mc);",
        "new": "    list[idx] = list[idx].copyWith(color: color);",
        "test": "test/lib_models_test.dart",
        "plain": "updateColors",
    },
    {
        "name": "payloadForPlan 不带 mcv ⇒ 「mcv 随 mc 变」必红",
        "rel": "lib/features/floorplan/state/lib_models_store.dart",
        "old": "        'mcv': _colorVersionOf(m),",
        "new": "        // 'mcv': _colorVersionOf(m),",
        "test": "test/lib_models_test.dart",
        "plain": "mcv",
    },
    {
        "name": "usemtlGroupsOf 不去重 ⇒ 「同名组只出现 1 次」必红",
        "rel": "lib/features/floorplan/domain/obj_groups.dart",
        "old": "    if (!out.contains(name)) out.add(name);",
        "new": "    out.add(name);",
        "test": "test/obj_groups_test.dart",
        "plain": "同名组出现 3 次",
    },
]


def run_test(test_file, plain):
    env = dict(os.environ)
    env["PATH"] = "/home/ubuntu/flutter/bin:" + env.get("PATH", "")
    p = subprocess.run(
        ["flutter", "test", test_file, "--plain-name", plain],
        cwd=ROOT, env=env, capture_output=True, text=True, timeout=900)
    return p.returncode, (p.stdout + p.stderr)


def main():
    results = []
    for c in CASES:
        src = os.path.join(ROOT, c["rel"])
        bak = os.path.join(BACKUP, os.path.basename(c["rel"]))
        shutil.copy2(src, bak)  # cp 备份（禁 git checkout）
        text = open(src, encoding="utf-8").read()
        if c["old"] not in text:
            print(f"[SKIP] {c['name']}：未找到预期片段")
            results.append((c["name"], None))
            continue
        open(src, "w", encoding="utf-8").write(text.replace(c["old"], c["new"], 1))
        try:
            code, out = run_test(c["test"], c["plain"])
            red = code != 0
            tail = [ln for ln in out.splitlines() if ln.strip()][-3:]
            print(f"[{'RED-OK' if red else 'NOT-RED'}] {c['name']} "
                  f"(exit={code})")
            for ln in tail:
                print("        " + ln[:160])
            results.append((c["name"], red))
        finally:
            shutil.copy2(bak, src)  # 用备份还原
    ok = all(r is True for _, r in results)
    print("ALL_RED_OK" if ok else "SOME_NOT_RED")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
