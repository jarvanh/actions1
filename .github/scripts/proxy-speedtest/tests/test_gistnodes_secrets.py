#!/usr/bin/env python3
"""回归（2026-12-15 重写）：三个测速工作流不得再保留 gistnodes 编排接线。

背景：旧架构里 proxy-speedtest-gistnodes.yml 用 workflow_call 复用 taier/gitee/cdn
三个工作流，把 gist 抓来的 proxy_speedtest_gistnodes_providers.yaml 当订阅源；这三个
工作流为此各自声明了 `on.workflow_call` 及 PROXY_SPEEDTEST_GISTNODES_GIST_ID secret。

2026-12-15 起 gistnodes 改为「Sub-Store 解析 → 去重 → Sub-Store 测活」自行产出成品，
不再调用三个测速引擎。本测试钉住新契约，防止旧接线残留导致误用 providers.yaml：
  1. 编排层不再有 `uses: ./.../proxy-speedtest-{taier,gitee,cdn}` 的 job
  2. 三个引擎不得声明 workflow_call，也不得含 gistnodes 源开关/secret 引用
  3. 三个引擎仍保留 schedule + workflow_dispatch（定时/手动轮照常工作）

跑法：`python3 .github/scripts/proxy-speedtest/tests/test_gistnodes_secrets.py`
退出码 0 = 全过。
"""
import pathlib
import sys

import yaml

REPO = pathlib.Path(__file__).resolve().parents[4]
WORKFLOWS = REPO / '.github' / 'workflows'
GISTNODES = WORKFLOWS / 'proxy-speedtest-gistnodes.yml'
ENGINES = ['taier', 'gitee', 'cdn']

FAILURES = []


def check(cond, label):
    print(('  PASS  ' if cond else '  FAIL  ') + label)
    if not cond:
        FAILURES.append(label)


def workflow_on(doc):
    return doc.get('on') if 'on' in doc else doc.get(True)


def main():
    gist = yaml.safe_load(GISTNODES.read_text(encoding='utf-8'))
    callers = [n for n, j in (gist.get('jobs') or {}).items()
               if str(j.get('uses') or '').startswith('./.github/workflows/proxy-speedtest-')]
    print('== 1. 编排层不再复用三个测速引擎 ==')
    check(len(callers) == 0, f'无 workflow_call 复用 job（实际 {callers}）')

    print('== 2. 三个引擎已移除 gistnodes 接线 ==')
    for name in ENGINES:
        doc = yaml.safe_load((WORKFLOWS / f'proxy-speedtest-{name}.yml').read_text(encoding='utf-8'))
        on = workflow_on(doc) or {}
        check('workflow_call' not in on, f'{name}: 无 on.workflow_call')
        check('schedule' in on, f'{name}: 保留定时轮')
        check('workflow_dispatch' in on, f'{name}: 保留手动轮')
        # 只检查功能性引用：忽略注释行（说明性文字允许提及旧架构）
        code_lines = [ln for ln in (WORKFLOWS / f'proxy-speedtest-{name}.yml')
                      .read_text(encoding='utf-8').splitlines()
                      if not ln.lstrip().startswith('#')]
        code = '\n'.join(code_lines)
        check('use_gistnodes_source' not in code, f'{name}: 无 use_gistnodes_source 入参')
        check('PROXY_SPEEDTEST_GISTNODES_GIST_ID' not in code,
              f'{name}: 无 gistnodes Gist id 引用')
        check('proxy_speedtest_gistnodes_providers.yaml' not in code,
              f'{name}: 不引用 providers.yaml')

    if FAILURES:
        print(f'\nFAILED {len(FAILURES)} 项：')
        for f in FAILURES:
            print(' -', f)
        sys.exit(1)
    print('\nALL PASS')


if __name__ == '__main__':
    main()
