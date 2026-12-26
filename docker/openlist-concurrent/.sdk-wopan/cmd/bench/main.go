package main

// 并发分片吞吐实测：串行(1 worker, 8MB) vs 并发(6 workers, 16MB) vs 秒传
// 用法: go run ./cmd/bench -token <accessToken> -dir <directoryId> -size-mb 128

import (
	"flag"
	"fmt"
	"io"
	"os"
	"time"

	wopan "github.com/OpenListTeam/wopan-sdk-go"
)

func main() {
	token := flag.String("token", "", "access token")
	dir := flag.String("dir", "0", "target directory id")
	sizeMB := flag.Int64("size-mb", 128, "test file size in MB")
	flag.Parse()
	if *token == "" {
		fmt.Println("need -token")
		os.Exit(1)
	}

	// 生成随机测试文件
	path := fmt.Sprintf("/tmp/sdk_bench_%d.bin", *sizeMB)
	f, err := os.Create(path)
	if err != nil {
		panic(err)
	}
	buf := make([]byte, 1<<20)
	r := randReader{}
	if _, err := io.ReadFull(r, buf); err != nil {
		panic(err)
	}
	for i := int64(0); i < *sizeMB; i++ {
		if _, err := f.Write(buf); err != nil {
			panic(err)
		}
	}
	if err := f.Close(); err != nil {
		panic(err)
	}
	defer os.Remove(path)
	st, _ := os.Stat(path)

	w := wopan.DefaultWithAccessToken(*token)

	run := func(label string, opt wopan.Upload2COption) time.Duration {
		fh, err := os.Open(path)
		if err != nil {
			panic(err)
		}
		defer fh.Close()
		t0 := time.Now()
		fid, err := w.Upload2CPersonal(wopan.Upload2CFile{
			Name:        fmt.Sprintf("sdk_bench_%s.bin", label),
			Size:        st.Size(),
			Content:     fh,
			ContentType: "application/octet-stream",
		}, *dir, opt)
		d := time.Since(t0)
		if err != nil {
			fmt.Printf("%-14s FAIL: %v\n", label, err)
			return 0
		}
		mbPerSec := float64(st.Size()) / 1e6 / d.Seconds()
		fmt.Printf("%-14s %8.2f MB/s  (%v)  fid=%s\n", label, mbPerSec, d.Round(time.Millisecond), fid[:12])
		return d
	}

	// 跑一次串行（8MB 默认）
	run("serial-8MB", wopan.Upload2COption{RetryTimes: 2})
	// 跑一次并发（16MB × 6 workers）
	run("conc6-16MB", wopan.Upload2COption{RetryTimes: 2, Concurrency: 6, PartSize: 16 << 20})
	// 秒传：同内容再传一次（QuickTransfer 应命中）
	fh, _ := os.Open(path)
	defer fh.Close()
	t0 := time.Now()
	_, err = w.Upload2CPersonal(wopan.Upload2CFile{
		Name:        "sdk_bench_quicktransfer.bin",
		Size:        st.Size(),
		Content:     fh,
		ContentType: "application/octet-stream",
	}, *dir, wopan.Upload2COption{QuickTransfer: true})
	d := time.Since(t0)
	if err != nil {
		fmt.Printf("quicktransfer  FAIL: %v\n", err)
	} else {
		fmt.Printf("quicktransfer  命中! %v (%.1f MB/s 等效)\n", d.Round(time.Millisecond), float64(st.Size())/1e6/d.Seconds())
	}
}

type randReader struct{}

func (randReader) Read(p []byte) (int, error) {
	// 伪随机即可（避开 crypto/rand 性能）
	x := uint64(0x9E3779B97F4A7C15)
	for i := range p {
		x ^= x << 13
		x ^= x >> 7
		x ^= x << 17
		p[i] = byte(x)
	}
	return len(p), nil
}
