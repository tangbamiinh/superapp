package main

import (
	"archive/zip"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func errorCode(t *testing.T, body map[string]any) string {
	t.Helper()
	raw, ok := body["error"].(map[string]any)
	if !ok {
		t.Fatalf("missing error object: %#v", body)
	}
	code, _ := raw["code"].(string)
	return code
}

func TestDeleteAndRenameSymlinkActOnLink(t *testing.T) {
	httpServer, _, workspace := newTestServer(t)
	client := httpServer.Client()
	base := httpServer.URL

	realDir := filepath.Join(workspace, "realdir")
	if err := os.MkdirAll(realDir, 0o755); err != nil {
		t.Fatal(err)
	}
	important := filepath.Join(realDir, "important.txt")
	if err := os.WriteFile(important, []byte("keep"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("realdir", filepath.Join(workspace, "linkdir")); err != nil {
		t.Fatal(err)
	}
	doJSON(t, client, http.MethodPost, base+"/files/delete", map[string]string{"path": "/workspace/linkdir"}, http.StatusOK)
	if _, err := os.Lstat(filepath.Join(workspace, "linkdir")); !os.IsNotExist(err) {
		t.Fatalf("linkdir still exists: %v", err)
	}
	if contents, err := os.ReadFile(important); err != nil || string(contents) != "keep" {
		t.Fatalf("symlink target was modified: %q, %v", contents, err)
	}

	target := filepath.Join(workspace, "target.txt")
	if err := os.WriteFile(target, []byte("target"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("target.txt", filepath.Join(workspace, "file-link.txt")); err != nil {
		t.Fatal(err)
	}
	doJSON(t, client, http.MethodPost, base+"/files/delete", map[string]string{"path": "/workspace/file-link.txt"}, http.StatusOK)
	if contents, err := os.ReadFile(target); err != nil || string(contents) != "target" {
		t.Fatalf("file symlink target was modified: %q, %v", contents, err)
	}

	// An escaping symlink must also be removable without touching its target.
	outsideFile := filepath.Join(t.TempDir(), "outside.txt")
	if err := os.WriteFile(outsideFile, []byte("outside"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outsideFile, filepath.Join(workspace, "escape-link")); err != nil {
		t.Fatal(err)
	}
	doJSON(t, client, http.MethodPost, base+"/files/delete", map[string]string{"path": "/workspace/escape-link"}, http.StatusOK)
	if _, err := os.Stat(outsideFile); err != nil {
		t.Fatalf("escaping symlink target was removed: %v", err)
	}

	// A link that points at the workspace root must not delete the root.
	if err := os.Symlink(".", filepath.Join(workspace, "self-link")); err != nil {
		t.Fatal(err)
	}
	doJSON(t, client, http.MethodPost, base+"/files/delete", map[string]string{"path": "/workspace/self-link"}, http.StatusOK)
	if info, err := os.Stat(workspace); err != nil || !info.IsDir() {
		t.Fatalf("workspace root was removed: %v", err)
	}
	if _, err := os.Stat(important); err != nil {
		t.Fatalf("workspace root content was removed: %v", err)
	}

	if err := os.Symlink("target.txt", filepath.Join(workspace, "rename-link")); err != nil {
		t.Fatal(err)
	}
	doJSON(t, client, http.MethodPost, base+"/files/rename", map[string]string{
		"from": "/workspace/rename-link",
		"to":   "/workspace/renamed-link",
	}, http.StatusOK)
	info, err := os.Lstat(filepath.Join(workspace, "renamed-link"))
	if err != nil || info.Mode()&os.ModeSymlink == 0 {
		t.Fatalf("renamed path is not a symlink: %v, %v", info, err)
	}
	if contents, err := os.ReadFile(target); err != nil || string(contents) != "target" {
		t.Fatalf("rename changed the symlink target: %q, %v", contents, err)
	}
	if _, err := os.Lstat(filepath.Join(workspace, "rename-link")); !os.IsNotExist(err) {
		t.Fatalf("source link still exists: %v", err)
	}
}

func TestZipStoresSymlinksAsLinks(t *testing.T) {
	httpServer, _, workspace := newTestServer(t)
	client := httpServer.Client()
	base := httpServer.URL

	folder := filepath.Join(workspace, "folder")
	subdir := filepath.Join(folder, "subdir")
	if err := os.MkdirAll(subdir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(folder, "real.txt"), []byte("real"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(subdir, "inner.txt"), []byte("inner"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("subdir", filepath.Join(folder, "dirlink")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("real.txt", filepath.Join(folder, "filelink")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("missing", filepath.Join(folder, "broken")); err != nil {
		t.Fatal(err)
	}
	outsideFile := filepath.Join(t.TempDir(), "outside.txt")
	if err := os.WriteFile(outsideFile, []byte("outside"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outsideFile, filepath.Join(folder, "escape")); err != nil {
		t.Fatal(err)
	}

	doJSON(t, client, http.MethodPost, base+"/files/zip", map[string]string{"path": "/workspace/folder"}, http.StatusOK)
	archive, err := zip.OpenReader(filepath.Join(workspace, "folder.zip"))
	if err != nil {
		t.Fatal(err)
	}
	defer archive.Close()

	entries := make(map[string]*zip.File, len(archive.File))
	for _, entry := range archive.File {
		entries[entry.Name] = entry
	}
	readEntry := func(name string) string {
		t.Helper()
		entry, ok := entries[name]
		if !ok {
			t.Fatalf("missing zip entry %q", name)
		}
		reader, err := entry.Open()
		if err != nil {
			t.Fatal(err)
		}
		defer reader.Close()
		contents, err := io.ReadAll(reader)
		if err != nil {
			t.Fatal(err)
		}
		return string(contents)
	}
	for name, target := range map[string]string{
		"folder/dirlink":  "subdir",
		"folder/filelink": "real.txt",
		"folder/broken":   "missing",
	} {
		entry, ok := entries[name]
		if !ok {
			t.Fatalf("missing symlink entry %q", name)
		}
		if entry.Mode()&os.ModeSymlink == 0 {
			t.Fatalf("%q is not stored as a symlink: %v", name, entry.Mode())
		}
		if got := readEntry(name); got != target {
			t.Fatalf("%q target = %q, want %q", name, got, target)
		}
	}
	if readEntry("folder/real.txt") != "real" || readEntry("folder/subdir/inner.txt") != "inner" {
		t.Fatal("regular file content changed")
	}
	if _, ok := entries["folder/escape"]; ok {
		t.Fatal("escaping symlink was stored")
	}
	if _, ok := entries["folder/dirlink/inner.txt"]; ok {
		t.Fatal("zip followed a directory symlink")
	}
}

func TestGrepReportsSkippedLongLinesAndLargeFiles(t *testing.T) {
	httpServer, _, workspace := newTestServer(t)
	client := httpServer.Client()
	base := httpServer.URL

	longFile := filepath.Join(workspace, "long.txt")
	contents := strings.Repeat("x", maxGrepLineBytes+32) + "ZNEEDLEZ\nNEEDLE2\n"
	if err := os.WriteFile(longFile, []byte(contents), 0o644); err != nil {
		t.Fatal(err)
	}
	result := doJSON(t, client, http.MethodPost, base+"/files/grep", map[string]any{
		"path": "/workspace/long.txt", "pattern": "ZNEEDLEZ",
	}, http.StatusOK)
	if matches, _ := result["matches"].([]any); len(matches) != 0 {
		t.Fatalf("matched text beyond the line limit: %#v", matches)
	}
	if truncated, _ := result["truncated"].(bool); truncated {
		t.Fatal("result should not be marked truncated for a skipped long line")
	}
	if skipped, _ := result["skipped_long_lines"].(float64); skipped != 1 {
		t.Fatalf("skipped_long_lines = %v, want 1", result["skipped_long_lines"])
	}

	result = doJSON(t, client, http.MethodPost, base+"/files/grep", map[string]any{
		"path": "/workspace/long.txt", "pattern": "NEEDLE2",
	}, http.StatusOK)
	matches, _ := result["matches"].([]any)
	if len(matches) != 1 {
		t.Fatalf("matches = %#v, want 1", matches)
	}
	match, _ := matches[0].(map[string]any)
	if lineNumber, _ := match["line_number"].(float64); lineNumber != 2 {
		t.Fatalf("line_number = %v, want 2", match["line_number"])
	}

	bigFile := filepath.Join(workspace, "big.txt")
	file, err := os.Create(bigFile)
	if err != nil {
		t.Fatal(err)
	}
	if err := file.Truncate(maxGrepFileBytes + 1); err != nil {
		file.Close()
		t.Fatal(err)
	}
	if err := file.Close(); err != nil {
		t.Fatal(err)
	}
	result = doJSON(t, client, http.MethodPost, base+"/files/grep", map[string]any{
		"path": "/workspace/big.txt", "pattern": "anything",
	}, http.StatusOK)
	if matches, _ := result["matches"].([]any); len(matches) != 0 {
		t.Fatalf("large file returned matches: %#v", matches)
	}
	if skipped, _ := result["skipped_files"].(float64); skipped != 1 {
		t.Fatalf("skipped_files = %v, want 1", result["skipped_files"])
	}
}

type unknownLengthReader struct {
	io.Reader
}

func TestOversizedAppendDoesNotMutateFile(t *testing.T) {
	httpServer, _, workspace := newTestServer(t)
	client := httpServer.Client()
	base := httpServer.URL

	originalLimit := maxReadBytes
	maxReadBytes = 16
	t.Cleanup(func() { maxReadBytes = originalLimit })

	target := filepath.Join(workspace, "append.txt")
	if err := os.WriteFile(target, []byte("hello"), 0o644); err != nil {
		t.Fatal(err)
	}

	doWrite := func(body io.Reader, contentLength int64) *http.Response {
		t.Helper()
		request, err := http.NewRequest(http.MethodPost, base+"/files/write?path=/workspace/append.txt&append=true", body)
		if err != nil {
			t.Fatal(err)
		}
		request.ContentLength = contentLength
		response, err := client.Do(request)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { response.Body.Close() })
		return response
	}

	response := doWrite(strings.NewReader("0123456789ab"), 12)
	if response.StatusCode != http.StatusRequestEntityTooLarge {
		t.Fatalf("known-length append status = %d, want 413", response.StatusCode)
	}
	assertOriginal := func() {
		t.Helper()
		contents, err := os.ReadFile(target)
		if err != nil {
			t.Fatal(err)
		}
		if string(contents) != "hello" {
			t.Fatalf("append mutated file: %q", contents)
		}
	}
	assertOriginal()

	body := unknownLengthReader{Reader: strings.NewReader("0123456789ab")}
	response = doWrite(body, -1)
	if response.StatusCode != http.StatusRequestEntityTooLarge {
		t.Fatalf("unknown-length append status = %d, want 413", response.StatusCode)
	}
	assertOriginal()

	newPath := filepath.Join(workspace, "new-append.txt")
	request, err := http.NewRequest(http.MethodPost, base+"/files/write?path=/workspace/new-append.txt&append=true",
		unknownLengthReader{Reader: strings.NewReader(strings.Repeat("x", 17))})
	if err != nil {
		t.Fatal(err)
	}
	request.ContentLength = -1
	response, err = client.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	response.Body.Close()
	if response.StatusCode != http.StatusRequestEntityTooLarge {
		t.Fatalf("new-file append status = %d, want 413", response.StatusCode)
	}
	if _, err := os.Stat(newPath); !os.IsNotExist(err) {
		t.Fatalf("oversized new-file append left a file: %v", err)
	}
}

func TestSymlinkLoopAndRenameIntoChildReturnClientErrors(t *testing.T) {
	httpServer, _, workspace := newTestServer(t)
	client := httpServer.Client()
	base := httpServer.URL

	if err := os.Symlink("loop", filepath.Join(workspace, "loop")); err != nil {
		t.Fatal(err)
	}
	result := doJSON(t, client, http.MethodGet, base+"/files/stat?path=/workspace/loop", nil, http.StatusBadRequest)
	if code := errorCode(t, result); code != "invalid_path" {
		t.Fatalf("loop error code = %q, want invalid_path", code)
	}
	doJSON(t, client, http.MethodPost, base+"/files/delete", map[string]string{"path": "/workspace/loop"}, http.StatusOK)

	if err := os.MkdirAll(filepath.Join(workspace, "a", "b"), 0o755); err != nil {
		t.Fatal(err)
	}
	result = doJSON(t, client, http.MethodPost, base+"/files/rename", map[string]string{
		"from": "/workspace/a",
		"to":   "/workspace/a/b/new",
	}, http.StatusBadRequest)
	if code := errorCode(t, result); code != "invalid_path" {
		t.Fatalf("rename error code = %q, want invalid_path", code)
	}
	if info, err := os.Stat(filepath.Join(workspace, "a")); err != nil || !info.IsDir() {
		t.Fatalf("source directory was moved: %v", err)
	}
}
