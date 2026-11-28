#!/usr/bin/env bash
# ===== Telegram 通知清单 / 机械校验（自动枚举，勿手工维护）=====
# 用法:
#   bash skills/telegram-notify-audit/scripts/list_notify.sh [域过滤子串]
#       枚举发送点 / 标题字面量 / 档位汇总（替代手工逐条清单）
#   bash skills/telegram-notify-audit/scripts/list_notify.sh --check
#       跑审计清单的全部机械项，有 FAIL 时退出码 1（项目数随实现演进，脚本自己数）
#
# 判据:
#   档位 —— 调用点显式传 alert 才算重要档；tier 是变量则标「动态」并提示人工确认；
#           缺省为普通档。进度面板与 sendDocument/sendVideo 直连 bot，不在本清单内。
#   标题 —— tg_add_title 的第二个实参，或 title=/_title= 赋值；变量拼接只列变量名。
# 范围: .github/ 下的 .sh/.yml/.py/.ps1，排除 tests（夹具里的发送是 mock）。
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
exec python3 - "$ROOT" "${1:-}" <<'PY'
import os, re, sys, datetime

root, arg = sys.argv[1], (sys.argv[2] if len(sys.argv) > 2 else "")
os.chdir(root)

EXTS = (".sh", ".yml", ".yaml", ".py", ".ps1")

# 库内部实现（发送层/包装层）不算通知发送点，避免把路由当调用方统计
LIB_SKIP = {
    ".github/scripts/telegram/tg_notify.sh",
    ".github/scripts/openlist/telegram.sh",
    ".github/scripts/openclaw/notify_common.sh",
    ".github/scripts/proxy-speedtest/speedtest_common.py",
}

# 允许直连 Bot API 的文件（发送层自身 / 面板 message_id / sendDocument / 菜单配置）
CURL_ALLOW = {
    ".github/scripts/telegram/tg_notify.sh",
    ".github/scripts/openlist/telegram.sh",
    ".github/scripts/openlist/sync_notify.sh",
    ".github/scripts/telegram/ensure-miniapp-menu.sh",
    # 注：services.sh 生成的 dropbox 守卫曾直连 curl（静态扫描分不清 heredoc 内外
    # 而进过白名单）；2026-11-19 起改为安装时拷 tg_notify.sh、运行时 source，已
    # 不再需要白名单，故移除。
}

ANY_SEND = re.compile(
    # 排除 `.` 与反引号前缀：`inputs.send_tg`（workflow 输入名）与 docstring 里的
    # `` `send_telegram(...)` `` 是散文/配置键，不是发送点（曾把枚举数虚高 5 处）
    r"(?<![\w.`-])(send_tg_chunked|send_tg|send_telegram_message|send_telegram_chunked|send_telegram)\b"
    r"|(?<![\w.`-])Send-TgMessage\b"
    r"|(?<![\w.`-])gw_send\b"
)
NOTIFY_LINE = re.compile(r"tg_add_|tg_append|send_tg|send_telegram|Send-TgMessage")
# 真实调用（带变量/实参），用于排除 docstring 里「提到函数名」的散文
CALL_LINE = re.compile(
    r"\btg_(add_kv|add_section|add_title|add_path|add_note|add_pre|add_block|append)\s+\S+"
    r"|\bsend_tg(_chunked)?\s+\S+"
    r"|\bsend_telegram(_chunked)?\s*\("
    r"|\bSend-TgMessage\s+\S+"
)


def files(filt=""):
    out = []
    for base, dirs, names in os.walk(".github"):
        dirs[:] = [d for d in dirs if d not in ("node_modules", ".git")]
        for n in names:
            p = os.path.join(base, n)
            if not n.endswith(EXTS) or "/tests/" in p or "\\tests\\" in p:
                continue
            if filt and filt not in p:
                continue
            out.append(p[2:] if p.startswith("./") else p)
    return sorted(out)


def joined(lines, i):
    """把续行拼起来（bash 的 \\ 续行、python 的多行调用）。"""
    buf = lines[i].rstrip("\n")
    j = i
    while buf.rstrip().endswith("\\") and j + 1 < len(lines):
        j += 1
        buf = buf.rstrip()[:-1] + " " + lines[j].strip()
    guard = 0
    while buf.count("(") > buf.count(")") and j + 1 < len(lines) and guard < 30:
        j += 1
        buf += " " + lines[j].strip()
        guard += 1
    return buf, j


def split_args(s):
    """按顶层逗号切参数（括号/引号内的逗号不切）。"""
    args, cur, q, depth = [], "", None, 0
    for ch in s:
        if q:
            cur += ch
            if ch == q:
                q = None
            continue
        if ch in "'\"":
            q = ch; cur += ch
        elif ch in "([{":
            depth += 1; cur += ch
        elif ch in ")]}":
            depth -= 1; cur += ch
        elif ch == "," and depth == 0:
            args.append(cur.strip()); cur = ""
        else:
            cur += ch
    if cur.strip():
        args.append(cur.strip())
    return [a for a in args if a]


def bash_args(rest):
    """把 bash 的一段调用文本按空白切分，引号内不切。"""
    args, cur, q = [], "", None
    for ch in rest:
        if q:
            cur += ch
            if ch == q:
                q = None
            continue
        if ch in "'\"":
            q = ch; cur += ch
        elif ch in " \t":
            if cur:
                args.append(cur); cur = ""
        else:
            cur += ch
    if cur:
        args.append(cur)
    return args


def classify(tier):
    t = (tier or "").strip().strip("'\"")
    t = re.sub(r"[;)\s]+$", "", t)
    if not t:
        return "普通"
    if t == "alert":
        return "alert"
    return "动态"


# ============ 清单模式 ============

def inventory(filt):
    rows, titles = [], []
    for path in files(filt):
        try:
            lines = open(path, encoding="utf-8", errors="replace").read().splitlines(True)
        except OSError:
            continue
        for i, raw in enumerate(lines):
            stripped = raw.strip()
            if stripped.startswith("#"):
                continue

            # 标题字面量（与发送点解耦：标题行不含发送调用）
            mt = re.search(r"tg_add_title\s+\S+\s+(.+)", stripped)
            if mt:
                titles.append((path, i + 1, mt.group(1).strip()[:110]))
                continue
            mt = re.search(r'^\s*_?title\s*=\s*(.+)', stripped)
            if mt and "tg_" not in stripped:
                titles.append((path, i + 1, mt.group(1).strip()[:110]))
                continue

            # docstring 里的示意调用（`send_telegram(...)`，实参写成省略号）不算发送点
            if re.search(r"send_telegram\w*\s*\(\s*\.\.\.\s*\)", raw):
                continue
            # docstring/注释里用反引号提到的调用（`send_telegram(...)`）不算发送点
            if "`" in raw and re.search(r"`[^`]*\b(?:send_tg|send_telegram|Send-TgMessage|gw_send)[^`]*`", raw):
                continue
            # workflow_dispatch 输入名（`send_tg:`）不是发送点
            if re.match(r"^\s*send_tg:\s*$", raw):
                continue
            if not ANY_SEND.search(raw):
                continue
            if "Get-Command" in raw or path in LIB_SKIP:
                continue

            kind = tier = None
            cmd, _ = joined(lines, i)
            if cmd.strip().startswith("#"):
                continue

            m = re.search(r"(?<![\w-])(send_tg_chunked|send_tg|send_telegram_message)\b", cmd)
            if m and "() {" not in cmd:
                rest = cmd[m.end():]
                # 参数在 shell 控制符处结束（|| && ; | ) then），否则会把后续命令当成 tier
                rest = re.split(r"\|\||&&|;|\||\)|\bthen\b", rest, maxsplit=1)[0]
                args = bash_args(rest)
                if m.group(1) == "send_telegram_message":
                    tier = args[2] if len(args) > 2 else ""
                else:
                    tier = args[1] if len(args) > 1 else ""
                kind = "bash"

            if kind is None:
                # 共享网关包装层：gw_send <var> [tier]；缺省 alert（与 notify_common.sh 一致）
                m = re.search(r"(?<![\w-])gw_send\b", cmd)
                if m and "() {" not in cmd:
                    rest = re.split(r"\|\||&&|;|\||\)|\bthen\b", cmd[m.end():], maxsplit=1)[0]
                    args = bash_args(rest)
                    tier = args[1] if len(args) > 1 else "alert"
                    kind = "bash"

            if kind is None:
                m = re.search(r"(?<![\w.])(send_telegram_chunked|send_telegram)\s*\(", cmd)
                if m and not cmd.strip().startswith("def "):
                    rest = cmd[m.end():]
                    depth, end = 1, len(rest)
                    for idx, ch in enumerate(rest):
                        if ch == "(":
                            depth += 1
                        elif ch == ")":
                            depth -= 1
                            if depth == 0:
                                end = idx
                                break
                    args = split_args(rest[:end])
                    tier = args[2] if len(args) > 2 else ""
                    kind = "python"

            if kind is None:
                m = re.search(r"(?<![\w-])Send-TgMessage\b", cmd)
                if m and "function " not in cmd:
                    args = bash_args(cmd[m.end():])
                    tier = args[1] if len(args) > 1 else ""
                    kind = "pwsh"

            if kind:
                rows.append((path, i + 1, kind, classify(tier),
                             re.sub(r"\s+", " ", cmd.strip())[:96]))

    now = datetime.datetime.now(datetime.timezone(datetime.timedelta(hours=8)))
    print("# Telegram 通知清单（自动枚举 · 勿手工维护）")
    print(f"# 仓库: {root}")
    print(f"# 时间: {now:%Y-%m-%d %H:%M}（东八区）")
    if filt:
        print(f"# 过滤: {filt}")
    print()

    print("## 发送点（调用行）")
    print(f"{'文件:行':<52} {'实现':<7} {'档位':<5} 调用")
    for p, ln, kind, tier, cmd in rows:
        print(f"{p + ':' + str(ln):<52} {kind:<7} {tier:<5} {cmd}")

    print()
    print("## 标题字面量")
    for p, ln, t in titles:
        print(f"{p + ':' + str(ln):<52} {t}")

    n = {"普通": 0, "alert": 0, "动态": 0}
    for *_x, tier, _c in rows:
        n[tier] = n.get(tier, 0) + 1
    print()
    print("## 汇总")
    print(f"发送点 {len(rows)} 个：普通 {n['普通']} · alert {n['alert']} · 动态 {n['动态']}")
    print(f"标题字面量 {len(titles)} 条（变量拼接的只到变量名，需回文件确认取值）")
    print("面板 / sendDocument / sendVideo 直连 bot，不在本清单内（见台账「域 → 出口 → 默认档位」）")
    if n["动态"]:
        print(f"注意: {n['动态']} 个发送点的档位是变量，需人工确认取值后再判断档位")


# ============ 校验模式 ============

def strip_code(line):
    """去掉注释与引号内容，用于括号/花括号配平判断。"""
    out, q = [], None
    i = 0
    while i < len(line):
        ch = line[i]
        if q:
            if ch == q:
                q = None
            i += 1
            continue
        if ch in "'\"":
            q = ch; i += 1; continue
        if ch == "#":
            break
        out.append(ch); i += 1
    return "".join(out)


def shell_scopes(body):
    """把一组带行号的文本按「函数体 / 顶层」切开（body: [(行号, 文本)]）。"""
    out, cur, top, fn, depth = [], [], [], None, 0
    for ln, l in body:
        code = strip_code(l)
        m = re.match(r"^\s*(?:function\s+)?([A-Za-z_][\w-]*)\s*\(\)\s*\{", code)
        if fn is None and m:
            if top:
                out.append((top[0][0], top)); top = []
            fn = m.group(1); cur = [(ln, l)]
            depth = code.count("{") - code.count("}")
            if depth <= 0:
                out.append((cur[0][0], cur)); cur, fn, depth = [], None, 0
            continue
        if fn is not None:
            cur.append((ln, l))
            depth += code.count("{") - code.count("}")
            if depth <= 0:
                out.append((cur[0][0], cur)); cur, fn, depth = [], None, 0
        else:
            top.append((ln, l))
    if top:
        out.append((top[0][0], top))
    if cur:
        out.append((cur[0][0], cur))
    return out


def scopes_for(path, lines):
    """把文件切成「独立 shell 作用域」：.sh 按函数体；.yml 先切 run: | 块与 heredoc，
    再在块内按函数体切。

    两层都必要：各 GitHub step 是独立 shell（跨 step 累计花括号会误判），
    而 step 内的函数体又是另一个判定单元（函数体内 source / 收尾区归属）。
    """
    numbered = [(i + 1, l) for i, l in enumerate(lines)]
    if not path.endswith((".yml", ".yaml")):
        # .sh 同样按 heredoc 切作用域：`cat > x <<'EOF' … EOF` 生成的是独立脚本，
        # 正文里的 source / 函数体不属于本文件的函数作用域（此前只对 YAML run 块切，
        # 导致生成守卫的 source 被误判成「函数体内 source」）。
        out = []
        for _off, chunk in _split_heredocs(numbered):
            out.extend(shell_scopes(chunk))
        return out

    out = []
    i = 0
    while i < len(lines):
        m = re.match(r"^(\s*)run:\s*\|", lines[i])
        if not m:
            i += 1
            continue
        base = len(m.group(1))
        i += 1
        body = []
        while i < len(lines):
            l = lines[i]
            if l.strip() and (len(l) - len(l.lstrip())) <= base:
                break
            body.append((i + 1, l))
            i += 1
        for _off, chunk in _split_heredocs(body):
            out.extend(shell_scopes(chunk))
    return out


def _split_heredocs(body):
    """把 heredoc 体（cat > x <<'EOF' … EOF）切成独立作用域。"""
    out, cur, i = [], [], 0
    while i < len(body):
        ln, l = body[i]
        cur.append((ln, l))
        m = re.search(r"<<(?!<)[-~]?\s*['\"]?(\w+)['\"]?", l)
        if m and not l.strip().startswith("#"):
            delim = m.group(1)
            j = i + 1
            hd = []
            while j < len(body) and body[j][1].strip() != delim:
                hd.append(body[j])
                j += 1
            out.append((cur[0][0] if cur else 0, cur))
            out.append((hd[0][0] if hd else 0, hd))
            cur = []
            i = j + 1
            continue
        i += 1
    if cur:
        out.append((cur[0][0], cur))
    return out


def check():
    results = []   # (id, name, status, details, note)
    all_files = files()

    def add(cid, name, bad, note="", skip=False):
        # skip=True 用于依赖缺失、无法做该层检查的项：必须显示 SKIP，不能给 PASS（假绿）。
        results.append((cid, name, "SKIP" if skip else ("FAIL" if bad else "PASS"), bad, note))

    # 1 粗体/斜体
    bad = []
    for p in all_files:
        for i, l in enumerate(open(p, encoding="utf-8", errors="replace").read().split("\n"), 1):
            s = l.strip()
            if s.startswith("#") or '"""' in s:
                continue
            if re.search(r"</?[bi]>", l):
                bad.append(f"{p}:{i}: {s[:80]}")
    add(1, "粗体/斜体（<b>/<i>）", bad)

    # 2 平铺条目
    bad = []
    for p in all_files:
        for i, l in enumerate(open(p, encoding="utf-8", errors="replace").read().split("\n"), 1):
            if l.strip().startswith("#"):
                continue
            if "•" in l:
                bad.append(f"{p}:{i}: {l.strip()[:80]}")
    add(2, "平铺条目（•）", bad)

    # 3 半角冒号 kv（只看真实通知调用行）
    bad = []
    for p in all_files:
        for i, l in enumerate(open(p, encoding="utf-8", errors="replace").read().split("\n"), 1):
            if l.strip().startswith("#") or not CALL_LINE.search(l):
                continue
            if re.search(r"[一-龥]:", l):
                bad.append(f"{p}:{i}: {l.strip()[:80]}")
    add(3, "半角冒号 kv", bad)

    # 4 紧凑时长 / 长小数 / ISO 直出（只看真实通知调用行）
    bad = []
    pat = re.compile(r"\d+h ?\d+m|\d\.\d{4,} 秒|\d{4}-\d{2}-\d{2}T\d{2}:\d{2}")
    for p in all_files:
        for i, l in enumerate(open(p, encoding="utf-8", errors="replace").read().split("\n"), 1):
            if l.strip().startswith("#") or not CALL_LINE.search(l):
                continue
            if pat.search(l):
                bad.append(f"{p}:{i}: {l.strip()[:80]}")
    add(4, "紧凑时长/长小数/ISO 直出", bad)

    # 5 curl 直发（白名单外即偏差）
    # curl 常写成「行尾 \ 续行，下一行才出现 /bot」：逐行扫会整条漏掉
    # （notion-backup.yml 就这样躲过了检查）。先按续行拼成逻辑行再匹配。
    def logical_lines(path):
        buf, start = "", 0
        for i, l in enumerate(open(path, encoding="utf-8", errors="replace").read().split("\n"), 1):
            if not buf:
                start = i
            s = l.rstrip()
            if s.endswith("\\"):
                buf += s[:-1].rstrip() + " "
                continue
            buf += l
            yield start, buf
            buf = ""
        if buf:
            yield start, buf

    bad = []
    for p in all_files:
        if p in CURL_ALLOW:
            continue
        for i, l in logical_lines(p):
            if l.strip().startswith("#"):
                continue
            if re.search(r"curl\b.*(sendMessage|/bot)", l):
                bad.append(f"{p}:{i}: {l.strip()[:80]}")
    add(5, "curl 直发（白名单外）", bad)

    # 6 分隔线：四处同值 18 条
    defs = []
    for p in all_files:
        for i, l in enumerate(open(p, encoding="utf-8", errors="replace").read().split("\n"), 1):
            if re.search(r"TG_SEP\s*=", l) and not l.strip().startswith("#"):
                defs.append((p, i, l.strip()))
    bad = []
    if len(defs) != 4:
        bad.append(f"定义处数 {len(defs)}（期望 4）: " + "; ".join(f"{p}:{i}" for p, i, _ in defs))
    for p, i, l in defs:
        if "0x2501" in l:
            ok = "* 18" in l
        elif "━" in l:
            ok = l.count("━") == 18 or "* 18" in l
        else:
            ok = False
        if not ok:
            bad.append(f"{p}:{i}: 分隔线不是 18 条: {l[:70]}")
    add(6, "分隔线四处同值 18 条", bad)

    # 7 收尾区覆盖：按作用域判定「有标题却完全没有收尾区调用」。
    # 分支汇聚（多条标题共用末尾一个 footer）在作用域内自然成立，无需人工。
    bad = []
    foot = re.compile(r"tg_add_footer|Get-TgFooter|tg_footer_line|gw_send")
    for p in all_files:
        if not p.endswith((".sh", ".yml", ".yaml")):
            continue
        lines = open(p, encoding="utf-8", errors="replace").read().split("\n")
        for start, body in scopes_for(p, lines):
            # 只看代码行：文件头注释里常提到 tg_add_title / send_telegram_message，
            # 计入会把「说明文字」误判成真实调用（task_preview / file_split 即此）
            txt = "\n".join(l for _ln, l in body if not l.strip().startswith("#"))
            # 只看「自己建标题 + 自己发出去」的作用域：只建消息不发（由调用方补 footer）
            # 或只发不发标题（共享 _notify 助手）都不构成缺口。
            has_title = ("tg_add_title" in txt or
                         re.search(r"^\s*_?title\s*=", txt, re.M) is not None)
            has_send = ANY_SEND.search(txt) is not None
            if not (has_title and has_send):
                continue
            if foot.search(txt):
                continue
            # 常驻服务的报告时刻例外（规范 · 收尾区）
            if "🕒" in txt:
                continue
            bad.append(f"{p}:{start}: 作用域内既建标题又发送，但没有收尾区调用"
                       f"（tg_add_footer/Get-TgFooter/tg_footer_line/🕒）")
    add(7, "收尾区覆盖（有标题必有收尾区）", bad)

    # 8 TG_RUN_URL 接线 —— 按「发通知的 step」逐个判，而不是全文件出现即通过。
    #    旧实现是文件级 `"TG_RUN_URL" not in t`：同一 workflow 里只要任一 step 注入过，
    #    其余漏注入的 step 也会判 ✅（2026-11-26 用伪造副本复现的假阴性，openclaw.yml 32 处
    #    注入掩盖了单步漏注入）。继承链取 workflow.env → job.env → step.env；同一 job 内
    #    前序 step 通过 $GITHUB_ENV 写入 TG_RUN_URL 也算接线（run 级传播）。
    bad = []
    try:
        import yaml as _yaml
    except Exception:
        _yaml = None
    if _yaml is None:
        # 没有 PyYAML 就退回文件级，但项名明确标「降级」——宁可让人看见检查变弱，
        # 也不要静默给出全绿（tests.yml 的 notify job 已 pip install pyyaml）。
        for p in sorted(set(f for f in all_files if f.endswith((".yml", ".yaml")))):
            t = open(p, encoding="utf-8", errors="replace").read()
            if ANY_SEND.search(t) and "TG_RUN_URL" not in t:
                bad.append(f"{p}: 有发送点但未注入 TG_RUN_URL")
        # 没有 PyYAML 时 step 级判据无法成立：标 SKIP，不能给 PASS（否则是假绿）。
        # tests.yml 的 notify job 已安装 PyYAML；本地缺依赖时看这一行即可。
        add(8, "TG_RUN_URL 接线（SKIP：未安装 PyYAML，无法做 step 级检查）", [], skip=True)
    else:
        for p in sorted(set(f for f in all_files if f.endswith((".yml", ".yaml")))):
            try:
                doc = _yaml.safe_load(open(p, encoding="utf-8", errors="replace"))
            except Exception as e:
                bad.append(f"{p}: YAML 解析失败，无法校验接线: {e}")
                continue
            if not isinstance(doc, dict):
                continue
            wf_env = doc.get("env") if isinstance(doc.get("env"), dict) else {}
            for jid, job in (doc.get("jobs") or {}).items():
                if not isinstance(job, dict):
                    continue
                job_env = job.get("env") if isinstance(job.get("env"), dict) else {}
                gh_env_seen = False
                for idx, st in enumerate(job.get("steps") or []):
                    if not isinstance(st, dict):
                        continue
                    script = str(st.get("run") or "")
                    code_only = "\n".join(l for l in script.split("\n")
                                            if not l.lstrip().startswith("#"))
                    if "TG_RUN_URL" in code_only and "GITHUB_ENV" in code_only:
                        gh_env_seen = True
                    if not ANY_SEND.search(code_only):
                        continue
                    step_env = st.get("env") if isinstance(st.get("env"), dict) else {}
                    keys = set(wf_env) | set(job_env) | set(step_env)
                    if "TG_RUN_URL" in keys or gh_env_seen:
                        continue
                    bad.append(f"{p}: job={jid} step#{idx + 1}({st.get('name', '<未命名>')}): "
                               f"有发送调用但继承链里没有 TG_RUN_URL")
        add(8, "TG_RUN_URL 接线（step 级）", bad)

    # 9 树形前缀必须包 <code>
    bad = []
    for p in all_files:
        if p.endswith("tg_notify.sh"):
            continue
        for i, l in enumerate(open(p, encoding="utf-8", errors="replace").read().split("\n"), 1):
            if l.strip().startswith("#"):
                continue
            if not ("├─" in l or "└─" in l) or "<code>" in l:
                continue
            # 连接符定义/取值（connector = '└─' if … else '├─'）：拼接处另行包 <code>
            if re.match(r"^\s*[A-Za-z_]\w*\s*=\s*['\"][├└]", l):
                continue
            bad.append(f"{p}:{i}: {l.strip()[:80]}")
    add(9, "树形前缀包 <code>", bad)

    # 10 分节后跟列表必须带计数
    bad = []
    for p in all_files:
        L = open(p, encoding="utf-8", errors="replace").read().split("\n")
        for i, l in enumerate(L):
            if "tg_add_section" not in l or l.strip().startswith("#"):
                continue
            if " · " in l or "${" in l.split("tg_add_section")[-1]:
                continue
            if "tree_" in "\n".join(L[i + 1:i + 6]):
                bad.append(f"{p}:{i+1}: {l.strip()[:80]}")
    add(10, "分节后跟列表带计数", bad)

    # 11 助手速查表存在性（表在 send skill 的 api-reference，规范只留规则）
    bad = []
    try:
        doc = open("skills/telegram-notify-send/references/api-reference.md", encoding="utf-8").read()
        # 只取「三套实现对照」的四列表（bash / pwsh / python 三列）；
        # 2 列表（折叠助手、签名说明）不参与——第 2 列不是实现列
        rows = []
        for l in doc.split("\n"):
            if not l.startswith("|"):
                continue
            if re.match(r"^\|[\s:|-]+\|?$", l):   # |---|---| 分隔行
                continue
            cells = [c.strip() for c in l.strip("|").split("|")]
            if len(cells) >= 4 and "`" in cells[1]:
                rows.append(l)
        srcs = {
            "bash": open(".github/scripts/telegram/tg_notify.sh", encoding="utf-8").read(),
            "pwsh": open(".github/scripts/telegram/tg_notify.ps1", encoding="utf-8").read(),
            "python": open(".github/scripts/proxy-speedtest/speedtest_common.py", encoding="utf-8").read(),
        }
        def primary_names(cell):
            """只取单元格开头那串「主助手名」，跳过其后的中文解释与跨文件提及。

            - 前缀截到第一个 CJK 字符或全角括号：解释性提及（如「走 sync_to_tg.sh 内嵌
              human_size」）不算本实现的能力声明
            - 反引号内容必须是「标识符」或「标识符(...)」：shell 示例（TZ=Asia/Shanghai date）、
              `$TG_SEP`、文件名（sync_to_tg.sh）都不当作助手名
            """
            prefix = re.split(r"[\u4e00-\u9fff（]", cell)[0]
            names = []
            for tok in re.findall(r"`([^`]+)`", prefix):
                tok = tok.strip()
                m = re.fullmatch(r"([A-Za-z_]\w*)", tok)
                if m:
                    names.append(m.group(1)); continue
                m = re.fullmatch(r"([A-Za-z_]\w*)\s*\(.*\)", tok)
                if m:
                    names.append(m.group(1))
            return names

        for r in rows:
            cells = [c.strip() for c in r.strip("|").split("|")]
            for col, kind in ((1, "bash"), (2, "pwsh"), (3, "python")):
                if col >= len(cells):
                    continue
                for name in primary_names(cells[col]):
                    if kind == "bash":
                        ok = re.search(rf"^{name}\(\)", srcs[kind], re.M) or name == "TG_SEP"
                    elif kind == "pwsh":
                        ok = re.search(rf"^function {name}\b", srcs[kind], re.M) or name == "TG_SEP"
                    else:
                        ok = re.search(rf"^def {name}\b", srcs[kind], re.M) or name == "TG_SEP"
                    if not ok:
                        bad.append(f"api-reference 表 {kind} 列: {name} 在真源不存在")

        # 反向核对（真源 → 表）：公开助手（非 _ 前缀）必须登记进速查表，
        # 否则新增助手无人知晓、误用丛生。只核对 bash / pwsh：python 文件里大量
        # 函数是测速业务逻辑（load_env_file / resolve_subscription_policy …），
        # 不是通知助手，一并要求登记只会制造噪音。
        def doc_has(name):
            return re.search(rf"(?<![\w-]){re.escape(name)}(?![\w-])", doc) is not None

        for kind in ("bash", "pwsh"):
            src = srcs[kind]
            if kind == "bash":
                fns = re.findall(r"^([A-Za-z_]\w*)\(\)", src, re.M)
            else:
                # pwsh 动词-名词命名带连字符（Esc-Html），不能按 \w 截断
                fns = re.findall(r"^function ([A-Za-z_][\w-]*)", src, re.M)
            fns.append("TG_SEP")
            for name in fns:
                if name.startswith("_"):
                    continue
                if name == "tg_route":   # 发送层内部路由，调用方不用（§2 已注明）
                    continue
                if not doc_has(name):
                    bad.append(f"{kind} 真源公开助手 {name} 未登记进 api-reference")
    except Exception as e:
        bad.append(f"解析 api-reference 表失败: {e}")
    add(11, "助手速查表与真源一致", bad)

    # 12 函数体内 source 真源（按 YAML run 块 / heredoc 分作用域：
    # 各 step 是独立 shell，跨 step 累计括号会误判）
    bad = []
    for p in all_files:
        if not p.endswith((".sh", ".yml", ".yaml")):
            continue
        lines = open(p, encoding="utf-8", errors="replace").read().split("\n")
        for _start, body in scopes_for(p, lines):
            depth = 0
            fn_stack = []
            for ln, l in body:
                code = strip_code(l)
                if re.search(r"source\s+.*tg_notify\.sh", l) and not l.strip().startswith("#"):
                    if fn_stack:
                        bad.append(f"{p}:{ln}: 在函数 {fn_stack[-1]} 内 source（应移到顶层）")
                m = re.search(r"^\s*(?:function\s+)?([A-Za-z_][\w-]*)\s*\(\)\s*\{", code)
                if m:
                    fn_stack.append(m.group(1))
                depth += code.count("{") - code.count("}")
                while fn_stack and depth <= 0:
                    fn_stack.pop()
                    depth = 0
    add(12, "函数体内 source 真源", bad)

    # 13 接力轮去重：语义项，需人工
    results.append((13, "接力轮重复通知（需人工）", "MANUAL", [], ""))

    # 14 🕒 只允许常驻服务
    bad = []
    for p in all_files:
        # 允许：健康看门狗；services.sh 生成的 dropbox 守卫（无 run 上下文的常驻服务）
        if p.endswith(("health/system_health.sh", "services/services.sh")):
            continue
        for i, l in enumerate(open(p, encoding="utf-8", errors="replace").read().split("\n"), 1):
            if "🕒" in l and not l.strip().startswith("#"):
                bad.append(f"{p}:{i}: {l.strip()[:80]}")
    add(14, "🕒 只用于常驻服务", bad)

    # 15 通知里不得直出 UTC
    bad = []
    for p in all_files:
        for i, l in enumerate(open(p, encoding="utf-8", errors="replace").read().split("\n"), 1):
            if l.strip().startswith("#") or not CALL_LINE.search(l):
                continue
            # 词边界匹配：避免把 SYNC_OUTCOME 这类标识符里的 "UTC" 子串误报
            if re.search(r"\bUTC\b", l):
                bad.append(f"{p}:{i}: {l.strip()[:80]}")
    add(15, "通知里不直出 UTC", bad)

    # 16 分节计数形式：分节后跟条目列表时，` · ` 后必须直接是计数或变量，
    #    不能是「模型数量 N」这类文字（后跟 <pre>/kv 的分节不要求计数，跳过）
    bad = []
    for p in all_files:
        lines = open(p, encoding="utf-8", errors="replace").read().split("\n")
        for i, l in enumerate(lines):
            s = l.strip()
            if s.startswith("#") or "tg_add_section" not in s:
                continue
            m = re.search(r'tg_add_section\s+\S+\s+"([^"]*)"', s)
            if not m:
                continue
            title = m.group(1)
            # 标题里有嵌套 $() / 引号时正则只截到中途，跳过交给人工
            if "$(" in title or " · " not in title:
                continue
            # 只有后跟条目列表时才要求 ` · N`
            if not re.search(r"tree_|tg_add_entry", "\n".join(lines[i + 1:i + 8])):
                continue
            seg = title.split(" · ", 1)[1]
            if re.match(r"^(\d|\$)", seg):
                continue
            bad.append(f"{p}:{i+1}: 分节计数不是 ` · N`：{s[:90]}")
    add(16, "分节计数形式（· N）", bad)

    # 17 通知正文不得直出 ISO / UTC：展示时间一律东八区，解析失败写「未知」
    bad = []
    iso = re.compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}|\bUTC\b")
    notify_text = re.compile(r"tg_add_|tg_append|caption=|CAPTION\s*=|notify\(|tg_pre_block")
    for p in all_files:
        for i, l in enumerate(open(p, encoding="utf-8", errors="replace").read().split("\n"), 1):
            if l.strip().startswith("#") or not notify_text.search(l):
                continue
            if iso.search(l):
                bad.append(f"{p}:{i}: 通知正文直出 ISO/UTC：{l.strip()[:90]}")
    add(17, "通知正文不直出 ISO/UTC", bad)

    # 18 媒体 caption 的大小必须走 format_bytes，不能另写整数 MiB
    bad = []
    for p in all_files:
        for i, l in enumerate(open(p, encoding="utf-8", errors="replace").read().split("\n"), 1):
            if l.strip().startswith("#") or not re.search(r"(?:PART_)?CAPTION\s*=", l):
                continue
            if re.search(r"\b(?:MiB|GiB|MB|GB)\b", l):
                bad.append(f"{p}:{i}: caption 大小未走 format_bytes：{l.strip()[:90]}")
    add(18, "caption 大小走 format_bytes", bad)

    # 19 文档里的通知示例必须用 IEC 三位小数，不得出现 1.7 GB 这类旧口径
    bad = []
    for p in ("docs/telegram-notify.md",
              "skills/telegram-notify-send/references/api-reference.md",
              "skills/telegram-notify-send/references/examples.md"):
        try:
            lines = open(p, encoding="utf-8").read().split("\n")
        except OSError:
            continue
        for i, l in enumerate(lines, 1):
            if re.search(r"\d+(?:\.\d+)?\s*(?:GB|MB|KB|TB)\b", l):
                bad.append(f"{p}:{i}: 示例大小应用 IEC：{l.strip()[:90]}")
    add(19, "文档示例大小用 IEC", bad)

    print("# Telegram 通知机械校验（审计清单机械项）")
    print(f"# 仓库: {root}")
    print()
    fails = 0
    for cid, name, status, details, note in results:
        mark = {"PASS": "✅", "FAIL": "❌", "MANUAL": "👤", "SKIP": "⏭️"}[status]
        print(f"{mark} [{cid:>2}] {name}")
        for d in details:
            print(f"        {d}")
        if status == "FAIL":
            fails += 1
    print()
    print(f"结果: {sum(1 for r in results if r[2]=='PASS')} 项通过 · "
          f"{fails} 项失败 · {sum(1 for r in results if r[2]=='SKIP')} 项跳过 · "
          f"{sum(1 for r in results if r[2]=='MANUAL')} 项需人工")
    if fails:
        print("提示: 第 7/13 项依赖语义判断，见 references/audit-checklist.md")
        sys.exit(1)


if arg == "--check":
    check()
else:
    inventory(arg)
PY