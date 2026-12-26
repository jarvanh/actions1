package wopan

import (
	"context"
	"fmt"
	"io"
	"math/rand"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type Upload2COption struct {
	OnProgress func(current, total int64)
	Ctx        context.Context
	RetryTimes int
	OnRetry    func(err error, fileName string, partIndex int64, finishedSize int64)

	// ===== wocloud 移植的增强项（2026-12-25）=====
	// Concurrency: 单文件分片并发数；<=1 时走原有串行路径（向后兼容默认）
	Concurrency int
	// PartSize: 分片大小（字节）；0 = DefaultPartSize（8MB）。wocloud 实测甜点 16MB
	PartSize int64
	// GetPartReader: 分片数据源回调（分片并发的关键）。
	// 返回第 partIndex 片（1 起）的 reader，长度必须等于该片的 partSize。
	// 为 nil 时走 *os.File + Seek（原有行为，仅 Content 为 *os.File 时可用）。
	// OpenList 侧用法: opt.GetPartReader = func(pi, ps int64) (io.Reader, error) {
	//     return stream.RangeRead(http_range.Range{Start: (pi-1)*partSize, Length: ps})
	// }
	GetPartReader func(partIndex int64, partSize int64) (io.Reader, error)
	// OnNameWarning: 文件名可疑（含超 BMP 字符/emoji，服务端可能拒收）时的告警回调；
	// 不设置则忽略告警继续上传（wocloud 同款行为）
	OnNameWarning func(msg string)
	// QuickTransfer: 秒传检查（wocloud 移植）。
	// 非空时先算好内容 SHA256 传入，命中服务端去重池则跳过全部分片传输。
	// ContentSha256 为空且 QuickTransfer=true 时：Content 为 *os.File 则流式计算；
	// GetPartReader 模式下不自动计算（调用方负责算好传 ContentSha256）。
	QuickTransfer bool
	// ContentSha256: 内容 SHA256（hex，64 字符）；QuickTransfer=true 时必填之一
	ContentSha256 string
	// OnQuickTransferHit: 秒传命中回调（用于统计/日志）
	OnQuickTransferHit func()
}

type Upload2CFile struct {
	Name        string
	Size        int64
	Content     *os.File
	ContentType string
}

type Upload2CResp struct {
	Code string `json:"code"`
	Data struct {
		Fid string `json:"fid"`
	} `json:"data"`
	Msg string `json:"msg"`
}

// checkRemoteName 文件名前置校验（移植自 wocloud checkRemoteName，实测教训）:
//   - 超过 100 个字符（rune 计数）: 服务端会静默截断后落盘，文件名与请求不一致，
//     直接拒绝（error）
//   - 含超 BMP 字符（U+10000 以上，含大部分 emoji）: 服务端可能拒收（HTTP 500/1009），
//     只告警不拒绝（与 wocloud 行为一致）
func checkRemoteName(name string) (warn string, err error) {
	runes := []rune(name)
	if len(runes) > 100 {
		return "", fmt.Errorf("文件名 %d 个字符，超过云盘 100 上限（服务端会静默截断，已拒绝上传）", len(runes))
	}
	for _, r := range runes {
		if r > 0xFFFF {
			return fmt.Sprintf("文件名含特殊符号 %q (U+%04X)，云盘可能拒收（HTTP 500 / 1009），失败请改名重试", r, r), nil
		}
	}
	return "", nil
}

func (w *WoClient) Upload2C(spaceType string, file Upload2CFile, targetDirId string, familyId string, opt Upload2COption) (string, error) {
	// ===== 文件名前置校验（wocloud 移植）=====
	if warn, err := checkRemoteName(file.Name); err != nil {
		return "", err
	} else if warn != "" && opt.OnNameWarning != nil {
		opt.OnNameWarning(warn)
	}

	zoneURL := DefaultZoneURL
	w.zoneURLOnce.Do(func() {
		_ = w.InitZoneURL()
	})
	if w.ZoneURL != "" {
		zoneURL = w.ZoneURL
	}

	// ===== 秒传检查（wocloud 移植）=====
	if opt.QuickTransfer {
		sha256 := opt.ContentSha256
		if sha256 == "" && file.Content != nil {
			// 流式计算 SHA256（*os.File 模式）
			h, err := fileSha256(file.Content)
			if err != nil {
				return "", fmt.Errorf("quick transfer: 计算 SHA256 失败: %w", err)
			}
			if _, err := file.Content.Seek(0, 0); err != nil {
				return "", err
			}
			sha256 = h
		}
		if sha256 != "" {
			hit, fid, err := w.QuickTransfer(spaceType, QuickTransferInfo{
				Sha256:      sha256,
				FileSize:    file.Size,
				FileName:    file.Name,
				FileType:    w.GetFileType(file.Name),
				DirectoryId: targetDirId,
				FamilyId:    familyId,
			})
			if err == nil && hit {
				if opt.OnQuickTransferHit != nil {
					opt.OnQuickTransferHit()
				}
				return fid, nil
			}
			// 秒传未命中 / 检查失败 → 走正常分片上传（与 wocloud 行为一致）
		}
	}

	batchNo := time.Now().Format("20060102150405")
	fileInfo := Json{
		"spaceType":   spaceType,
		"directoryId": targetDirId,
		"batchNo":     batchNo,
		"fileName":    file.Name,
		"fileSize":    file.Size,
		"fileType":    w.GetFileType(file.Name),
	}
	if spaceType == SpaceTypeFamily {
		fileInfo["familyId"] = familyId
	}
	if spaceType == SpaceTypePrivate {
		if w.psToken == "" {
			return "", ErrInvalidPsToken
		}
		fileInfo["psToken"] = w.psToken
	}
	fileInfoStr, err := w.EncryptParam(ChannelWoHome, fileInfo)
	if err != nil {
		return "", err
	}
	uploadURL := zoneURL + "/openapi/client/" + KeyUpload2C

	partSize := opt.PartSize
	if partSize <= 0 {
		partSize = DefaultPartSize
	}
	totalPart := (file.Size + partSize - 1) / partSize
	if totalPart == 0 {
		totalPart = 1
	}
	formData := map[string]string{
		"uniqueId":    strconv.FormatInt(time.Now().UnixMilli(), 10) + "_" + randomChars(6),
		"accessToken": w.accessToken,
		"fileName":    file.Name,
		"psToken":     "undefined",
		"fileSize":    strconv.FormatInt(file.Size, 10),
		"totalPart":   strconv.FormatInt(totalPart, 10),
		"channel":     ChannelWoCloud,
		"directoryId": targetDirId,
		"fileInfo":    fileInfoStr,
	}

	// ===== 并发分片路径（wocloud 移植：worker pool）=====
	if opt.Concurrency > 1 {
		return w.upload2CConcurrent(opt, uploadURL, file, formData, totalPart, partSize)
	}

	// ===== 原有串行路径（向后兼容，未改动语义）=====
	var resp Upload2CResp
	var fid string
	var finishedSize int64 = 0
	for partIndex := int64(1); partIndex <= totalPart; partIndex++ {
		if opt.Ctx != nil {
			select {
			case <-opt.Ctx.Done():
				return "", opt.Ctx.Err()
			default:
			}
		}
		curSize := partSize
		if partIndex == totalPart {
			curSize = file.Size - finishedSize
		}
		formData["partSize"] = strconv.FormatInt(curSize, 10)
		formData["partIndex"] = strconv.FormatInt(partIndex, 10)
		err := w.uploadPart(opt.Ctx, uploadURL, file, formData, partIndex, curSize, &resp)
		if err != nil {
			for i := 0; i < opt.RetryTimes; i++ {
				if opt.OnRetry != nil {
					opt.OnRetry(err, file.Name, partIndex, finishedSize)
				}
				_, serr := file.Content.Seek(finishedSize, 0)
				if serr != nil {
					return "", serr
				}
				err = w.uploadPart(opt.Ctx, uploadURL, file, formData, partIndex, curSize, &resp)
				if err == nil {
					break
				}
			}
			if err != nil {
				return "", err
			}
		}
		if resp.Data.Fid != "" {
			fid = resp.Data.Fid
		}
		finishedSize += curSize
		if opt.OnProgress != nil {
			opt.OnProgress(finishedSize, file.Size)
		}
	}
	return fid, nil
}

// upload2CConcurrent 分片并发上传（wocloud 移植的核心）。
// 语义与 wocloud uploadOneFile 的 worker pool 一致:
//   - N 个 worker 从原子游标取片号，任意 worker 出错即全体收工（firstError）
//   - 每片独立重试（RetryTimes，指数退避 3s*2^n），retryable 判定同 wocloud
//   - 进度按完成字节数原子累计上报
//
// 数据源: opt.GetPartReader 优先; 否则 *os.File + SectionReader（每 worker 独立读窗口，
// 无共享 Seek 竞争——SectionReader 只是游标封装，os.File 的 pread 并发安全）。
func (w *WoClient) upload2CConcurrent(opt Upload2COption, uploadURL string, file Upload2CFile, formData map[string]string, totalPart int64, partSize int64) (string, error) {
	workers := opt.Concurrency
	if workers > int(totalPart) {
		workers = int(totalPart)
	}
	if workers < 1 {
		workers = 1
	}
	var (
		cursor      atomic.Int64
		doneBytes   atomic.Int64
		fid         atomic.Value // string
		firstErr    error
		firstErrMut sync.Mutex
		wg          sync.WaitGroup
	)
	// 并发下 resty 的 SetResult 指针不能共享（竞态），每片独立 resp
	setErr := func(err error) {
		firstErrMut.Lock()
		if firstErr == nil {
			firstErr = err
		}
		firstErrMut.Unlock()
	}
	partSizeOf := func(pi int64) int64 {
		if pi == totalPart {
			return file.Size - (totalPart-1)*partSize
		}
		return partSize
	}
	getReader := func(pi int64, ps int64) (io.Reader, error) {
		if opt.GetPartReader != nil {
			return opt.GetPartReader(pi, ps)
		}
		if file.Content == nil {
			return nil, fmt.Errorf("并发上传需要 GetPartReader 或 *os.File Content")
		}
		return io.NewSectionReader(file.Content, (pi-1)*partSize, ps), nil
	}

	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for {
				// 全体收工判定
				firstErrMut.Lock()
				stopped := firstErr != nil
				firstErrMut.Unlock()
				if stopped {
					return
				}
				pi := cursor.Add(1)
				if pi > totalPart {
					return
				}
				ps := partSizeOf(pi)
				if opt.Ctx != nil {
					select {
					case <-opt.Ctx.Done():
						setErr(opt.Ctx.Err())
						return
					default:
					}
				}
				var ok bool
				var lastErr error
				attempt := 0
				for attempt <= opt.RetryTimes && !ok {
					if attempt > 0 && opt.OnRetry != nil {
						opt.OnRetry(lastErr, file.Name, pi, (pi-1)*partSize)
					}
					r, err := getReader(pi, ps)
					if err != nil {
						setErr(err)
						return
					}
					fd := make(map[string]string, len(formData)+2)
					for k, v := range formData {
						fd[k] = v
					}
					fd["partSize"] = strconv.FormatInt(ps, 10)
					fd["partIndex"] = strconv.FormatInt(pi, 10)
					var resp Upload2CResp
					err = w.uploadPartReader(opt.Ctx, uploadURL, fd, file, pi, ps, r, &resp)
					if err == nil {
						ok = true
						if resp.Data.Fid != "" {
							fid.Store(resp.Data.Fid)
						}
						break
					}
					lastErr = err
					if !isRetryableUploadErr(err) {
						break
					}
					if attempt < opt.RetryTimes {
						time.Sleep(time.Duration(3<<uint(attempt)) * time.Second) // 3s*2^n 同 wocloud
					}
					attempt++
				}
				if !ok {
					setErr(fmt.Errorf("分片 %d/%d 失败: %w", pi, totalPart, lastErr))
					return
				}
				done := doneBytes.Add(ps)
				if opt.OnProgress != nil {
					opt.OnProgress(done, file.Size)
				}
			}
		}()
	}
	wg.Wait()
	if firstErr != nil {
		return "", firstErr
	}
	f, _ := fid.Load().(string)
	return f, nil
}

// isRetryableUploadErr 可重试判定（移植 wocloud isRetryable: 超时/网络/5xx/429 重试，
// 业务码 4xx 不重试）
func isRetryableUploadErr(err error) bool {
	if err == nil {
		return false
	}
	msg := err.Error()
	// 业务码类错误不重试（code 非 0000 且带明确业务码）
	for _, fatal := range []string{"code: 2001", "code: 4444", "code: 130004", "code: 8005"} {
		if contains(msg, fatal) {
			return false
		}
	}
	// HTTP 4xx（除 429）不重试
	for _, fatal := range []string{"http status: 400", "http status: 401", "http status: 403", "http status: 404"} {
		if contains(msg, fatal) {
			return false
		}
	}
	return true
}

func contains(s, sub string) bool {
	return strings.Contains(s, sub)
}

// 导出测试钩子（包内逻辑的白盒测试用）
func CheckRemoteNameForTest(name string) (string, error) { return checkRemoteName(name) }
func IsRetryableUploadErrForTest(err error) bool         { return isRetryableUploadErr(err) }

// uploadPartReader: uploadPart 的 reader 注入版（并发 worker 各自独立 resp）
func (w *WoClient) uploadPartReader(ctx context.Context, uploadURL string, formData map[string]string, file Upload2CFile, partIndex int64, partSize int64, r io.Reader, resp *Upload2CResp) error {
	req := w.NewRequest().
		SetResult(resp).
		ForceContentType("application/json;charset=UTF-8").
		SetHeaders(map[string]string{
			"Origin":     "https://pan.wo.cn",
			"Referer":    "https://pan.wo.cn/",
			"User-Agent": w.ua,
		}).
		SetMultipartFormData(formData).
		SetMultipartField("file", file.Name, file.ContentType, r)
	if ctx != nil {
		req.SetContext(ctx)
	}
	res, err := req.Post(uploadURL)
	if err != nil {
		return err
	}
	if res.IsError() {
		return fmt.Errorf("partIndex: %d, failed to upload2C with http status: %d, body: %s", partIndex, res.StatusCode(), res.String())
	}
	if resp.Code != "0000" {
		return fmt.Errorf("partIndex: %d, failed to upload2C with code: %s, msg: %s", partIndex, resp.Code, resp.Msg)
	}
	return nil
}

func (w *WoClient) uploadPart(ctx context.Context, uploadURL string, file Upload2CFile, formData map[string]string, partIndex int64, partSize int64, resp *Upload2CResp) error {
	req := w.NewRequest().
		SetResult(resp).
		ForceContentType("application/json;charset=UTF-8").
		SetHeaders(map[string]string{
			"Origin":     "https://pan.wo.cn",
			"Referer":    "https://pan.wo.cn/",
			"User-Agent": w.ua,
		}).
		SetMultipartFormData(formData).
		SetMultipartField("file", file.Name, file.ContentType, io.LimitReader(file.Content, partSize))
	if ctx != nil {
		req.SetContext(ctx)
	}
	res, err := req.Post(uploadURL)

	if err != nil {
		return err
	}
	if res.IsError() {
		return fmt.Errorf("partIndex: %d, failed to upload2C with http status: %d, body: %s", partIndex, res.StatusCode(), res.String())
	}
	if resp.Code != "0000" {
		return fmt.Errorf("partIndex: %d, failed to upload2C with code: %s, msg: %s", partIndex, resp.Code, resp.Msg)
	}
	return nil
}

func (w *WoClient) Upload2CPersonal(file Upload2CFile, targetDirId string, opt Upload2COption) (string, error) {
	return w.Upload2C(SpaceTypePersonal, file, targetDirId, "", opt)
}

func (w *WoClient) Upload2CFamily(file Upload2CFile, targetDirId string, familyId string, opt Upload2COption) (string, error) {
	return w.Upload2C(SpaceTypeFamily, file, targetDirId, familyId, opt)
}

func randomChars(length int) string {
	const charset = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
	result := make([]byte, length)
	for i := range result {
		result[i] = charset[rand.Intn(len(charset))]
	}
	return string(result)
}
