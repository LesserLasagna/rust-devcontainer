package lsp

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
)

type captureBuffer struct{ bytes.Buffer }

func (*captureBuffer) Close() error { return nil }

type failingWriter struct{ err error }

func (f *failingWriter) Write([]byte) (int, error) { return 0, f.err }

func TestSavedChangesNotifyCheckOnSave(t *testing.T) {
	path := filepath.Join(t.TempDir(), "lib.rs")
	uri := "file://" + path
	output := &captureBuffer{}
	client := &Client{
		stdin: output,
		openFiles: map[string]*OpenFileInfo{
			uri: {Version: 1},
		},
	}
	for _, text := range []string{
		`pub fn value() -> u8 { "bad" }`,
		`pub fn value() -> u8 { 1 }`,
		`pub fn value() -> u16 { "bad again" }`,
		`pub fn value() -> u16 { 2 }`,
	} {
		if err := os.WriteFile(path, []byte(text), 0600); err != nil {
			t.Fatal(err)
		}
		output.Reset()
		if err := client.NotifyChange(context.Background(), path); err != nil {
			t.Fatal(err)
		}
		wire := output.String()
		change := strings.Index(wire, `"method":"textDocument/didChange"`)
		save := strings.Index(wire, `"method":"textDocument/didSave"`)
		if change < 0 || save <= change {
			t.Fatal("saved disk changes must emit didChange followed by didSave")
		}
	}
}

// Each LSP frame spans a header write and a body write. Force a scheduling
// opportunity between them, as the watcher and request handlers can do.
type frameWriter struct {
	mu          sync.Mutex
	pending     int
	interleaved bool
}

func (w *frameWriter) Write(data []byte) (int, error) {
	w.mu.Lock()
	if strings.HasPrefix(string(data), "Content-Length:") {
		if w.pending != 0 {
			w.interleaved = true
		}
		w.pending++
	} else {
		w.pending--
	}
	w.mu.Unlock()
	runtime.Gosched()
	return len(data), nil
}

func TestConcurrentFramesStayAtomic(t *testing.T) {
	w := &frameWriter{}
	var workers sync.WaitGroup
	for i := 0; i < 32; i++ {
		workers.Add(1)
		go func() {
			defer workers.Done()
			for j := 0; j < 20; j++ {
				if err := WriteMessage(w, &Message{JSONRPC: "2.0", Method: "initialized"}); err != nil {
					t.Error(err)
				}
			}
		}()
	}
	workers.Wait()
	if w.interleaved || w.pending != 0 {
		t.Fatal("concurrent LSP headers and bodies interleaved")
	}
}

func TestObservabilityTraceMetricsAndErrorContext(t *testing.T) {
	dir := t.TempDir()
	metricsPath := filepath.Join(dir, "lsp.prom")
	errorPath := filepath.Join(dir, "lsp-error.json")

	t.Setenv("RDC_TRACE_ID", "")
	autoTrace := resolveTraceID()
	if len(autoTrace) != 32 {
		t.Fatalf("expected 32-hex auto trace ID, got %q", autoTrace)
	}

	const traceID = "0123456789abcdef0123456789abcdef"
	t.Setenv("RDC_TRACE_ID", traceID)
	t.Setenv("RDC_LSP_METRICS_FILE", metricsPath)
	t.Setenv("RDC_LSP_ERROR_REPORT_FILE", errorPath)

	buf := &captureBuffer{}
	if err := WriteMessage(buf, &Message{JSONRPC: "2.0", Method: "initialized"}); err != nil {
		t.Fatalf("unexpected write error: %v", err)
	}

	failErr := errors.New("broken pipe")
	if err := WriteMessage(&failingWriter{err: failErr}, &Message{JSONRPC: "2.0", Method: "textDocument/hover"}); err == nil {
		t.Fatal("expected write error from failingWriter")
	}

	metricsRaw, err := os.ReadFile(metricsPath)
	if err != nil {
		t.Fatalf("failed to read Prometheus metrics: %v", err)
	}
	metricsText := string(metricsRaw)
	if !strings.Contains(metricsText, "# TYPE rdc_lsp_messages_total counter") ||
		!strings.Contains(metricsText, "# TYPE rdc_lsp_write_errors_total counter") {
		t.Fatalf("missing Prometheus counters in %q", metricsText)
	}

	reportRaw, err := os.ReadFile(errorPath)
	if err != nil {
		t.Fatalf("failed to read error report: %v", err)
	}
	var report lspErrorReport
	if err := json.Unmarshal(reportRaw, &report); err != nil {
		t.Fatalf("invalid error report JSON: %v", err)
	}
	if report.TraceID != traceID || report.Method != "textDocument/hover" || !strings.Contains(report.Error, "broken pipe") {
		t.Fatalf("unexpected error report fields: %+v", report)
	}
	if len(report.Breadcrumbs) == 0 || !strings.Contains(report.Stack, "WriteMessage") {
		t.Fatalf("expected breadcrumbs and Go stack trace, got: %+v", report)
	}
}

func TestAnalyticsEventRecording(t *testing.T) {
	analyticsPath := filepath.Join(t.TempDir(), "lsp-analytics.jsonl")
	const traceID = "fedcba9876543210fedcba9876543210"
	t.Setenv("RDC_TRACE_ID", traceID)
	t.Setenv("RDC_LSP_ANALYTICS_FILE", analyticsPath)

	buf := &captureBuffer{}
	if err := WriteMessage(buf, &Message{JSONRPC: "2.0", Method: "initialized"}); err != nil {
		t.Fatalf("unexpected write error: %v", err)
	}
	if err := WriteMessage(&failingWriter{err: errors.New("eof")}, &Message{JSONRPC: "2.0", Method: "textDocument/definition"}); err == nil {
		t.Fatal("expected write error")
	}

	raw, err := os.ReadFile(analyticsPath)
	if err != nil {
		t.Fatalf("failed to read analytics JSONL: %v", err)
	}
	lines := strings.Split(strings.TrimSpace(string(raw)), "\n")
	if len(lines) != 2 {
		t.Fatalf("expected 2 analytics lines, got %d: %q", len(lines), string(raw))
	}
	var first, second lspAnalyticsEvent
	if err := json.Unmarshal([]byte(lines[0]), &first); err != nil {
		t.Fatalf("invalid first analytics JSON: %v", err)
	}
	if err := json.Unmarshal([]byte(lines[1]), &second); err != nil {
		t.Fatalf("invalid second analytics JSON: %v", err)
	}
	if first.Event != "lsp_write_message" || first.Properties["detail"] != "initialized" || first.TraceID != traceID {
		t.Fatalf("unexpected first analytics event: %+v", first)
	}
	if second.Event != "lsp_write_error" || second.Properties["detail"] != "textDocument/definition" || second.TraceID != traceID {
		t.Fatalf("unexpected second analytics event: %+v", second)
	}
}
