package lsp

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"runtime/debug"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	atomicTempPrefix = ".rdc-tmp-"
	// Active atomic writes finish in milliseconds; a 10m floor avoids unlinking
	// in-flight temp files from concurrent containers sharing lsp-target.
	staleTempMaxAge = 10 * time.Minute
)

var (
	traceMu             sync.Mutex
	obsMu               sync.Mutex
	staleCleanupMu      sync.Mutex
	cleanedTempDirs     = make(map[string]struct{})
	createTempFile      = os.CreateTemp
	cachedTraceID       string
	lspMessagesTotal    atomic.Int64
	lspWriteErrorsTotal atomic.Int64
)

func init() {
	cleanupConfiguredStaleTempFiles()
}

type lspErrorReport struct {
	Timestamp   string   `json:"ts"`
	TraceID     string   `json:"trace_id"`
	Component   string   `json:"component"`
	Method      string   `json:"method"`
	Error       string   `json:"error"`
	Breadcrumbs []string `json:"breadcrumbs"`
	Stack       string   `json:"stack"`
}

type lspAnalyticsEvent struct {
	Timestamp  string            `json:"timestamp"`
	Component  string            `json:"component"`
	Event      string            `json:"event"`
	TraceID    string            `json:"trace_id"`
	Properties map[string]string `json:"properties"`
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

func fallbackWriteExisting(path string, data []byte, primaryErr error) error {
	// Support pre-created writable files in read-only dirs and single-file bind
	// mounts where CreateTemp/Rename cannot operate in the parent directory.
	info, err := os.Stat(path)
	if err != nil || !info.Mode().IsRegular() {
		return primaryErr
	}
	return os.WriteFile(path, data, info.Mode().Perm())
}

func targetFileMode(path string) os.FileMode {
	if info, err := os.Stat(path); err == nil && info.Mode().IsRegular() {
		return info.Mode().Perm()
	}
	return 0600
}

func cleanupStaleTempFiles(dir string, maxAge time.Duration) error {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	now := time.Now()
	for _, entry := range entries {
		name := entry.Name()
		if !strings.HasPrefix(name, atomicTempPrefix) || !entry.Type().IsRegular() {
			continue
		}
		info, err := entry.Info()
		if err != nil || !info.Mode().IsRegular() {
			continue
		}
		if now.Sub(info.ModTime()) >= maxAge {
			_ = os.Remove(filepath.Join(dir, name))
		}
	}
	return nil
}

func cleanupStaleTempFilesOnce(dir string) {
	cleanDir := filepath.Clean(dir)
	staleCleanupMu.Lock()
	_, done := cleanedTempDirs[cleanDir]
	staleCleanupMu.Unlock()
	if done {
		return
	}
	if err := cleanupStaleTempFiles(cleanDir, staleTempMaxAge); err != nil {
		return
	}
	staleCleanupMu.Lock()
	cleanedTempDirs[cleanDir] = struct{}{}
	staleCleanupMu.Unlock()
}

func cleanupConfiguredStaleTempFiles() {
	for _, key := range []string{"RDC_LSP_METRICS_FILE", "RDC_LSP_ERROR_REPORT_FILE"} {
		if p := os.Getenv(key); p != "" {
			cleanupStaleTempFilesOnce(filepath.Dir(p))
		}
	}
}

func writeFileAtomic(path string, data []byte) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0750); err != nil {
		return err
	}
	cleanupStaleTempFilesOnce(dir)
	mode := targetFileMode(path)
	tmp, err := createTempFile(dir, atomicTempPrefix+"*")
	if err != nil {
		return fallbackWriteExisting(path, data, err)
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Chmod(mode); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		return fallbackWriteExisting(path, data, err)
	}
	cleanup = false
	return nil
}

func writePrometheusMetrics(path string) error {
	obsMu.Lock()
	defer obsMu.Unlock()
	// Load errors before total so a concurrent error increment never yields errors > total.
	writeErrors := lspWriteErrorsTotal.Load()
	messagesTotal := lspMessagesTotal.Load()
	content := fmt.Sprintf(
		"# HELP rdc_lsp_messages_total Total LSP messages written by the adapter.\n"+
			"# TYPE rdc_lsp_messages_total counter\n"+
			"rdc_lsp_messages_total %d\n"+
			"# HELP rdc_lsp_write_errors_total Total LSP message write errors.\n"+
			"# TYPE rdc_lsp_write_errors_total counter\n"+
			"rdc_lsp_write_errors_total %d\n",
		messagesTotal,
		writeErrors,
	)
	return writeFileAtomic(path, []byte(content))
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
		processLogger.Error("LSP error report marshal failed trace_id=%s err=%v", traceID, err)
		return
	}
	obsMu.Lock()
	err = writeFileAtomic(reportPath, append(encoded, '\n'))
	obsMu.Unlock()
	if err != nil {
		processLogger.Error("LSP error report write failed trace_id=%s path=%s err=%v", traceID, reportPath, err)
	}
}

func recordAnalyticsEvent(event, detail string) {
	analyticsPath := os.Getenv("RDC_LSP_ANALYTICS_FILE")
	if analyticsPath == "" {
		return
	}
	traceID := resolveTraceID()
	payload := lspAnalyticsEvent{
		Timestamp:  time.Now().UTC().Format(time.RFC3339),
		Component:  "rust-lsp",
		Event:      event,
		TraceID:    traceID,
		Properties: map[string]string{"detail": detail},
	}
	encoded, err := json.Marshal(payload)
	if err != nil {
		processLogger.Error("LSP analytics marshal failed trace_id=%s err=%v", traceID, err)
		return
	}
	obsMu.Lock()
	defer obsMu.Unlock()
	if err := os.MkdirAll(filepath.Dir(analyticsPath), 0750); err != nil {
		processLogger.Error("LSP analytics mkdir failed trace_id=%s path=%s err=%v", traceID, analyticsPath, err)
		return
	}
	f, err := os.OpenFile(analyticsPath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0600)
	if err != nil {
		processLogger.Error("LSP analytics open failed trace_id=%s path=%s err=%v", traceID, analyticsPath, err)
		return
	}
	_, writeErr := f.Write(append(encoded, '\n'))
	closeErr := f.Close()
	if writeErr != nil {
		processLogger.Error("LSP analytics write failed trace_id=%s path=%s err=%v", traceID, analyticsPath, writeErr)
	} else if closeErr != nil {
		processLogger.Error("LSP analytics close failed trace_id=%s path=%s err=%v", traceID, analyticsPath, closeErr)
	}
}

func recordWriteResult(msg *Message, err error) {
	lspMessagesTotal.Add(1)
	method := "unknown"
	if msg != nil && msg.Method != "" {
		method = msg.Method
	}
	if err != nil {
		lspWriteErrorsTotal.Add(1)
		captureWriteError(method, err)
		recordAnalyticsEvent("lsp_write_error", method)
	} else {
		recordAnalyticsEvent("lsp_write_message", method)
	}
	if metricsPath := os.Getenv("RDC_LSP_METRICS_FILE"); metricsPath != "" {
		if writeErr := writePrometheusMetrics(metricsPath); writeErr != nil {
			processLogger.Error("LSP metrics write failed trace_id=%s path=%s err=%v", resolveTraceID(), metricsPath, writeErr)
		}
	}
}
