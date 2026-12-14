package lsp

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
)

type captureBuffer struct{ bytes.Buffer }

func (*captureBuffer) Close() error { return nil }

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
