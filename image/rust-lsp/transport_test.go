package lsp

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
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

type snapshotCounts struct {
	metrics int
	errors  int
}

type monitorResult struct {
	counts snapshotCounts
	err    error
}

func findTempFiles(dir string) ([]string, error) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil, err
	}
	var leftover []string
	for _, entry := range entries {
		if strings.HasPrefix(entry.Name(), atomicTempPrefix) {
			leftover = append(leftover, entry.Name())
		}
	}
	return leftover, nil
}

func verifyNoTempFiles(dir string) error {
	leftover, err := findTempFiles(dir)
	if err != nil {
		return fmt.Errorf("read dir %s: %w", dir, err)
	}
	if len(leftover) != 0 {
		return fmt.Errorf("leftover temp files in %s: %v", dir, leftover)
	}
	return nil
}

func readMetricsSnapshot(path string, seen bool, prevMsgs, prevErrs *int64) (bool, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		if !seen && errors.Is(err, os.ErrNotExist) {
			return false, nil
		}
		return false, fmt.Errorf("read metrics snapshot: %w", err)
	}
	msgs, okM := parsePromCounter(string(raw), "rdc_lsp_messages_total")
	errs, okE := parsePromCounter(string(raw), "rdc_lsp_write_errors_total")
	if !okM || !okE {
		return false, fmt.Errorf("torn metrics snapshot: %q", string(raw))
	}
	if msgs < *prevMsgs || errs < *prevErrs || errs > msgs {
		return false, fmt.Errorf("regressed metrics snapshot: prev=(%d,%d) cur=(%d,%d)", *prevMsgs, *prevErrs, msgs, errs)
	}
	*prevMsgs, *prevErrs = msgs, errs
	return true, nil
}

func readErrorSnapshot(path string, seen bool) (bool, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		if !seen && errors.Is(err, os.ErrNotExist) {
			return false, nil
		}
		return false, fmt.Errorf("read error report snapshot: %w", err)
	}
	var rep lspErrorReport
	if err := json.Unmarshal(raw, &rep); err != nil {
		return false, fmt.Errorf("torn error report JSON: %w (%q)", err, string(raw))
	}
	return true, nil
}

func pollSnapshots(metricsPath, errorPath string, counts *snapshotCounts, prevMsgs, prevErrs *int64) error {
	ok, err := readMetricsSnapshot(metricsPath, counts.metrics > 0, prevMsgs, prevErrs)
	if err != nil {
		return err
	}
	if ok {
		counts.metrics++
	}
	ok, err = readErrorSnapshot(errorPath, counts.errors > 0)
	if err != nil {
		return err
	}
	if ok {
		counts.errors++
	}
	return nil
}

func monitorSnapshots(metricsPath, errorPath string, started, bothObserved chan<- struct{}, done <-chan struct{}) (snapshotCounts, error) {
	var counts snapshotCounts
	var prevMsgs, prevErrs int64
	if started != nil {
		close(started)
	}
	for {
		if err := pollSnapshots(metricsPath, errorPath, &counts, &prevMsgs, &prevErrs); err != nil {
			return counts, err
		}
		if bothObserved != nil && counts.metrics > 0 && counts.errors > 0 {
			close(bothObserved)
			bothObserved = nil
		}
		select {
		case <-done:
			if counts.metrics == 0 || counts.errors == 0 {
				return counts, fmt.Errorf("incomplete snapshot monitoring: metrics_reads=%d error_reads=%d (want >=1 each)", counts.metrics, counts.errors)
			}
			return counts, nil
		default:
			runtime.Gosched()
		}
	}
}

func verifyFinalMetrics(metricsPath string, wantMsgs, wantErrs int64) error {
	metricsRaw, err := os.ReadFile(metricsPath)
	if err != nil {
		return fmt.Errorf("failed to read final metrics: %w", err)
	}
	gotMsgs, okM := parsePromCounter(string(metricsRaw), "rdc_lsp_messages_total")
	gotErrs, okE := parsePromCounter(string(metricsRaw), "rdc_lsp_write_errors_total")
	if !okM || !okE || gotMsgs != wantMsgs || gotErrs != wantErrs {
		return fmt.Errorf("final metrics mismatch: got (%d,%d), want (%d,%d)", gotMsgs, gotErrs, wantMsgs, wantErrs)
	}
	return nil
}

func verifyFinalAnalytics(analyticsPath string, wantHalf int) error {
	okCount, errCount, traceID, err := countAnalyticsEvents(analyticsPath)
	if err != nil {
		return fmt.Errorf("analytics verification failed: %w", err)
	}
	if len(traceID) != 32 {
		return fmt.Errorf("expected 32-hex auto trace ID, got %q", traceID)
	}
	if okCount != wantHalf || errCount != wantHalf {
		return fmt.Errorf("unexpected event counts: ok=%d err=%d want=%d", okCount, errCount, wantHalf)
	}
	return nil
}

func pathExists(path string) (bool, error) {
	_, err := os.Lstat(path)
	if err == nil {
		return true, nil
	}
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	return false, err
}

func prepareModeFile(path string, content []byte, mode os.FileMode) (os.FileInfo, error) {
	if err := os.WriteFile(path, content, mode); err != nil {
		return nil, err
	}
	if err := os.Chmod(path, mode); err != nil {
		return nil, err
	}
	return os.Stat(path)
}

func dirEnforcesReadOnly(dir string) (bool, error) {
	probe, err := os.CreateTemp(dir, ".rdc-probe-*")
	if err != nil {
		return true, nil
	}
	name := probe.Name()
	_ = probe.Close()
	if rmErr := os.Remove(name); rmErr != nil {
		return false, rmErr
	}
	return false, nil
}

func stubCreateTempPermissionDenied() func() {
	orig := createTempFile
	createTempFile = func(string, string) (*os.File, error) {
		return nil, os.ErrPermission
	}
	return func() { createTempFile = orig }
}

func setSymlinkModTime(path string, modTime time.Time) error {
	// Use touch -h so the symlink's own mtime is backdated without following it
	// and without relying on unsafe/syscall direct imports across architectures.
	out, err := exec.Command("touch", "-h", "-d", fmt.Sprintf("@%d", modTime.Unix()), path).CombinedOutput()
	if err != nil {
		return fmt.Errorf("touch -h %s: %w (%s)", path, err, strings.TrimSpace(string(out)))
	}
	return nil
}

func withEnvOverrides(base []string, overrides map[string]string) []string {
	out := make([]string, 0, len(base)+len(overrides))
	for _, kv := range base {
		k, _, _ := strings.Cut(kv, "=")
		if _, replaced := overrides[k]; replaced {
			continue
		}
		out = append(out, kv)
	}
	for k, v := range overrides {
		out = append(out, k+"="+v)
	}
	return out
}

func writeFileWithModTime(path string, content []byte, modTime time.Time) error {
	if err := os.WriteFile(path, content, 0600); err != nil {
		return err
	}
	return os.Chtimes(path, modTime, modTime)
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
	const perWave = 4
	started := make(chan struct{})
	bothObserved := make(chan struct{})
	done := make(chan struct{})
	monitorCh := make(chan monitorResult, 1)
	go func() {
		counts, err := monitorSnapshots(metricsPath, errorPath, started, bothObserved, done)
		monitorCh <- monitorResult{counts: counts, err: err}
	}()
	<-started

	if err := runConcurrentWriteWorkers(numWorkers, perWave); err != nil {
		t.Error(err)
	}
	select {
	case <-bothObserved:
	case mon := <-monitorCh:
		t.Fatalf("monitor exited early: counts=%+v err=%v", mon.counts, mon.err)
	case <-time.After(2 * time.Second):
		t.Error("timed out waiting for monitor to read both metrics and error-report snapshots")
	}
	if err := runConcurrentWriteWorkers(numWorkers, perWave); err != nil {
		t.Error(err)
	}
	close(done)
	mon := <-monitorCh
	if mon.err != nil {
		t.Fatal(mon.err)
	}
	if mon.counts.metrics == 0 || mon.counts.errors == 0 {
		t.Fatalf("expected >=1 snapshot read per file, got metrics=%d errors=%d", mon.counts.metrics, mon.counts.errors)
	}

	wantMsgs := baseMsgs + numWorkers*(perWave*2)
	wantErrs := baseErrs + numWorkers*perWave
	if err := verifyFinalMetrics(metricsPath, wantMsgs, wantErrs); err != nil {
		t.Fatal(err)
	}
	if err := verifyFinalAnalytics(analyticsPath, numWorkers*perWave); err != nil {
		t.Fatal(err)
	}
	if err := verifyNoTempFiles(dir); err != nil {
		t.Fatal(err)
	}
}

func TestObservabilityMonitorRequiresSnapshots(t *testing.T) {
	dir := t.TempDir()
	metricsPath := filepath.Join(dir, "lsp.prom")
	errorPath := filepath.Join(dir, "lsp-error.json")
	missingMetrics := filepath.Join(dir, "missing.prom")
	missingError := filepath.Join(dir, "missing-error.json")

	metricsData := "# TYPE rdc_lsp_messages_total counter\nrdc_lsp_messages_total 1\n# TYPE rdc_lsp_write_errors_total counter\nrdc_lsp_write_errors_total 0\n"
	if err := os.WriteFile(metricsPath, []byte(metricsData), 0600); err != nil {
		t.Fatal(err)
	}
	errorData := "{\"ts\":\"2026-01-01T00:00:00Z\",\"trace_id\":\"abc\",\"component\":\"rust-lsp\",\"method\":\"hover\",\"error\":\"eof\"}\n"
	if err := os.WriteFile(errorPath, []byte(errorData), 0600); err != nil {
		t.Fatal(err)
	}

	closedDone := make(chan struct{})
	close(closedDone)

	cases := []struct {
		name        string
		metricsPath string
		errorPath   string
		wantMetrics int
		wantErrors  int
		wantErr     bool
	}{
		{"neither exists", missingMetrics, missingError, 0, 0, true},
		{"only metrics exists", metricsPath, missingError, 1, 0, true},
		{"only error exists", missingMetrics, errorPath, 0, 1, true},
		{"both exist", metricsPath, errorPath, 1, 1, false},
	}
	for _, tc := range cases {
		counts, err := monitorSnapshots(tc.metricsPath, tc.errorPath, nil, nil, closedDone)
		if (err != nil) != tc.wantErr {
			t.Fatalf("%s: got err=%v, wantErr=%v", tc.name, err, tc.wantErr)
		}
		if counts.metrics != tc.wantMetrics || counts.errors != tc.wantErrors {
			t.Fatalf("%s: got counts=%+v, want (%d,%d)", tc.name, counts, tc.wantMetrics, tc.wantErrors)
		}
	}
}

func TestObservabilityWriteFileAtomic(t *testing.T) {
	dir := t.TempDir()
	newPath := filepath.Join(dir, "new.prom")
	if err := writeFileAtomic(newPath, []byte("first\n")); err != nil {
		t.Fatalf("writeFileAtomic new file failed: %v", err)
	}
	info, err := os.Stat(newPath)
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("expected new file mode 0600, got err=%v info=%v", err, info)
	}
	if raw, err := os.ReadFile(newPath); err != nil || string(raw) != "first\n" {
		t.Fatalf("unexpected new file content: err=%v raw=%q", err, string(raw))
	}
	if err := verifyNoTempFiles(dir); err != nil {
		t.Fatal(err)
	}

	nestedPath := filepath.Join(dir, "nested", "metrics.prom")
	if err := writeFileAtomic(nestedPath, []byte("nested\n")); err != nil {
		t.Fatalf("writeFileAtomic nested file failed: %v", err)
	}
	nestedInfo, err := os.Stat(nestedPath)
	if err != nil || nestedInfo.Mode().Perm() != 0o600 {
		t.Fatalf("expected nested new file mode 0600, got err=%v info=%v", err, nestedInfo)
	}
	if err := verifyNoTempFiles(filepath.Dir(nestedPath)); err != nil {
		t.Fatal(err)
	}
}

func TestObservabilityWriteFileAtomicPreservesMode(t *testing.T) {
	dir := t.TempDir()
	metricsPath := filepath.Join(dir, "lsp.prom")
	beforeAtomic, err := prepareModeFile(metricsPath, []byte("initial\n"), 0644)
	if err != nil {
		t.Fatal(err)
	}

	if err := writeFileAtomic(metricsPath, []byte("atomic\n")); err != nil {
		t.Fatalf("atomic overwrite failed: %v", err)
	}
	afterAtomic, err := os.Stat(metricsPath)
	if err != nil || afterAtomic.Mode().Perm() != 0644 {
		t.Fatalf("expected preserved mode 0644 after atomic write, got err=%v info=%v", err, afterAtomic)
	}
	if os.SameFile(beforeAtomic, afterAtomic) {
		t.Fatal("expected atomic rename to replace file inode")
	}
	if err := verifyNoTempFiles(dir); err != nil {
		t.Fatal(err)
	}

	primaryErr := errors.New("simulated rename error")
	if err := fallbackWriteExisting(metricsPath, []byte("in-place\n"), primaryErr); err != nil {
		t.Fatalf("fallbackWriteExisting on regular file failed: %v", err)
	}
	afterFallback, err := os.Stat(metricsPath)
	if err != nil || !os.SameFile(afterAtomic, afterFallback) {
		t.Fatalf("expected fallbackWriteExisting to overwrite in place, got err=%v", err)
	}
	if err := fallbackWriteExisting(filepath.Join(dir, "missing.prom"), []byte("x"), primaryErr); !errors.Is(err, primaryErr) {
		t.Fatalf("expected primaryErr for missing target, got %v", err)
	}
}

func TestObservabilityWriteFileAtomicFailures(t *testing.T) {
	dir := t.TempDir()

	// Existing directory target succeeds through CreateTemp/Write/Chmod/Close
	// and fails at Rename, exercising deferred .rdc-tmp-* cleanup even as root.
	targetDir := filepath.Join(dir, "existing-dir")
	if err := os.Mkdir(targetDir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := writeFileAtomic(targetDir, []byte("blocked")); err == nil {
		t.Fatal("expected writeFileAtomic to fail when target is a directory")
	}
	if err := verifyNoTempFiles(dir); err != nil {
		t.Fatal(err)
	}

	// Regular file as parent directory fails at MkdirAll.
	blocker := filepath.Join(dir, "not-a-dir")
	if err := os.WriteFile(blocker, []byte("x"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := writeFileAtomic(filepath.Join(blocker, "child.prom"), []byte("blocked")); err == nil {
		t.Fatal("expected writeFileAtomic to fail when parent path is a regular file")
	}
	if err := verifyNoTempFiles(dir); err != nil {
		t.Fatal(err)
	}

	roDir := t.TempDir()
	if err := os.Chmod(roDir, 0500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(roDir, 0700) })
	enforced, err := dirEnforcesReadOnly(roDir)
	if err != nil {
		t.Fatal(err)
	}
	if !enforced {
		if os.Geteuid() != 0 {
			t.Fatal("0500 directory unexpectedly permitted file creation for non-root user")
		}
		t.Cleanup(stubCreateTempPermissionDenied())
	}
	if err := writeFileAtomic(filepath.Join(roDir, "missing.prom"), []byte("blocked")); err == nil {
		t.Fatal("expected writeFileAtomic to fail for new file in read-only dir")
	}
	if err := verifyNoTempFiles(roDir); err != nil {
		t.Fatal(err)
	}
}

type staleTempFixture struct {
	stalePath  string
	activePath string
	keepPath   string
	tmpDirPath string
	linkPath   string
}

func seedStaleTempFixtures(dir string, staleTime, recentTime time.Time) (staleTempFixture, error) {
	fx := staleTempFixture{
		stalePath:  filepath.Join(dir, atomicTempPrefix+"stale"),
		activePath: filepath.Join(dir, atomicTempPrefix+"active"),
		keepPath:   filepath.Join(dir, "keep.txt"),
		tmpDirPath: filepath.Join(dir, atomicTempPrefix+"dir"),
		linkPath:   filepath.Join(dir, atomicTempPrefix+"link"),
	}
	if err := writeFileWithModTime(fx.stalePath, []byte("stale"), staleTime); err != nil {
		return fx, err
	}
	if err := writeFileWithModTime(fx.activePath, []byte("active"), recentTime); err != nil {
		return fx, err
	}
	if err := writeFileWithModTime(fx.keepPath, []byte("keep"), staleTime); err != nil {
		return fx, err
	}
	if err := os.Mkdir(fx.tmpDirPath, 0700); err != nil {
		return fx, err
	}
	if err := os.Chtimes(fx.tmpDirPath, staleTime, staleTime); err != nil {
		return fx, err
	}
	if err := os.Symlink(fx.keepPath, fx.linkPath); err != nil {
		return fx, err
	}
	if err := setSymlinkModTime(fx.linkPath, staleTime); err != nil {
		return fx, fmt.Errorf("setSymlinkModTime: %w", err)
	}
	linkInfo, err := os.Lstat(fx.linkPath)
	if err != nil || time.Since(linkInfo.ModTime()) < staleTempMaxAge {
		return fx, fmt.Errorf("expected backdated symlink mtime >= %v, got err=%v info=%v", staleTempMaxAge, err, linkInfo)
	}
	return fx, nil
}

func TestObservabilityStaleTempCleanup(t *testing.T) {
	dir := t.TempDir()
	// Pin the 10-minute safety floor with literal durations so shrinking
	// staleTempMaxAge (e.g. to seconds) fails this test.
	staleTime := time.Now().Add(-11 * time.Minute)
	recentTime := time.Now().Add(-9 * time.Minute)

	fx, err := seedStaleTempFixtures(dir, staleTime, recentTime)
	if err != nil {
		t.Fatal(err)
	}

	metricsPath := filepath.Join(dir, "metrics.prom")
	if err := writeFileAtomic(metricsPath, []byte("ok\n")); err != nil {
		t.Fatalf("writeFileAtomic failed: %v", err)
	}

	checks := []struct {
		path string
		want bool
	}{
		{fx.stalePath, false},
		{fx.activePath, true},
		{fx.keepPath, true},
		{fx.tmpDirPath, true},
		{fx.linkPath, true},
	}
	for _, chk := range checks {
		got, err := pathExists(chk.path)
		if err != nil || got != chk.want {
			t.Fatalf("path %s: exists=%v err=%v, want %v", filepath.Base(chk.path), got, err, chk.want)
		}
	}
	if raw, err := os.ReadFile(fx.linkPath); err != nil || string(raw) != "keep" {
		t.Fatalf("expected symlink target to remain intact through link: err=%v raw=%q", err, string(raw))
	}

	// Verify once-per-dir short-circuit: a second write to the same dir does not rescan.
	lateStale := filepath.Join(dir, atomicTempPrefix+"late")
	if err := writeFileWithModTime(lateStale, []byte("late"), staleTime); err != nil {
		t.Fatal(err)
	}
	if err := writeFileAtomic(metricsPath, []byte("ok2\n")); err != nil {
		t.Fatalf("second writeFileAtomic failed: %v", err)
	}
	if exists, err := pathExists(lateStale); err != nil || !exists {
		t.Fatalf("expected once-per-dir short-circuit to skip rescan, got exists=%v err=%v", exists, err)
	}
}

func TestObservabilityInitStaleTempCleanup(t *testing.T) {
	staleTime := time.Now().Add(-11 * time.Minute)
	recentTime := time.Now().Add(-9 * time.Minute)

	metricsDir := t.TempDir()
	errorDir := t.TempDir()
	metricsStale := filepath.Join(metricsDir, atomicTempPrefix+"stale")
	metricsActive := filepath.Join(metricsDir, atomicTempPrefix+"active")
	errorStale := filepath.Join(errorDir, atomicTempPrefix+"stale")

	if err := writeFileWithModTime(metricsStale, []byte("stale"), staleTime); err != nil {
		t.Fatal(err)
	}
	if err := writeFileWithModTime(metricsActive, []byte("active"), recentTime); err != nil {
		t.Fatal(err)
	}
	if err := writeFileWithModTime(errorStale, []byte("stale"), staleTime); err != nil {
		t.Fatal(err)
	}

	// Re-exec the test binary matching zero tests so package init() runs with configured env vars.
	cmd := exec.Command(os.Args[0], "-test.run=^$")
	cmd.Env = withEnvOverrides(os.Environ(), map[string]string{
		"RDC_LSP_METRICS_FILE":      filepath.Join(metricsDir, "lsp.prom"),
		"RDC_LSP_ERROR_REPORT_FILE": filepath.Join(errorDir, "lsp-error.json"),
	})
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("init cleanup subprocess failed: %v\n%s", err, string(out))
	}

	initChecks := []struct {
		path string
		want bool
	}{
		{metricsStale, false},
		{metricsActive, true},
		{errorStale, false},
	}
	for _, chk := range initChecks {
		got, err := pathExists(chk.path)
		if err != nil || got != chk.want {
			t.Fatalf("post-init %s: exists=%v err=%v, want %v", chk.path, got, err, chk.want)
		}
	}

	// A failed ReadDir (e.g. non-existent dir at init()) must not permanently suppress cleanup.
	delayedDir := filepath.Join(t.TempDir(), "created-later")
	cleanupStaleTempFilesOnce(delayedDir)
	if err := os.MkdirAll(delayedDir, 0700); err != nil {
		t.Fatal(err)
	}
	delayedStale := filepath.Join(delayedDir, atomicTempPrefix+"delayed")
	if err := writeFileWithModTime(delayedStale, []byte("stale"), staleTime); err != nil {
		t.Fatal(err)
	}
	if err := writeFileAtomic(filepath.Join(delayedDir, "lsp.prom"), []byte("ok\n")); err != nil {
		t.Fatalf("writeFileAtomic into delayed dir failed: %v", err)
	}
	if err := verifyNoTempFiles(delayedDir); err != nil {
		t.Fatal(err)
	}
}

func TestObservabilityReadOnlyDirFallback(t *testing.T) {
	dir := t.TempDir()
	metricsPath := filepath.Join(dir, "lsp.prom")
	beforeInfo, err := prepareModeFile(metricsPath, []byte("stale-before-fallback\n"), 0644)
	if err != nil {
		t.Fatal(err)
	}

	// Verify read-only parent directory falls back to in-place write on existing file.
	if err := os.Chmod(dir, 0500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(dir, 0700) })

	enforced, err := dirEnforcesReadOnly(dir)
	if err != nil {
		t.Fatal(err)
	}
	if !enforced {
		if os.Geteuid() != 0 {
			t.Fatal("0500 directory unexpectedly permitted file creation for non-root user")
		}
		// Root with CAP_DAC_OVERRIDE (e.g. docker build) ignores 0500 dir mode;
		// stub CreateTemp with EACCES so the real in-place fallback runs without skipping.
		t.Cleanup(stubCreateTempPermissionDenied())
	}

	if err := writePrometheusMetrics(metricsPath); err != nil {
		t.Fatalf("expected fallback write to pre-created file in read-only dir to succeed: %v", err)
	}
	afterInfo, err := os.Stat(metricsPath)
	if err != nil {
		t.Fatal(err)
	}
	if !os.SameFile(beforeInfo, afterInfo) {
		t.Fatal("expected in-place fallback write to preserve file inode instead of renaming")
	}
	if afterInfo.Mode().Perm() != 0644 {
		t.Fatalf("expected preserved mode 0644 after fallback write, got %o", afterInfo.Mode().Perm())
	}
	raw, err := os.ReadFile(metricsPath)
	if err != nil || !strings.HasPrefix(string(raw), "# HELP rdc_lsp_messages_total") {
		t.Fatalf("unexpected fallback metrics content: err=%v raw=%q", err, string(raw))
	}
	if err := verifyNoTempFiles(dir); err != nil {
		t.Fatal(err)
	}
}
