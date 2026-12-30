package lsp

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"testing"
)

type captureBuffer struct{ bytes.Buffer }

func (*captureBuffer) Close() error { return nil }

type failingWriter struct{ err error }

func (f *failingWriter) Write([]byte) (int, error) { return 0, f.err }

func parsePromCounter(text, name string) (int64, bool) {
	prefix := name + " "
	for _, line := range strings.Split(text, "\n") {
		if strings.HasPrefix(line, prefix) {
			v, err := strconv.ParseInt(strings.TrimSpace(strings.TrimPrefix(line, prefix)), 10, 64)
			if err == nil {
				return v, true
			}
		}
	}
	return 0, false
}

func monitorSnapshots(metricsPath, errorPath string, done <-chan struct{}) error {
	var prevMsgs, prevErrs int64
	for {
		select {
		case <-done:
			return nil
		default:
		}
		if raw, err := os.ReadFile(metricsPath); err == nil {
			msgs, okM := parsePromCounter(string(raw), "rdc_lsp_messages_total")
			errs, okE := parsePromCounter(string(raw), "rdc_lsp_write_errors_total")
			if !okM || !okE {
				return fmt.Errorf("torn metrics snapshot: %q", string(raw))
			}
			if msgs < prevMsgs || errs < prevErrs || errs > msgs {
				return fmt.Errorf("regressed metrics snapshot: prev=(%d,%d) cur=(%d,%d)", prevMsgs, prevErrs, msgs, errs)
			}
			prevMsgs, prevErrs = msgs, errs
		}
		if raw, err := os.ReadFile(errorPath); err == nil {
			var rep lspErrorReport
			if err := json.Unmarshal(raw, &rep); err != nil {
				return fmt.Errorf("torn error report JSON: %w (%q)", err, string(raw))
			}
		}
		runtime.Gosched()
	}
}

func countAnalyticsEvents(path string) (int, int, string, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return 0, 0, "", err
	}
	lines := strings.Split(strings.TrimSpace(string(raw)), "\n")
	okCount, errCount := 0, 0
	traceID := ""
	for _, line := range lines {
		var ev lspAnalyticsEvent
		if err := json.Unmarshal([]byte(line), &ev); err != nil {
			return 0, 0, "", fmt.Errorf("invalid analytics JSON line %q: %w", line, err)
		}
		if traceID == "" {
			traceID = ev.TraceID
		} else if ev.TraceID != traceID {
			return 0, 0, "", fmt.Errorf("inconsistent trace_id %q != %q", ev.TraceID, traceID)
		}
		switch ev.Event {
		case "lsp_write_message":
			okCount++
		case "lsp_write_error":
			errCount++
		}
	}
	return okCount, errCount, traceID, nil
}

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

func runConcurrentWriteWorkers(numWorkers, perWorker int) error {
	errCh := make(chan error, numWorkers*perWorker)
	var wg sync.WaitGroup
	for i := 0; i < numWorkers; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for j := 0; j < perWorker; j++ {
				if j%2 == 0 {
					if err := WriteMessage(&captureBuffer{}, &Message{JSONRPC: "2.0", Method: "initialized"}); err != nil {
						errCh <- fmt.Errorf("unexpected write error: %w", err)
					}
				} else if err := WriteMessage(&failingWriter{err: errors.New("concurrent fail")}, &Message{JSONRPC: "2.0", Method: "textDocument/hover"}); err == nil {
					errCh <- errors.New("expected write error from failingWriter")
				}
			}
		}()
	}
	wg.Wait()
	close(errCh)
	for err := range errCh {
		return err
	}
	return nil
}

func TestObservabilityConcurrentWrites(t *testing.T) {
	dir := t.TempDir()
	metricsPath := filepath.Join(dir, "lsp.prom")
	errorPath := filepath.Join(dir, "lsp-error.json")
	analyticsPath := filepath.Join(dir, "lsp-analytics.jsonl")

	// Reset cachedTraceID with RDC_TRACE_ID unset so concurrent goroutines
	// race lazy trace-ID initialization under -race.
	traceMu.Lock()
	cachedTraceID = ""
	traceMu.Unlock()
	t.Setenv("RDC_TRACE_ID", "")
	t.Setenv("RDC_LSP_METRICS_FILE", metricsPath)
	t.Setenv("RDC_LSP_ERROR_REPORT_FILE", errorPath)
	t.Setenv("RDC_LSP_ANALYTICS_FILE", analyticsPath)

	baseMsgs := lspMessagesTotal.Load()
	baseErrs := lspWriteErrorsTotal.Load()

	const numWorkers = 8
	const perWorker = 8
	done := make(chan struct{})
	monitorErrCh := make(chan error, 1)
	go func() {
		monitorErrCh <- monitorSnapshots(metricsPath, errorPath, done)
	}()

	if err := runConcurrentWriteWorkers(numWorkers, perWorker); err != nil {
		t.Error(err)
	}
	close(done)
	if err := <-monitorErrCh; err != nil {
		t.Fatal(err)
	}

	metricsRaw, err := os.ReadFile(metricsPath)
	if err != nil {
		t.Fatalf("failed to read final metrics: %v", err)
	}
	gotMsgs, okM := parsePromCounter(string(metricsRaw), "rdc_lsp_messages_total")
	gotErrs, okE := parsePromCounter(string(metricsRaw), "rdc_lsp_write_errors_total")
	wantMsgs := baseMsgs + numWorkers*perWorker
	wantErrs := baseErrs + numWorkers*(perWorker/2)
	if !okM || !okE || gotMsgs != wantMsgs || gotErrs != wantErrs {
		t.Fatalf("final metrics mismatch: got (%d,%d), want (%d,%d)", gotMsgs, gotErrs, wantMsgs, wantErrs)
	}

	okCount, errCount, traceID, err := countAnalyticsEvents(analyticsPath)
	if err != nil {
		t.Fatalf("analytics verification failed: %v", err)
	}
	if len(traceID) != 32 {
		t.Fatalf("expected 32-hex auto trace ID, got %q", traceID)
	}
	expectedHalf := numWorkers * (perWorker / 2)
	if okCount != expectedHalf || errCount != expectedHalf {
		t.Fatalf("unexpected event counts: ok=%d err=%d want=%d", okCount, errCount, expectedHalf)
	}
}

func TestObservabilityReadOnlyDirFallback(t *testing.T) {
	dir := t.TempDir()
	metricsPath := filepath.Join(dir, "lsp.prom")
	if err := os.WriteFile(metricsPath, nil, 0644); err != nil {
		t.Fatal(err)
	}
	// Verify atomic rename preserves pre-created file mode (e.g. 0644 for collectors).
	if err := writePrometheusMetrics(metricsPath); err != nil {
		t.Fatalf("atomic write failed: %v", err)
	}
	if info, err := os.Stat(metricsPath); err != nil || info.Mode().Perm() != 0644 {
		t.Fatalf("expected preserved mode 0644 after atomic write, got err=%v info=%v", err, info)
	}

	// Verify read-only parent directory falls back to in-place write on existing file.
	if err := os.Chmod(dir, 0500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(dir, 0700) })

	if err := writePrometheusMetrics(metricsPath); err != nil {
		t.Fatalf("expected fallback write to pre-created file in read-only dir to succeed: %v", err)
	}
	raw, err := os.ReadFile(metricsPath)
	if err != nil || !strings.Contains(string(raw), "rdc_lsp_messages_total") {
		t.Fatalf("unexpected fallback metrics content: err=%v raw=%q", err, string(raw))
	}
}
