package lsp

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"runtime/debug"
	"sync"
	"sync/atomic"
	"time"
)

var (
	traceMu             sync.Mutex
	cachedTraceID       string
	lspMessagesTotal    atomic.Int64
	lspWriteErrorsTotal atomic.Int64
)

type lspErrorReport struct {
	Timestamp   string   `json:"ts"`
	TraceID     string   `json:"trace_id"`
	Component   string   `json:"component"`
	Method      string   `json:"method"`
	Error       string   `json:"error"`
	Breadcrumbs []string `json:"breadcrumbs"`
	Stack       string   `json:"stack"`
}

func resolveTraceID() string {
	if envID := os.Getenv("RDC_TRACE_ID"); envID != "" {
		return envID
	}
	traceMu.Lock()
	defer traceMu.Unlock()
	if cachedTraceID != "" {
		return cachedTraceID
	}
	buf := make([]byte, 16)
	if _, err := rand.Read(buf); err == nil {
		cachedTraceID = hex.EncodeToString(buf)
	} else {
		cachedTraceID = fmt.Sprintf("%016x%016x", time.Now().UnixNano(), os.Getpid())
	}
	return cachedTraceID
}

func writePrometheusMetrics(path string) error {
	if err := os.MkdirAll(filepath.Dir(path), 0750); err != nil {
		return err
	}
	content := fmt.Sprintf(
		"# HELP rdc_lsp_messages_total Total LSP messages written by the adapter.\n"+
			"# TYPE rdc_lsp_messages_total counter\n"+
			"rdc_lsp_messages_total %d\n"+
			"# HELP rdc_lsp_write_errors_total Total LSP message write errors.\n"+
			"# TYPE rdc_lsp_write_errors_total counter\n"+
			"rdc_lsp_write_errors_total %d\n",
		lspMessagesTotal.Load(),
		lspWriteErrorsTotal.Load(),
	)
	return os.WriteFile(path, []byte(content), 0600)
}

func captureWriteError(method string, writeErr error) {
	traceID := resolveTraceID()
	processLogger.Error("LSP write failed trace_id=%s method=%s err=%v", traceID, method, writeErr)
	reportPath := os.Getenv("RDC_LSP_ERROR_REPORT_FILE")
	if reportPath == "" {
		return
	}
	report := lspErrorReport{
		Timestamp:   time.Now().UTC().Format(time.RFC3339),
		TraceID:     traceID,
		Component:   "rust-lsp",
		Method:      method,
		Error:       writeErr.Error(),
		Breadcrumbs: []string{"WriteMessage", "method=" + method},
		Stack:       string(debug.Stack()),
	}
	encoded, err := json.Marshal(report)
	if err != nil {
		return
	}
	if err := os.MkdirAll(filepath.Dir(reportPath), 0750); err != nil {
		return
	}
	_ = os.WriteFile(reportPath, append(encoded, '\n'), 0600)
}

func recordWriteResult(msg *Message, err error) {
	lspMessagesTotal.Add(1)
	if err != nil {
		lspWriteErrorsTotal.Add(1)
		method := "unknown"
		if msg != nil && msg.Method != "" {
			method = msg.Method
		}
		captureWriteError(method, err)
	}
	if metricsPath := os.Getenv("RDC_LSP_METRICS_FILE"); metricsPath != "" {
		_ = writePrometheusMetrics(metricsPath)
	}
}
