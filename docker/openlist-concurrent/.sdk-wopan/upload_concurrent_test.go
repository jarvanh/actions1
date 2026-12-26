package wopan

import (
	"strings"
	"testing"
)

// 文件名前置校验（wocloud 移植）
func TestCheckRemoteName(t *testing.T) {
	// 正常名
	warn, err := CheckRemoteNameForTest("video.mp4")
	if warn != "" || err != nil {
		t.Errorf("normal name: warn=%q err=%v", warn, err)
	}
	// 超 100 字符 → 拒绝
	long := strings.Repeat("a", 101)
	_, err = CheckRemoteNameForTest(long)
	if err == nil {
		t.Error("101 chars should be rejected")
	}
	// 恰好 100 → 允许
	_, err = CheckRemoteNameForTest(strings.Repeat("a", 100))
	if err != nil {
		t.Errorf("100 chars should pass: %v", err)
	}
	// 多字节字符按 rune 计数
	cjk := strings.Repeat("字", 100)
	_, err = CheckRemoteNameForTest(cjk)
	if err != nil {
		t.Errorf("100 CJK chars should pass: %v", err)
	}
	_, err = CheckRemoteNameForTest(strings.Repeat("字", 101))
	if err == nil {
		t.Error("101 CJK chars should be rejected")
	}
	// emoji（超 BMP）→ 告警但不拒绝
	warn, err = CheckRemoteNameForTest("🎬video.mp4")
	if err != nil {
		t.Errorf("emoji should warn not reject: %v", err)
	}
	if warn == "" {
		t.Error("emoji should produce warning")
	}
}

// retryable 判定
func TestIsRetryableUploadErr(t *testing.T) {
	fatal := []string{
		"partIndex: 3, failed to upload2C with code: 2001, msg: 空间已满",
		"partIndex: 3, failed to upload2C with code: 4444, msg: 敏感词",
		"partIndex: 3, failed to upload2C with code: 130004, msg: x",
		"partIndex: 3, failed to upload2C with http status: 404, body: x",
	}
	for _, m := range fatal {
		if IsRetryableUploadErrForTest(errString(m)) {
			t.Errorf("should NOT retry: %s", m)
		}
	}
	retryable := []string{
		"partIndex: 3, failed to upload2C with http status: 500, body: x",
		"dial tcp: i/o timeout",
		"partIndex: 3, failed to upload2C with http status: 429, body: x",
	}
	for _, m := range retryable {
		if !IsRetryableUploadErrForTest(errString(m)) {
			t.Errorf("should retry: %s", m)
		}
	}
}

type errString string

func (e errString) Error() string { return string(e) }
