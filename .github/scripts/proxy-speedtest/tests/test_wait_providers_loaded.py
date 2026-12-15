#!/usr/bin/env python3
"""`wait_providers_loaded` 的离线自检：读 provider 快照前必须等**首次装载完成**。

为什么需要它：mihomo 的控制器会先监听、后装载 provider。本机实测 API 在
0.262s 就响应，而 provider 的 `proxies` 到 0.307s 才从 0 变成 377。脚本原先在
`mihomo_ready` 之后 1~20ms 内就读快照，于是间歇性读到 `total: 0`
（jarvanh/actions1 的 gitee 测速 12-08 ~ 12-15 多轮复现），整轮零产出、订阅为空。

判据是 `updatedAt`：首次装载完成前，mihomo 返回零值时间 `0001-01-01T00:00:00Z`。

固化的断言：

  * provider 未装载时**必须继续等**，装载后才返回（恢复事故形态：调用次数 > 1）；
  * 装载完成的那次读数要被立刻采用，不多等一轮；
  * 多个 provider 时要等**全部**装载完（只装好一个不算）；
  * 超时**不抛异常**，照常返回并记 `providers_load_timeout`（降级口径同
    `wait_provider_ready`：把「0 可用节点」留给下游如实上报）；
  * 控制器 API 报错时**原样抛出**、不吞掉重试（沿用「API 错误要抛出」的既有契约，
    否则真故障要多等一个超时才暴露）；
  * `collect_provider_snapshot` 必须先经过这个等待再读快照。

跑法：python .github/scripts/proxy-speedtest/tests/test_wait_providers_loaded.py
退出码 0 = 全部通过。
"""
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

import speedtest_gitee as g  # noqa: E402

FAILURES = []


def check(cond, label):
    print(('  PASS  ' if cond else '  FAIL  ') + label)
    if not cond:
        FAILURES.append(label)


def make_provider(loaded, count):
    return {
        'vehicleType': 'File',
        'updatedAt': '2026-12-15T09:28:41+08:00' if loaded else g.PROVIDER_UPDATED_AT_ZERO,
        'proxies': [{'name': f'n{i}', 'type': 'vless'} for i in range(count)],
    }


def run_case(responses, timeout=5, error_first=False):
    """按顺序喂 mihomo_api_get；记录调用次数与日志。sleep 置空以离线运行。"""
    calls = {'n': 0}
    logs = []

    def fake_get(path):
        assert path == '/providers/proxies', path
        calls['n'] += 1
        idx = min(calls['n'] - 1, len(responses) - 1)
        item = responses[idx]
        if item is None:
            raise ConnectionResetError('controller hiccup')
        return {'providers': item}

    real_get, real_sleep, real_log = g.mihomo_api_get, g.time.sleep, g.log_progress
    g.mihomo_api_get = fake_get
    g.time.sleep = lambda _s: None
    g.log_progress = lambda stage, **kw: logs.append((stage, kw))
    try:
        waited = g.wait_providers_loaded(timeout=timeout)
    finally:
        g.mihomo_api_get, g.time.sleep, g.log_progress = real_get, real_sleep, real_log
    return calls['n'], logs, waited


def main():
    print('T1 未装载 → 装载：必须等到装载后才返回')
    n, logs, _ = run_case([
        {'remote-1': make_provider(False, 0)},
        {'remote-1': make_provider(False, 0)},
        {'remote-1': make_provider(True, 377)},
    ])
    check(n == 3, f'读了 3 次才返回（实际 {n}）')
    stages = [s for s, _ in logs]
    check('providers_loaded' in stages, f'记录 providers_loaded（实际 {stages}）')
    check('providers_load_timeout' not in stages, '正常路径不记超时')

    print('T2 已经装载：一次读数即返回，不多等')
    n, logs, _ = run_case([{'remote-1': make_provider(True, 377)}])
    check(n == 1, f'只读 1 次（实际 {n}）')
    check(not logs, f'无需等待时不打等待日志（实际 {logs}）')

    print('T3 多个 provider：必须全部装载完')
    n, _, _ = run_case([
        {'remote-1': make_provider(True, 10), 'remote-2': make_provider(False, 0)},
        {'remote-1': make_provider(True, 10), 'remote-2': make_provider(False, 0)},
        {'remote-1': make_provider(True, 10), 'remote-2': make_provider(True, 24)},
    ])
    check(n == 3, f'等第二个 provider 也装好（实际读了 {n} 次）')

    print('T4 超时：不抛异常，记 providers_load_timeout 并带 pending')
    n, logs, _ = run_case([{'remote-1': make_provider(False, 0)}], timeout=0)
    timeout_logs = [kw for s, kw in logs if s == 'providers_load_timeout']
    check(len(timeout_logs) == 1 and timeout_logs[0].get('pending') == ['remote-1'],
          f'超时日志带 pending（实际 {logs}）')
    check(n >= 1, '超时前至少读过一次')

    print('T5 控制器 API 报错：原样抛出，不吞掉重试')
    raised = ''
    try:
        n, logs, _ = run_case([None])
    except ConnectionResetError as e:
        raised = str(e)
        n, logs = 1, []
    check(raised == 'controller hiccup', f'异常原样抛出（实际 raised={raised!r}）')
    check(n == 1, f'抛出前只读了 1 次（实际 {n}）')
    check(not logs, '抛出路径不记超时日志')

    print('T6 collect_provider_snapshot 读快照前必须先等待')
    order = []
    real_wait, real_get = g.wait_providers_loaded, g.mihomo_api_get
    g.wait_providers_loaded = lambda: order.append('wait') or 0.0
    g.mihomo_api_get = lambda path: order.append('read') or {'providers': {}}
    try:
        snapshot, items = g.collect_provider_snapshot()
    finally:
        g.wait_providers_loaded, g.mihomo_api_get = real_wait, real_get
    check(order[:2] == ['wait', 'read'], f'先 wait 再 read（实际 {order}）')
    check(snapshot == {} and items == [], '空 provider 时返回空结果')

    print()
    if FAILURES:
        print(f'FAILED: {len(FAILURES)} 项未通过')
        for f in FAILURES:
            print('  - ' + f)
        return 1
    print('ALL PASS (6 组)')
    return 0


if __name__ == '__main__':
    sys.exit(main())
