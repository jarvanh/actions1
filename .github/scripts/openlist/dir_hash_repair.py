#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""目录级修复：上游禁名目录 → 同步对根下的 hash8 目录。

背景（2027-01-01 实证）：
  wopan 上游按目录名做内容过滤（rsp_code 4444 敏感词 / 1009 非法字符），
  建目录与改名都拦，叶子或任一祖先段命中即拒。目录建不出来 → rclone PUT 409。
  修复管线原有的「短哈希目录」兜底把目录建在 dest_path/<hash8>，而 dest_path
  本身就在被禁祖先之下 ⇒ 同样 404/409 建不出来（run 53095502948 实证 8 次全败）。
  但 prebuild_dirs.sh 早已按「相对对根的整条路径 md5 前 8 位」在对根下建好了
  <hash8> 目录（可建、可写）。本脚本把被禁目录的整棵子树 rclone copy 进那个
  hash8 目录，并在「祖先 marker」的 fixed_files 里记账（original=原名相对路径，
  alternative=hash8 相对路径），preview 与 fixed 抵扣随即认得。

用法:
  dir_hash_repair.py --src-pair-root onedrive:5 \
                     --dest-pair-root openlist:wopan175/5 \
                     --rel-dir "1024j-视频-pornhub-channel/HongKongDoll/HongKongDoll 玩偶姐姐 1" \
                     [--marker dropbox:self-hosted/openlist/sync_state/<file>.json] \
                     [--dry-run] [--transfers 6]

约束: 源端只读（只做 lsf/lsjson/copy 的源侧读取）。
"""
import argparse
import hashlib
import json
import os
import subprocess
import sys
import tempfile

SYNC_STATE_REMOTE = "dropbox:self-hosted/openlist/sync_state"


def run(cmd, timeout=None, check=False):
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    if check and r.returncode != 0:
        raise RuntimeError("cmd failed rc=%s: %s\n%s" % (r.returncode, " ".join(cmd), r.stderr[-500:]))
    return r


def hash8(rel: str) -> str:
    return hashlib.md5(rel.encode("utf-8")).hexdigest()[:8]


def lsf_json(remote: str, recursive: bool):
    cmd = ["rclone", "lsjson"]
    if recursive:
        cmd.append("-R")
    cmd += [remote]
    r = run(cmd, timeout=1800)
    if r.returncode != 0:
        raise RuntimeError("lsjson failed: %s" % r.stderr[-300:])
    try:
        return json.loads(r.stdout or "[]")
    except Exception:
        return []


def marker_candidates(dest_abs_path: str):
    """列出 dropbox sync_state 里 dest_path 是 dest_abs_path 祖先的 marker（最长前缀优先）。"""
    tmp = tempfile.mkdtemp(prefix="dhr_markers_")
    r = run(["rclone", "copy", SYNC_STATE_REMOTE, tmp, "--include", "*.json"], timeout=900)
    cands = []
    for name in os.listdir(tmp):
        if not name.endswith(".json"):
            continue
        try:
            with open(os.path.join(tmp, name), encoding="utf-8") as f:
                d = json.load(f)
        except Exception:
            continue
        if not isinstance(d, dict):
            continue
        dp = d.get("dest_path") or ""
        if dp and dest_abs_path.startswith(dp + "/"):
            cands.append((len(dp), dp, os.path.join(tmp, name)))
    cands.sort(reverse=True)
    return cands


def repair_one(args, rel):
    rel = rel.strip("/")
    if not rel:
        return 0
    h = hash8(rel)
    dest_root_remote = args.dest_pair_root
    dest_fs = args.dest_pair_root
    hash_dir = f"{dest_fs}/{h}"
    src_dir = f"{args.src_pair_root}/{rel}"

    src_files = [e for e in lsf_json(src_dir, True) if not e.get("IsDir")]
    if not src_files:
        print(f"[dhr] 源端无文件或列举失败: {src_dir}")
        return 2
    print(f"[dhr] rel={rel}\n[dhr] hash8={h} dest={hash_dir} src_files={len(src_files)}")
    if args.dry_run:
        print("[dhr] dry-run: 不执行")
        return 0

    run(["rclone", "mkdir", hash_dir], timeout=120)
    # 大目录逐文件传（单文件超时独立，避免一个 16 分钟卡死的文件拖死整批）
    # 逐文件 copyto 到 hash_dir/<rel-subpath>，保留树形（alternative 也按树形写）
    # --flatten（2027-01-02）: Crypt 后端（wopan176Crypt）的 alternative 子路径若含敏感名
    #   子目录（如「…SM调教…_files」），mkParentDir 在 crypt 文件名链上被上游 409
    #   （175 裸存储同形态能过，176Crypt 实测不行）。拍平为单层:
    #   <hash8>/<subhash8>_<filename>，subhash8 = md5(原子路径)[:8]，同公式可逆重建。
    flatten = bool(args.flatten)
    ok = 0
    for e in src_files:
        p = e["Path"]
        if flatten and "/" in p:
            sub, fname = p.rsplit("/", 1)
            subh = hashlib.md5(sub.encode("utf-8")).hexdigest()[:8]
            dst = f"{hash_dir}/{subh}_{fname}"
        else:
            dst = f"{hash_dir}/{p}"
        got = False
        for attempt in (1, 2):
            c1 = run(["rclone", "copyto", f"{src_dir}/{p}", dst,
                      "--transfers", "1", "--checkers", "4",
                      "--low-level-retries", "5",
                      "--timeout", args.per_file_timeout,
                      "--contimeout", "30s"], timeout=int(max(900, _parse_secs(args.per_file_timeout)) + 300))
            if c1.returncode == 0:
                got = True
                break
            print(f"[dhr]   attempt {attempt} failed rc={c1.returncode}: {p[:80]} … {c1.stderr[-160:]}", file=sys.stderr)
        if got:
            ok += 1
        else:
            print(f"[dhr]   GIVE-UP: {p}", file=sys.stderr)
    print(f"[dhr] copy done: ok={ok} / src={len(src_files)}")
    if ok < len(src_files):
        print("[dhr] 目标端文件数不足，先不写 marker", file=sys.stderr)
        return 3

    # 找 marker（dest_path 是 <dest>/{rel 前若干段的父} 的祖先）: 取最长前缀
    dest_abs = args.dest_pair_root + "/" + rel
    marker_file = args.marker
    marker_dest = ""
    if not marker_file:
        cands = marker_candidates(dest_abs)
        if not cands:
            print("[dhr] 找不到覆盖该路径的 marker", file=sys.stderr)
            return 4
        # preview 按「depth0 对级 marker」读 fixed_files（task_name=registry name, dest=对根）。
        # 优先取 dest_path == 对根 的那条；没有则退最长前缀。
        exact = [c for c in cands if c[1] == args.dest_pair_root]
        pick = exact[0] if exact else cands[0]
        _, marker_dest, marker_file = pick
    mroot = marker_dest or args.dest_pair_root
    tmp = tempfile.mkdtemp(prefix="dhr_m_")
    r = run(["rclone", "copyto", marker_file, os.path.join(tmp, "m.json")], timeout=300)
    if r.returncode != 0 or not os.path.exists(os.path.join(tmp, "m.json")):
        # marker 下载失败: RCLONE_CONFIG 默认配置可能没有 dropbox 段（生产 runner 上是默认 conf,
        # 本机沙箱需要显式 --config）。不猜测: 明确报错并保留现场，避免半套记账。
        raise RuntimeError(
            "marker 下载失败 rc=%s: %s -> %s\nstderr: %s"
            % (r.returncode, marker_file, os.path.join(tmp, "m.json"), (r.stderr or "")[-500:])
        )
    with open(os.path.join(tmp, "m.json"), encoding="utf-8") as f:
        m = json.load(f)

    pair_root_rel = dest_fs.replace("openlist:", "").strip("/")
    alt_dir = h  # alternative 相对对根: <hash8>/<子路径>
    have = {e.get("original") for e in m.get("fixed_files", [])}
    orig_prefix = rel + "/"
    added = 0
    added_bytes = 0
    for e in src_files:
        orig = orig_prefix + e["Path"]
        if orig in have:
            continue
        if flatten and "/" in e["Path"]:
            sub, fname = e["Path"].rsplit("/", 1)
            subh = hashlib.md5(sub.encode("utf-8")).hexdigest()[:8]
            alt = alt_dir + "/" + subh + "_" + fname
        else:
            alt = alt_dir + "/" + e["Path"]
        m.setdefault("fixed_files", []).append({
            "original": orig,
            "alternative": alt,
            "method": f"目录级修复·哈希目录 {h}（上游禁名，整棵子树复制）",
            "restore_hint": f"rclone copyto '{dest_fs}/{h}/{e['Path']}' '{dest_fs}/{rel}/{e['Path']}'",
            "size_human": str(e.get("Size") or 0),
            "size_bytes": e.get("Size") or 0,
            "method_id": "目录级修复·短哈希目录（祖先锚点）",
            "md5": "",
        })
        added += 1
        added_bytes += int(e.get("Size") or 0)
    m["fixed_count"] = len(m.get("fixed_files", []))
    m["fixed_bytes"] = sum(int(x.get("size_bytes") or 0) for x in m.get("fixed_files", []))
    with open(os.path.join(tmp, "m.json"), "w", encoding="utf-8") as f:
        json.dump(m, f, ensure_ascii=False)
    up = run(["rclone", "copyto", os.path.join(tmp, "m.json"), marker_file], timeout=300)
    print("[dhr] marker 回传 rc=%s" % up.returncode)
    print(f"[dhr] fixed entries added={added} (+{added_bytes/2**30:.3f} GiB) total={m['fixed_count']} bytes={m['fixed_bytes']}")
    return 0


def _parse_secs(s: str) -> int:
    s = s.strip().lower()
    if s.endswith("m"):
        return int(s[:-1]) * 60
    if s.endswith("h"):
        return int(s[:-1]) * 3600
    if s.endswith("s"):
        return int(s[:-1])
    return int(s)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--src-pair-root", required=True)
    ap.add_argument("--dest-pair-root", required=True, help="如 openlist:wopan175/5")
    ap.add_argument("--rel-dir", default="", help="被禁目录相对对根的路径（单目录模式）")
    ap.add_argument("--rel-dir-file", default="", help="批量模式: 每行一个 rel-dir 的本地文件（# 开头注释）")
    ap.add_argument("--per-file-timeout", default="15m", help="单文件 copyto 超时（默认 15m）")
    ap.add_argument("--marker", default="", help="显式指定 marker（dropbox: 路径）")
    ap.add_argument("--dry-run", action="store_true", help="只探测/打印，不传输不写 marker")
    ap.add_argument("--transfers", default="6")
    ap.add_argument("--flatten", action="store_true",
                    help="alternative/copyto 拍平为单层 <hash8>/<subhash8>_<fname>（Crypt 后端敏感名子目录 409 规避）")
    args = ap.parse_args()

    if args.rel_dir_file:
        with open(args.rel_dir_file, encoding="utf-8") as f:
            rels = [l.strip() for l in f if l.strip() and not l.strip().startswith("#")]
        print(f"[dhr] batch mode: {len(rels)} dirs")
        rc = 0
        for i, rel in enumerate(rels, 1):
            print(f"[dhr] ===== [{i}/{len(rels)}] {rel} =====")
            r = repair_one(args, rel)
            if r not in (0, 2):
                rc = rc or r
        return rc
    return repair_one(args, args.rel_dir)

if __name__ == "__main__":
    sys.exit(main())
