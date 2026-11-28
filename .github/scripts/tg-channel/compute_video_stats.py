#!/usr/bin/env python3
"""计算工作目录下的视频文件统计：总数 / 已上传 / 待上传 / 失败上传 / 损坏已跳过

用法: compute_video_stats.py <target_dir>
输出: total|uploaded|pending|failed|corrupt  (管道符分隔的一行)

注: failed 恒为 0 —— 本脚本无上传失败台账可读，该字段仅作 5 段输出格式的
占位（ph-dl.yml 不展示此字段）。

读取 uploaded_videos.json（v1 JSON 对象格式）。不再兼容旧的 .txt 格式。
同时读取 failed_videos.json（v1 JSON 对象格式），命中损坏指纹的文件不再计入"待上传"
——它们指纹不变就不会被重试，计入待上传会形成永远清不掉的假库存。
"""
import os, json, sys

VIDEO_EXTS = {".mp4", ".mkv", ".avi", ".mov", ".flv", ".wmv", ".webm", ".m4v", ".ts"}


def read_uploaded(uploaded_file: str, target_dir: str | None = None) -> int:
    """返回已上传条目数。

    传入 target_dir 时只统计**仍存在于目标目录**的条目：台账只增不减，
    若文件已被移走/清理，直接 len() 会把 pending 吞成 0（2026-11-28 修）。
    """
    if not os.path.isfile(uploaded_file) or os.path.getsize(uploaded_file) == 0:
        return 0
    names: list[str] = []
    try:
        with open(uploaded_file, "r", encoding="utf-8") as f:
            data = json.load(f)
        if isinstance(data, dict) and isinstance(data.get("uploaded"), dict):
            names = list(data["uploaded"])
        # 旧「直接对象」简写（没有 version/uploaded 包裹）。
        # 2026-11-26 审查：原实现「值全是 dict/None 就计数」，会把任意配置类对象
        # （如 {"a": {...}, "b": null}）误当台账，uploaded 虚高 ⇒ pending 被吞。
        # 收紧为「键名必须是视频文件名」才认，避免把别的 JSON 当台账。
        elif isinstance(data, dict):
            entries = {k: v for k, v in data.items() if isinstance(v, dict)}
            if entries and all(os.path.splitext(k)[1].lower() in VIDEO_EXTS for k in entries):
                names = list(entries)
        if not names:
            print(
                f"[compute_video_stats] WARN: {uploaded_file} 不是可识别的 v1 台账格式，按 0 计",
                file=sys.stderr,
            )
    except json.JSONDecodeError:
        print(f"[compute_video_stats] WARN: {uploaded_file} JSON 解析失败", file=sys.stderr)
    except Exception as e:
        print(f"[compute_video_stats] WARN: 读取失败: {type(e).__name__}: {e}", file=sys.stderr)
    if target_dir is not None:
        names = [n for n in names if os.path.isfile(os.path.join(target_dir, n))]
    return len(names)


def read_corrupt(failed_file: str) -> dict:
    """返回损坏名单: filename -> meta（含 size_bytes / source_modified_at 指纹）。"""
    if not os.path.isfile(failed_file) or os.path.getsize(failed_file) == 0:
        return {}
    try:
        with open(failed_file, "r", encoding="utf-8") as f:
            data = json.load(f)
        failed = data.get("failed") if isinstance(data, dict) else None
        if not isinstance(failed, dict):
            failed = data if isinstance(data, dict) else {}
        return {
            fn: (meta if isinstance(meta, dict) else {})
            for fn, meta in failed.items()
            if isinstance(fn, str) and fn
        }
    except Exception as e:
        print(f"[compute_video_stats] WARN: 读取 {failed_file} 失败: {type(e).__name__}: {e}", file=sys.stderr)
        return {}


def count_corrupt(target_dir: str, video_files: list, failed_map: dict) -> int:
    """统计命中损坏指纹的视频数（文件名命中 + size_bytes 指纹一致；无指纹时仅按文件名）。"""
    corrupt = 0
    for name in video_files:
        meta = failed_map.get(name)
        if meta is None:
            continue
        size = meta.get("size_bytes")
        if size is None:
            corrupt += 1
            continue
        try:
            if int(size) == os.path.getsize(os.path.join(target_dir, name)):
                corrupt += 1
        except OSError:
            continue
    return corrupt


def main():
    if len(sys.argv) < 2:
        print("Usage: compute_video_stats.py <target_dir>", file=sys.stderr)
        print("0|0|0|0|0")
        sys.exit(0)
    target_dir = os.path.expanduser(sys.argv[1])

    # 统计视频文件总数
    total = 0
    video_files = []
    if os.path.isdir(target_dir):
        try:
            entries = os.listdir(target_dir)
        except OSError:
            entries = []
        for f in entries:
            if os.path.splitext(f)[1].lower() in VIDEO_EXTS:
                total += 1
                video_files.append(f)

    uploaded_file = os.path.join(target_dir, "uploaded_videos.json")
    uploaded_count = read_uploaded(uploaded_file, target_dir)
    corrupt = count_corrupt(
        target_dir, video_files, read_corrupt(os.path.join(target_dir, "failed_videos.json"))
    )
    pending = max(total - uploaded_count - corrupt, 0)
    failed = 0

    print(f"{total}|{uploaded_count}|{pending}|{failed}|{corrupt}")


if __name__ == "__main__":
    main()
