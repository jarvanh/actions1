#!/bin/bash
# ===== 同步前目录树预建（2026-12-27，源自 12-24 手工预建 5720 目录的验证经验）=====
#
# 为什么要它（主人指令: 「先完成全部目录的创建，目录都能创建成功，是文件同步的前提」）:
#   1. WoPan 后端对敏感词目录名返回 4444（OpenList 包装成 500/409/405），同步轮
#      rclone copy 撞原名目录必失败，然后才由修复管线折叠到 <hash8> —— 白跑一轮。
#      预建时对建不出的目录直接落 <hash8>（与 file_fix.sh _hash_dir_rel_for 同公式，
#      marker 兼容），折叠管线会直接复用已建好的目录。
#   2. rclone transfers=6 并发 MKCOL 同一新目录会 409 竞争（灰度轮 36 个）——
#      预建后目录已存在，rclone 落到「目录已存在」路径，409 消失。
#   3. 每轮增量跑（只建缺失的），成本极低；新出现的源端子目录也被覆盖。
#
# 幂等与安全:
#   - 已存在的目录跳过（BFS 比对目标端实际目录）
#   - mkdir 后做读操作复核（API 200 假成功教训: 12-25 322 个「假成功」目录）
#   - 失败目录记入报告，不阻断同步（折叠管线兜底）
#
# 用法: prebuild_dirs.sh <source_remote> <dest_mount_path>   （单同步对）
#       prebuild_dirs.sh --all                               （按 SYNC_TASK_REGISTRY 全量）
# 环境变量:
#   PREBUILD_MAX_PER_PAIR   每对最多预建目录数（默认 800，防大 tree 吃完预算）
#   PREBUILD_SLEEP          mkdir 间隔秒（默认 0.15，限速防风控）
#   PREBUILD_PARALLEL       目标端 BFS 列举并发（默认 6）
set -uo pipefail

PREBUILD_MAX_PER_PAIR="${PREBUILD_MAX_PER_PAIR:-800}"
PREBUILD_SLEEP="${PREBUILD_SLEEP:-0.15}"
PREBUILD_PARALLEL="${PREBUILD_PARALLEL:-6}"
STATE_DIR="/tmp/ol_prebuild"
mkdir -p "$STATE_DIR"

# hash8: 与 file_fix.sh _hash_dir_rel_for 完全同公式（md5 前 8 位）
hash_dir() { printf '%s' "$1" | md5sum | cut -c1-8; }

ol_call() { # <endpoint> <json-body> → stdout json
  local ol_token
  ol_token=$(_get_openlist_token 2>/dev/null || true)
  [ -n "$ol_token" ] || return 1
  curl -s -m 90 -X POST "http://127.0.0.1:5244/api/${1}" \
    -H "Authorization: $ol_token" -H 'Content-Type: application/json' -d "$2" 2>/dev/null
}

ol_list_dirs() { # <path> → stdout: 目录名列表；失败 rc 1
  local d
  d=$(ol_call "fs/list" "{\"path\":\"$1\",\"page\":1,\"per_page\":0,\"page_token\":\"\",\"refresh\":false}") || return 1
  [ "$(echo "$d" | jq -r '.code // 0' 2>/dev/null)" = "200" ] || return 1
  echo "$d" | jq -r '.data.content[]? | select(.is_dir) | .name' 2>/dev/null
  return 0
}

ol_mkdir() { # <path> → stdout: code
  ol_call "fs/mkdir" "{\"path\":\"$1\"}" | jq -r '.code // 0' 2>/dev/null
}

ol_exists() { # <path> → 0=存在
  local d
  d=$(ol_call "fs/list" "{\"path\":\"$1\",\"page\":1,\"per_page\":1,\"page_token\":\"\",\"refresh\":false}") || return 1
  [ "$(echo "$d" | jq -r '.code // 0' 2>/dev/null)" = "200" ]
}

src_tree() { # <source_remote> [rclone 过滤参数...]
  rclone lsf -R "$1" "${@:2}" 2>/dev/null | grep '/$' | sed 's|/$||'
}

# 目标端实际目录全集（BFS 逐层，只走源端有的分支）。Python 子进程用环境变量拿 token。
dst_tree() { # <dst_root> <wanted_rels_file>
  local root="$1" wanted="$2"
  OL_ROOT="$root" OL_WANTED="$wanted" OL_TOKEN="${OL_TOKEN:-}" PREBUILD_PARALLEL="$PREBUILD_PARALLEL" \
    python3 <<'PYEOF'
import json, os, sys, time, urllib.request, concurrent.futures
API="http://127.0.0.1:5244"
root=os.environ["OL_ROOT"]; wanted_file=os.environ["OL_WANTED"]
token=os.environ["OL_TOKEN"]
wanted=set(open(wanted_file).read().splitlines())
needed=set()
for r in wanted:
    parts=r.split("/")
    for i in range(1,len(parts)+1): needed.add("/".join(parts[:i]))
def call(path, refresh=False):
    # OpenList fs/list 对 "root/"（尾斜杠）会报 object not found；根路径必须不带尾斜杠。
    path = path.rstrip("/")
    req=urllib.request.Request(f"{API}/api/fs/list", data=json.dumps(
        {"path":path,"page":1,"per_page":0,"page_token":"","refresh":refresh}).encode(),
        method="POST", headers={"Authorization": token, "Content-Type":"application/json"})
    with urllib.request.urlopen(req,timeout=90) as resp: return json.load(resp)
def list_dirs(path, tries=3):
    # 2026-12-29 生产根因: 根路径拼接成 "root/"（尾斜杠）→ fs/get 报不可读 →
    # 已存在的 6000+ 目录被全判"待建" → 白跑 800 mkdir/对、409 886 行。
    # 修复: 路径统一去尾斜杠；根路径或任一路径 fs/get 失败时，用 fs/list 复核；
    #   根分支不可读直接返回 []（跳过整对预建），绝不把根失败当成"全部目录缺失"。
    path = path.rstrip("/")
    is_root = (path == root.rstrip("/"))
    try:
        g=urllib.request.Request(f"{API}/api/fs/get", data=json.dumps(
            {"path":path,"password":""}).encode(), method="POST",
            headers={"Authorization": token, "Content-Type":"application/json"})
        with urllib.request.urlopen(g,timeout=90) as r2: gd=json.load(r2)
        readable = gd.get("code")==200 and bool((gd.get("data") or {}).get("is_dir"))
    except Exception as e:
        readable = False
    if not readable:
        # fs/get 失败（如 Crypt 根挂载）不直接判缺失：用 fs/list 复核
        try:
            d=call(path)
            if d.get("code")==200 and isinstance((d.get("data") or {}).get("content"), list):
                c=d["data"]["content"]
                if is_root and len(c)==0:
                    # 根分支列举为空且 fs/get 不可读 ⇒ 整对不可读，不要白建
                    print(f"WARN: BFS root unreadable, skip pair: {path}", file=sys.stderr)
                    return []
                return [x["name"] for x in c if x.get("is_dir")]
        except Exception: pass
        print(f"WARN: BFS branch not readable (skip): {path}", file=sys.stderr)
        return [] if is_root else None
    for i in range(tries):
        try:
            d=call(path)
            if d.get("code")==200:
                content=(d.get("data") or {}).get("content")
                # OpenList Crypt 层冷缓存可能 code=200 + content=null（降级空响应），
                # 不能当"列表为空"，也不要误判缺失：路径已由 fs/get 确认可读，
                # 若源端有子目录则逐个 fs/get 复核其存在性。
                if isinstance(content, list) or content is None:
                    if content is None:
                        prefix = path.rstrip("/") + "/"
                        direct = sorted({k[len(prefix):].split("/")[0]
                                         for k in needed if k.startswith(prefix)})
                        if not direct:
                            return []
                        present = []
                        for name in direct:
                            try:
                                cg=urllib.request.Request(f"{API}/api/fs/get", data=json.dumps(
                                    {"path":f"{prefix}{name}","password":""}).encode(),
                                    method="POST", headers={"Authorization": token,
                                    "Content-Type":"application/json"})
                                with urllib.request.urlopen(cg,timeout=90) as r3: cd=json.load(r3)
                                if cd.get("code")==200 and (cd.get("data") or {}).get("is_dir"):
                                    present.append(name)
                            except Exception: pass
                        return present
                    return [c["name"] for c in content if c.get("is_dir")]
        except Exception: pass
        time.sleep(1.5**i)
    print(f"WARN: BFS branch content unavailable (dir exists): {path}", file=sys.stderr)
    return None
found=set()
frontier=[""]
depth=0
while frontier and depth<16:
    nxt=[]
    # 按层并发列举（refresh=true 绕开 Crypt 冷缓存空响应; 并发提速 6x）。
    with concurrent.futures.ThreadPoolExecutor(max_workers=int(os.environ.get("PREBUILD_PARALLEL","6"))) as ex:
        for rel, dirs in ex.map(lambda r: (r, list_dirs(f"{root}/{r}".rstrip("/"))), frontier):
            if dirs is None: continue
            for name in dirs:
                child=f"{rel}/{name}" if rel else name
                if child in needed:
                    found.add(child); nxt.append(child)
    frontier=nxt; depth+=1
print("\n".join(sorted(found)))
PYEOF
}

prebuild_pair() { # <source_remote> <dest_mount_path> <label> [rclone 过滤参数...]
  local src="$1" dst="$2" label="$3"; shift 3
  local -a rclone_filters=()
  while [ $# -ge 2 ]; do
    if [ "$1" = "--exclude" ]; then
      rclone_filters+=("--exclude" "$2"); shift 2; continue
    fi
    shift 1
  done
  local t0=$(date +%s)
  echo "──── 目录预建: $label（$src → $dst）────"
  local src_list="$STATE_DIR/src_${label}.txt"
  src_tree "$src" "${rclone_filters[@]}" > "$src_list"
  local src_n
  src_n=$(grep -c . "$src_list" 2>/dev/null || echo 0)
  echo "  源端目录: $src_n"
  if [ -z "$src_n" ] || [ "$src_n" = "0" ]; then echo "  （源端无子目录，跳过）"; return 0; fi

  local dst_have have_n
  dst_have=$(dst_tree "$dst" "$src_list")
  have_n=$(echo "$dst_have" | grep -c . 2>/dev/null || echo 0)
  echo "  目标端已存在: $have_n 层"

  local -a need=()
  local covered=0 rel h
  while IFS= read -r rel; do
    [ -z "$rel" ] && continue
    if echo "$dst_have" | grep -qxF "$rel"; then covered=$((covered+1)); continue; fi
    h=$(hash_dir "$rel")
    if echo "$dst_have" | grep -qxF "$h"; then covered=$((covered+1)); continue; fi
    need+=("$rel")
  done < "$src_list"
  echo "  已覆盖（原名或 hash8）: $covered · 待建: ${#need[@]}（上限 $PREBUILD_MAX_PER_PAIR）"
  [ "${#need[@]}" -eq 0 ] && { echo "  ✅ 目录树已齐"; return 0; }

  local n=0 ok_orig=0 ok_hash=0 fail=0 code
  local -a fail_list=()
  for rel in "${need[@]}"; do
    [ "$n" -ge "$PREBUILD_MAX_PER_PAIR" ] && { echo "  ⚠️ 达到单对上限 $PREBUILD_MAX_PER_PAIR，剩余转下轮"; break; }
    n=$((n+1))
    code=$(ol_mkdir "$dst/$rel")
    if [ "$code" = "200" ] && ol_exists "$dst/$rel"; then
      ok_orig=$((ok_orig+1))
    else
      h=$(hash_dir "$rel")
      code=$(ol_mkdir "$dst/$h")
      if [ "$code" = "200" ] && ol_exists "$dst/$h"; then
        ok_hash=$((ok_hash+1))
      else
        fail=$((fail+1)); fail_list+=("$rel")
      fi
    fi
    sleep "$PREBUILD_SLEEP"
  done
  local dt=$(( $(date +%s) - t0 ))
  echo "  ✅ 预建完成（${dt}s）: 原名 $ok_orig · hash8 兜底 $ok_hash · 失败 $fail"
  if [ "$fail" -gt 0 ]; then
    printf '%s\n' "${fail_list[@]}" > "$STATE_DIR/fail_${label}.txt"
    echo "  失败清单 → $STATE_DIR/fail_${label}.txt"
  fi
}

prebuild_all() {
  echo "═══ 同步前目录树预建（增量）═══"
  local _e _id _src _dst _name _extra label
  local -a _filters=()
  for _e in "${SYNC_TASK_REGISTRY[@]}"; do
    # 字段序（task_engine.sh SYNC_TASK_REGISTRY）: id|源端|目标端|任务名|附加参数
    IFS='|' read -r _id _src _dst _name _extra <<< "$_e"
    [[ "$_dst" == openlist:* ]] || continue
    # 附加参数里只取 --exclude 对（预建不应为被排除的子树建目录）
    _filters=()
    read -r -a _args <<< "${_extra:-}"
    _ai=0
    while [ $_ai -lt ${#_args[@]} ]; do
      if [ "${_args[$_ai]}" = "--exclude" ] && [ $(( _ai + 1 )) -lt ${#_args[@]} ]; then
        _filters+=("--exclude" "${_args[$(( _ai + 1 ))]}")
        _ai=$((_ai + 2)); continue
      fi
      _ai=$((_ai + 1))
    done
    label=$(echo "${_dst#openlist:}" | tr '/' '_')
    prebuild_pair "$_src" "${_dst#openlist:}" "$label" "${_filters[@]}"
  done
  echo "═══ 目录预建全部完成 ═══"
}

# source 模式（workflow 内）由调用方显式调 prebuild_all/prebuild_pair;
# 直接执行（调试）走 case。set -u 下空注册表给友好报错。
if [ "${PREBUILD_SOURCED:-0}" != "1" ]; then
  case "${1:-}" in
    --all) [ ${#SYNC_TASK_REGISTRY[@]:-0} -gt 0 ] 2>/dev/null || { echo "❌ SYNC_TASK_REGISTRY 未定义（需先 source load_all.sh）"; exit 2; }
           prebuild_all ;;
    *) [ $# -ge 2 ] || { echo "用法: prebuild_dirs.sh <src> <dst_mount> | --all"; exit 2; }
       prebuild_pair "$1" "${2#openlist:}" "$(echo "${2#openlist:}" | tr '/' '_')" ;;
  esac
fi
