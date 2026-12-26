package wopan

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"strconv"
	"time"
)

// QuickTransferInfo 秒传检查参数（移植自 wocloud quickTransfer）。
// 端点: https://b.smartont.net/openapi/transfer/quickTransfer（联通全局去重池，
// 2026-12-24 实测跨账号命中——同一内容在 A 号上传后 B 号秒传 1.6s 完成）。
type QuickTransferInfo struct {
	Sha256      string // 内容 SHA256，hex 64 字符
	FileSize    int64
	FileName    string
	FileType    string
	DirectoryId string
	SpaceType   string
	FamilyId    string
}

type QuickTransferResp struct {
	Meta struct {
		Code    string `json:"code"`
		Message string `json:"message"`
	} `json:"meta"`
	Result struct {
		HasFile int    `json:"hasFile"`
		Fid     string `json:"fid"`
	} `json:"result"`
}

const DefaultQuickTransferURL = "https://b.smartont.net:443/openapi/transfer/quickTransfer"

// QuickTransfer 秒传检查。
// hit=true: 命中去重池，服务端已生成 fid，调用方直接返回成功（跳过全部分片传输）。
// hit=false: 未命中，调用方走正常分片上传。
// err!=nil: 检查本身失败（网络/服务异常）——调用方按未命中处理（与 wocloud 行为一致，
// 不把秒传失败当致命错误）。
func (w *WoClient) QuickTransfer(spaceType string, info QuickTransferInfo) (hit bool, fid string, err error) {
	if info.Sha256 == "" {
		return false, "", fmt.Errorf("quick transfer: sha256 为空")
	}
	batch := strconv.FormatInt(time.Now().UnixNano(), 10)
	payload := map[string]any{
		"batchNo":              batch,
		"sha256":               info.Sha256,
		"fileSize":             info.FileSize,
		"fileName":             info.FileName,
		"fileType":             info.FileType,
		"spaceType":            spaceType,
		"directoryId":          info.DirectoryId,
		"fileModificationTime": time.Now().UnixMilli(),
		"deviceNo":             "",
	}
	if spaceType == SpaceTypeFamily && info.FamilyId != "" {
		payload["familyId"] = info.FamilyId
	}
	body, err := json.Marshal(payload)
	if err != nil {
		return false, "", err
	}
	req := w.NewRequest().
		SetHeader("Content-Type", "application/json").
		SetHeader("accesstoken", w.accessToken).
		SetHeader("accessToken", w.accessToken).
		SetHeader("X-YP-Access-Token", w.accessToken).
		SetHeader("X-YP-Client-Id", DefaultClientID).
		SetBody(body).
		SetResult(&QuickTransferResp{})
	res, err := req.Post(DefaultQuickTransferURL)
	if err != nil {
		return false, "", err
	}
	if res.IsError() {
		// 2001 = 云盘容量不足（wocloud 实测语义），透传给调用方
		return false, "", fmt.Errorf("quick transfer: http status: %d, body: %s", res.StatusCode(), res.String())
	}
	qt, ok := res.Result().(*QuickTransferResp)
	if !ok {
		return false, "", fmt.Errorf("quick transfer: 响应解析失败")
	}
	if qt.Meta.Code == "2001" {
		return false, "", fmt.Errorf("quick transfer: 云盘容量不足")
	}
	if qt.Meta.Code == "0000" && qt.Result.HasFile == 1 {
		return true, qt.Result.Fid, nil
	}
	return false, "", nil
}

// fileSha256 流式计算文件 SHA256（hex）。计算后调用方负责 Seek 回起点。
func fileSha256(f *os.File) (string, error) {
	h := sha256.New()
	if _, err := f.Seek(0, 0); err != nil {
		return "", err
	}
	buf := make([]byte, 1<<20)
	for {
		n, err := f.Read(buf)
		if n > 0 {
			if _, werr := h.Write(buf[:n]); werr != nil {
				return "", werr
			}
		}
		if err == io.EOF {
			break
		}
		if err != nil {
			return "", err
		}
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}
