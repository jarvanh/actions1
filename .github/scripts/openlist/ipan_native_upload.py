#!/usr/bin/env python3
# IPan 原生上传客户端（绕开 WebDAV 适配层）。
#
# 为什么要它: IPan 的 WebDAV PUT 走 DAV 适配层（临时条目 + 回滚），实测 26/56、
# 主错 `object not found`。IPan 自己有两条原生路径，直连联通 upload2C:
#   stream: PUT /api/upload?directoryId=&name=      → 服务端 UploadStream
#   chunk:  POST /api/upload/init + /api/upload/part → 浏览器 8MB 分片
# 本脚本按 IPan 源码（internal/wopan/client.go）的字段约定实现它们。
#
# 用法:
#   ipan_native_upload.py stream <base_url> <password> <directoryId> <src_dir>
#   ipan_native_upload.py chunk  <base_url> <password> <directoryId> <src_dir>
import base64, json, mimetypes, os, sys, time, urllib.error, urllib.parse, urllib.request

PART_SIZE = 8 * 1024 * 1024  # 与 IPan internal/wopan/crypto.go PartSize 一致

def req(url, method='GET', data=None, headers=None, timeout=600):
    h = dict(headers or {})
    r = urllib.request.Request(url, data=data, headers=h, method=method)
    try:
        with urllib.request.urlopen(r, timeout=timeout) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()

def auth_headers(pw):
    return {'Authorization': pw}

def list_dir(base, pw, parent_id='0', page_size=500):
    # IPan 的 /api/list 只认 parentId，不解析 path；传 path 会被忽略并回落到根目录。
    files, page = [], 0
    while True:
        q = urllib.parse.urlencode({'parentId': parent_id, 'page': page, 'pageSize': page_size})
        st, body = req(f'{base}/api/list?{q}', headers=auth_headers(pw), timeout=120)
        if st != 200:
            raise SystemExit(f'list failed {st}: {body[:200]}')
        d = json.loads(body)
        batch = d.get('files') or []
        files.extend(batch)
        if not d.get('hasMore') or not batch:
            break
        page += 1
    return files

def _find(files, name):
    for f in files:
        if f.get('name') == name:
            return f.get('id')
    return None

def resolve_dir(base, pw, path):
    cur = '0'
    for part in [x for x in path.split('/') if x]:
        did = _find(list_dir(base, pw, cur), part)
        if not did:
            q = urllib.parse.urlencode({'parentId': cur, 'name': part})
            st, body = req(f'{base}/api/mkdir?{q}', method='POST', headers=auth_headers(pw), timeout=120)
            time.sleep(3)
            did = _find(list_dir(base, pw, cur), part)
            if not did:
                raise SystemExit(f'mkdir {part} failed {st}: {body[:160]}')
        cur = did
    return cur

def stream_one(base, pw, dirid, path, name):
    size = os.path.getsize(path)
    q = urllib.parse.urlencode({'directoryId': dirid, 'name': name})
    with open(path, 'rb') as fh:
        data = fh.read()
    h = auth_headers(pw)
    h['Content-Type'] = 'application/octet-stream'
    st, body = req(f'{base}/api/upload?{q}', method='PUT', data=data, headers=h)
    return st == 200, st, body[:160]

def multipart(fields, file_field, file_name, file_bytes):
    boundary = '----ipan' + base64.b16encode(os.urandom(8)).decode()
    out = []
    for k, v in fields.items():
        out.append(f'--{boundary}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode())
    ctype = mimetypes.guess_type(file_name)[0] or 'application/octet-stream'
    out.append(f'--{boundary}\r\nContent-Disposition: form-data; name="{file_field}"; filename="{file_name}"\r\nContent-Type: {ctype}\r\n\r\n'.encode())
    out.append(file_bytes)
    out.append(f'\r\n--{boundary}--\r\n'.encode())
    return b''.join(out), f'multipart/form-data; boundary={boundary}'

def chunk_one(base, pw, dirid, path, name):
    size = os.path.getsize(path)
    payload = json.dumps({'directoryId': dirid, 'fileName': name, 'fileSize': size}).encode()
    h = auth_headers(pw); h['Content-Type'] = 'application/json'
    st, body = req(f'{base}/api/upload/init', method='POST', data=payload, headers=h, timeout=120)
    if st != 200:
        return False, f'init {st} {body[:120]}'
    ses = json.loads(body)
    fields = ses.get('fields') or {}
    if not fields:
        return False, f'init no fields: {body[:120]}'
    total = int(ses.get('totalPart') or 1)
    with open(path, 'rb') as fh:
        for idx in range(1, total + 1):
            blob = fh.read(PART_SIZE)
            if not blob:
                break
            f2 = dict(fields)
            # IPan 默认 channel=wocloud；OpenList 的 wopan SDK 走 wohome 且在本账号可用。
            # 用环境变量暴露这个差异，判定 130004 是否与 channel 有关。
            ch = os.environ.get('IPAN_CHANNEL')
            if ch:
                f2['channel'] = ch
            f2['partSize'] = str(len(blob))
            f2['partIndex'] = str(idx)
            data, ct = multipart(f2, 'file', name, blob)
            hh = auth_headers(pw); hh['Content-Type'] = ct
            st2, body2 = req(f'{base}/api/upload/part', method='POST', data=data, headers=hh, timeout=600)
            if st2 != 200:
                return False, f'part {idx}/{total} {st2} {body2[:120]}'
    return True, 'ok'

def main():
    mode, base, pw, dirid, src = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
    files = sorted(f for f in os.listdir(src) if os.path.isfile(os.path.join(src, f)))
    ok = fail = 0
    t0 = time.time()
    for name in files:
        path = os.path.join(src, name)
        try:
            if mode == 'stream':
                good, a, b = stream_one(base, pw, dirid, path, name)
            else:
                good, a = chunk_one(base, pw, dirid, path, name); b = ''
        except Exception as e:
            good, a, b = False, 'exception', str(e)[:120]
        if good:
            ok += 1
            print(f'OK   {name}')
        else:
            fail += 1
            print(f'FAIL {name} :: {a} {b}')
    dur = int(time.time() - t0)
    print(f'RESULT mode={mode} ok={ok} fail={fail} total={len(files)} dur={dur}s')

if __name__ == '__main__':
    main()