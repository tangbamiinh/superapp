package main

import (
	"archive/zip"
	"bytes"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

func newTestServer(t *testing.T) (*httptest.Server, *agentServer, string) {
	t.Helper()
	root := t.TempDir()
	workspace := filepath.Join(root, "workspace")
	chat := filepath.Join(workspace, ".kelivo", "chat")
	tmp := filepath.Join(root, "tmp")
	for _, directory := range []string{workspace, chat, tmp} {
		if err := os.MkdirAll(directory, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	paths := newPathResolver(workspace, chat, tmp)
	server := newAgentServer(paths)
	httpServer := httptest.NewServer(server.mux())
	t.Cleanup(httpServer.Close)
	return httpServer, server, workspace
}

func doJSON(t *testing.T, client *http.Client, method, url string, body any, expected int) map[string]any {
	t.Helper()
	var reader io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			t.Fatal(err)
		}
		reader = bytes.NewReader(raw)
	}
	request, err := http.NewRequest(method, url, reader)
	if err != nil {
		t.Fatal(err)
	}
	if body != nil {
		request.Header.Set("Content-Type", "application/json")
	}
	response, err := client.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	raw, _ := io.ReadAll(response.Body)
	if response.StatusCode != expected {
		t.Fatalf("%s %s: got %d expected %d: %s", method, url, response.StatusCode, expected, raw)
	}
	var result map[string]any
	if len(raw) > 0 {
		if err := json.Unmarshal(raw, &result); err != nil {
			t.Fatalf("invalid JSON: %s", raw)
		}
	}
	return result
}

func doScopedJSON(
	t *testing.T,
	client *http.Client,
	method, url string,
	body any,
	scope string,
	expected int,
) map[string]any {
	t.Helper()
	var reader io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			t.Fatal(err)
		}
		reader = bytes.NewReader(raw)
	}
	request, err := http.NewRequest(method, url, reader)
	if err != nil {
		t.Fatal(err)
	}
	if body != nil {
		request.Header.Set("Content-Type", "application/json")
	}
	if scope != "" {
		request.Header.Set(chatScopeHeader, scope)
	}
	response, err := client.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	raw, _ := io.ReadAll(response.Body)
	if response.StatusCode != expected {
		t.Fatalf("%s %s: got %d expected %d: %s", method, url, response.StatusCode, expected, raw)
	}
	var result map[string]any
	if len(raw) > 0 && json.Valid(raw) {
		_ = json.Unmarshal(raw, &result)
	}
	return result
}

func TestFileSafetyGuards(t *testing.T) {
	httpServer, _, workspace := newTestServer(t)
	client := httpServer.Client()
	base := httpServer.URL

	if err := os.MkdirAll(filepath.Join(workspace, "src", "sub"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(workspace, "src", "file.txt"), []byte("source"), 0o644); err != nil {
		t.Fatal(err)
	}
	doJSON(t, client, http.MethodPost, base+"/files/copy",
		map[string]string{"from": "/workspace/src", "to": "/workspace/src/sub/copy"},
		http.StatusBadRequest)
	if _, err := os.Stat(filepath.Join(workspace, "src", "sub", "copy")); !os.IsNotExist(err) {
		t.Fatalf("recursive copy destination exists: %v", err)
	}

	if err := os.WriteFile(filepath.Join(workspace, "a.txt"), []byte("A"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(workspace, "b.txt"), []byte("B"), 0o644); err != nil {
		t.Fatal(err)
	}
	doJSON(t, client, http.MethodPost, base+"/files/rename",
		map[string]string{"from": "/workspace/a.txt", "to": "/workspace/b.txt"},
		http.StatusConflict)
	if data, _ := os.ReadFile(filepath.Join(workspace, "a.txt")); string(data) != "A" {
		t.Fatalf("source changed after conflict: %q", data)
	}
	if data, _ := os.ReadFile(filepath.Join(workspace, "b.txt")); string(data) != "B" {
		t.Fatalf("destination changed after conflict: %q", data)
	}

	zipPath := base + "/files/zip"
	doJSON(t, client, http.MethodPost, zipPath,
		map[string]string{"path": "/workspace/src", "dest": "/workspace/src.zip"},
		http.StatusOK)
	doJSON(t, client, http.MethodPost, zipPath,
		map[string]string{"path": "/workspace/src", "dest": "/workspace/src.zip"},
		http.StatusConflict)
	doJSON(t, client, http.MethodPost, zipPath,
		map[string]string{"path": "/workspace/src", "dest": "/workspace/src/inside.zip"},
		http.StatusBadRequest)

	writeRaw := func(scope, value string) {
		request, err := http.NewRequest(http.MethodPost, base+"/files/write?path=/chat/note.txt", strings.NewReader(value))
		if err != nil {
			t.Fatal(err)
		}
		request.Header.Set(chatScopeHeader, scope)
		response, err := client.Do(request)
		if err != nil {
			t.Fatal(err)
		}
		response.Body.Close()
		if response.StatusCode != http.StatusOK {
			t.Fatalf("scoped write %s: %d", scope, response.StatusCode)
		}
	}
	writeRaw("session-a", "alpha")
	writeRaw("session-b", "beta")
	readScoped := func(scope string, expected int) string {
		request, err := http.NewRequest(http.MethodGet, base+"/files/read?path=/chat/note.txt", nil)
		if err != nil {
			t.Fatal(err)
		}
		request.Header.Set(chatScopeHeader, scope)
		response, err := client.Do(request)
		if err != nil {
			t.Fatal(err)
		}
		defer response.Body.Close()
		raw, _ := io.ReadAll(response.Body)
		if response.StatusCode != expected {
			t.Fatalf("scoped read %s: got %d expected %d: %s", scope, response.StatusCode, expected, raw)
		}
		return string(raw)
	}
	if got := readScoped("session-a", http.StatusOK); got != "alpha" {
		t.Fatalf("session-a read: %q", got)
	}
	if got := readScoped("session-b", http.StatusOK); got != "beta" {
		t.Fatalf("session-b read: %q", got)
	}
	readScoped("", http.StatusNotFound)
	readScoped("bad/scope", http.StatusBadRequest)
}

func TestFileLifecycle(t *testing.T) {
	httpServer, _, workspace := newTestServer(t)
	client := httpServer.Client()
	base := httpServer.URL

	// Write and read text.
	request, _ := http.NewRequest(http.MethodPost, base+"/files/write?path=/workspace/lib/main.go", strings.NewReader("package main\n\nfunc main() {}\n"))
	response, err := client.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	raw, _ := io.ReadAll(response.Body)
	response.Body.Close()
	if response.StatusCode != http.StatusOK {
		t.Fatalf("write: %d %s", response.StatusCode, raw)
	}
	if _, err := os.Stat(filepath.Join(workspace, "lib", "main.go")); err != nil {
		t.Fatal(err)
	}

	stat := doJSON(t, client, http.MethodGet, base+"/files/stat?path=/workspace/lib/main.go", nil, http.StatusOK)
	if stat["exists"] != true || stat["is_dir"] != false || int(stat["size"].(float64)) != len("package main\n\nfunc main() {}\n") {
		t.Fatalf("unexpected stat: %v", stat)
	}
	list := doJSON(t, client, http.MethodGet, base+"/files/list?path=/workspace", nil, http.StatusOK)
	items := list["items"].([]any)
	foundLib := false
	for _, item := range items {
		if entry := item.(map[string]any); entry["name"] == "lib" && entry["is_dir"] == true {
			foundLib = true
		}
	}
	if !foundLib {
		t.Fatalf("unexpected list: %v", list)
	}

	// Ranged read.
	response, err = client.Get(base + "/files/read?path=/workspace/lib/main.go&offset=8&limit=4")
	if err != nil {
		t.Fatal(err)
	}
	raw, _ = io.ReadAll(response.Body)
	response.Body.Close()
	if string(raw) != "main" {
		t.Fatalf("ranged read: %q", raw)
	}

	// Chat maps to .kelivo/chat.
	response, err = client.Post(base+"/files/write?path=/chat/notes.txt", "text/plain", strings.NewReader("note"))
	if err != nil {
		t.Fatal(err)
	}
	response.Body.Close()
	if response.StatusCode != http.StatusOK {
		t.Fatalf("chat write: %d", response.StatusCode)
	}
	if _, err := os.Stat(filepath.Join(workspace, ".kelivo", "chat", "notes.txt")); err != nil {
		t.Fatal(err)
	}

	// Copy, rename, delete.
	doJSON(t, client, http.MethodPost, base+"/files/copy", map[string]string{"from": "/workspace/lib", "to": "/workspace/copy"}, http.StatusOK)
	doJSON(t, client, http.MethodPost, base+"/files/rename", map[string]string{"from": "/workspace/copy/main.go", "to": "/workspace/copy/app.go"}, http.StatusOK)
	doJSON(t, client, http.MethodPost, base+"/files/mkdir", map[string]string{"path": "/workspace/empty/folder"}, http.StatusOK)
	if _, err := os.Stat(filepath.Join(workspace, "copy", "app.go")); err != nil {
		t.Fatal(err)
	}
	doJSON(t, client, http.MethodPost, base+"/files/delete", map[string]string{"path": "/workspace/copy"}, http.StatusOK)
	if _, err := os.Stat(filepath.Join(workspace, "copy")); !os.IsNotExist(err) {
		t.Fatalf("copy still exists: %v", err)
	}

	// Glob and grep.
	rawRequest, _ := http.NewRequest(http.MethodPost, base+"/files/write?path=/workspace/pkg/a_test.go", strings.NewReader("package pkg\n// needle\n"))
	rawResponse, err := client.Do(rawRequest)
	if err != nil {
		t.Fatal(err)
	}
	rawResponse.Body.Close()
	if rawResponse.StatusCode != http.StatusOK {
		t.Fatalf("write fixture: status %d", rawResponse.StatusCode)
	}
	glob := doJSON(t, client, http.MethodPost, base+"/files/glob", map[string]string{"pattern": "**/*.go"}, http.StatusOK)
	matches := glob["matches"].([]any)
	if len(matches) != 2 {
		t.Fatalf("glob matches: %v", matches)
	}
	grep := doJSON(t, client, http.MethodPost, base+"/files/grep", map[string]any{"pattern": "needle", "glob": "**/*.go"}, http.StatusOK)
	grepMatches := grep["matches"].([]any)
	if len(grepMatches) != 1 || grepMatches[0].(map[string]any)["line_number"].(float64) != 2 {
		t.Fatalf("grep matches: %v", grep)
	}

	// Zip.
	zipResult := doJSON(t, client, http.MethodPost, base+"/files/zip", map[string]string{"path": "/workspace/pkg", "dest": "/workspace/pkg.zip"}, http.StatusOK)
	if zipResult["path"] != "/workspace/pkg.zip" {
		t.Fatalf("zip result: %v", zipResult)
	}
	if _, err := os.Stat(filepath.Join(workspace, "pkg.zip")); err != nil {
		t.Fatal(err)
	}
}

func TestPathIsolation(t *testing.T) {
	httpServer, _, workspace := newTestServer(t)
	client := httpServer.Client()
	for _, path := range []string{"/workspace/../secret", "/etc/passwd", "/skills/x"} {
		response, err := client.Get(httpServer.URL + "/files/read?path=" + path)
		if err != nil {
			t.Fatal(err)
		}
		response.Body.Close()
		if response.StatusCode != http.StatusForbidden && response.StatusCode != http.StatusBadRequest && response.StatusCode != http.StatusNotFound {
			t.Fatalf("path %q allowed: %d", path, response.StatusCode)
		}
	}
	outside := filepath.Join(t.TempDir(), "secret.txt")
	if err := os.WriteFile(outside, []byte("secret"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(workspace, "escape")); err != nil {
		t.Fatal(err)
	}
	response, err := client.Get(httpServer.URL + "/files/read?path=/workspace/escape")
	if err != nil {
		t.Fatal(err)
	}
	response.Body.Close()
	if response.StatusCode != http.StatusForbidden {
		t.Fatalf("symlink escape allowed: %d", response.StatusCode)
	}
	doJSON(t, client, http.MethodPost, httpServer.URL+"/files/delete", map[string]string{"path": "/workspace"}, http.StatusBadRequest)
	doJSON(t, client, http.MethodPost, httpServer.URL+"/files/copy", map[string]string{"from": "/workspace/escape", "to": "/workspace/copy"}, http.StatusForbidden)
}

func TestWorkspaceInternalDirectoryHidden(t *testing.T) {
	httpServer, _, workspace := newTestServer(t)
	client := httpServer.Client()
	base := httpServer.URL
	secretDir := filepath.Join(workspace, internalWorkspaceDir, "chat", "other")
	if err := os.MkdirAll(secretDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(secretDir, "secret.txt"), []byte("TOPSECRET"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(workspace, "visible.txt"), []byte("visible"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(secretDir, filepath.Join(workspace, "alias-dir")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(secretDir, "secret.txt"), filepath.Join(workspace, "alias.txt")); err != nil {
		t.Fatal(err)
	}

	for _, path := range []string{
		"/workspace/.kelivo/chat/other/secret.txt",
		"/workspace/alias-dir/secret.txt",
		"/workspace/alias.txt",
	} {
		response, err := client.Get(base + "/files/read?path=" + path)
		if err != nil {
			t.Fatal(err)
		}
		response.Body.Close()
		if response.StatusCode != http.StatusForbidden {
			t.Fatalf("internal path %q returned %d", path, response.StatusCode)
		}
	}
	for _, path := range []string{"/workspace/.kelivo", "/workspace/.kelivo/chat", "/workspace/alias-dir"} {
		response, err := client.Get(base + "/files/list?path=" + path)
		if err != nil {
			t.Fatal(err)
		}
		response.Body.Close()
		if response.StatusCode != http.StatusForbidden {
			t.Fatalf("internal list %q returned %d", path, response.StatusCode)
		}
	}

	response, err := client.Get(base + "/files/list?path=/workspace")
	if err != nil {
		t.Fatal(err)
	}
	listBody, readErr := io.ReadAll(response.Body)
	response.Body.Close()
	if readErr != nil || response.StatusCode != http.StatusOK {
		t.Fatalf("list failed: %d %v", response.StatusCode, readErr)
	}
	if strings.Contains(string(listBody), ".kelivo") {
		t.Fatalf("list exposed internal directory: %s", listBody)
	}

	glob := doJSON(t, client, http.MethodPost, base+"/files/glob",
		map[string]string{"path": "/workspace", "pattern": "**/*"}, http.StatusOK)
	if body, _ := json.Marshal(glob); strings.Contains(string(body), "secret") || strings.Contains(string(body), ".kelivo") {
		t.Fatalf("glob exposed internal path: %s", body)
	}
	grep := doJSON(t, client, http.MethodPost, base+"/files/grep",
		map[string]any{"path": "/workspace", "pattern": "TOPSECRET"}, http.StatusOK)
	if body, _ := json.Marshal(grep); strings.Contains(string(body), "TOPSECRET") || strings.Contains(string(body), ".kelivo") {
		t.Fatalf("grep exposed internal path: %s", body)
	}
	zip := doJSON(t, client, http.MethodPost, base+"/files/zip",
		map[string]string{"path": "/workspace/alias-dir", "dest": "/workspace/alias.zip"}, http.StatusForbidden)
	_ = zip
}

func TestScopedChatTraversalIsolation(t *testing.T) {
	httpServer, _, workspace := newTestServer(t)
	client := httpServer.Client()
	base := httpServer.URL
	scopeA := filepath.Join(workspace, ".kelivo", "chat", "scope-a")
	scopeB := filepath.Join(workspace, ".kelivo", "chat", "scope-b")
	if err := os.MkdirAll(filepath.Join(scopeA, "sub"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(scopeB, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(scopeA, "visible.txt"), []byte("alpha needle"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(scopeA, "sub", "nested.txt"), []byte("nested needle"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(scopeB, "secret.txt"), []byte("BETA-SECRET"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(scopeB, "secret.txt"), filepath.Join(scopeA, "leak.txt")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(scopeB, filepath.Join(scopeA, "leakdir")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(scopeB, "secret.txt"), filepath.Join(scopeA, "sub", "leak.txt")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(scopeB, filepath.Join(scopeA, "sub", "leakdir")); err != nil {
		t.Fatal(err)
	}

	list := doScopedJSON(t, client, http.MethodGet, base+"/files/list?path=/chat", nil, "scope-a", http.StatusOK)
	rawList, _ := json.Marshal(list)
	if !strings.Contains(string(rawList), "visible.txt") || !strings.Contains(string(rawList), "sub") {
		t.Fatalf("scoped chat list is missing own files: %s", rawList)
	}
	if strings.Contains(string(rawList), "leak") || strings.Contains(string(rawList), "secret") {
		t.Fatalf("scoped chat list exposed another conversation: %s", rawList)
	}
	listB := doScopedJSON(t, client, http.MethodGet, base+"/files/list?path=/chat", nil, "scope-b", http.StatusOK)
	rawListB, _ := json.Marshal(listB)
	if !strings.Contains(string(rawListB), "secret.txt") || strings.Contains(string(rawListB), "visible") {
		t.Fatalf("other scoped chat list is wrong: %s", rawListB)
	}

	glob := doScopedJSON(t, client, http.MethodPost, base+"/files/glob",
		map[string]string{"path": "/chat", "pattern": "**/*"}, "scope-a", http.StatusOK)
	rawGlob, _ := json.Marshal(glob)
	if !strings.Contains(string(rawGlob), "/chat/visible.txt") || !strings.Contains(string(rawGlob), "/chat/sub/nested.txt") {
		t.Fatalf("scoped chat glob is missing own files: %s", rawGlob)
	}
	if strings.Contains(string(rawGlob), "leak") || strings.Contains(string(rawGlob), "secret") {
		t.Fatalf("scoped chat glob exposed another conversation: %s", rawGlob)
	}

	grep := doScopedJSON(t, client, http.MethodPost, base+"/files/grep",
		map[string]any{"path": "/chat", "pattern": "needle|BETA-SECRET"}, "scope-a", http.StatusOK)
	rawGrep, _ := json.Marshal(grep)
	if !strings.Contains(string(rawGrep), "/chat/visible.txt") || strings.Contains(string(rawGrep), "BETA-SECRET") {
		t.Fatalf("scoped chat grep crossed conversation boundary: %s", rawGrep)
	}

	doScopedJSON(t, client, http.MethodPost, base+"/files/copy",
		map[string]string{"from": "/chat", "to": "/workspace/chat-copy"}, "scope-a", http.StatusOK)
	if _, err := os.Stat(filepath.Join(workspace, "chat-copy", "visible.txt")); err != nil {
		t.Fatalf("scoped chat copy did not copy own file: %v", err)
	}
	for _, leaked := range []string{"secret.txt", "leak.txt", "leakdir"} {
		if _, err := os.Lstat(filepath.Join(workspace, "chat-copy", leaked)); !os.IsNotExist(err) {
			t.Fatalf("scoped chat copy included %s: %v", leaked, err)
		}
	}

	doScopedJSON(t, client, http.MethodPost, base+"/files/zip",
		map[string]string{"path": "/chat/sub", "dest": "/workspace/sub.zip"}, "scope-a", http.StatusOK)
	archive, err := zip.OpenReader(filepath.Join(workspace, "sub.zip"))
	if err != nil {
		t.Fatal(err)
	}
	defer archive.Close()
	sawNested := false
	for _, file := range archive.File {
		if strings.Contains(file.Name, "secret") || strings.Contains(file.Name, "leak") {
			t.Fatalf("scoped chat zip included another conversation: %s", file.Name)
		}
		if strings.HasSuffix(file.Name, "nested.txt") {
			sawNested = true
		}
		reader, err := file.Open()
		if err != nil {
			t.Fatal(err)
		}
		content, readErr := io.ReadAll(reader)
		reader.Close()
		if readErr != nil {
			t.Fatal(readErr)
		}
		if strings.Contains(string(content), "BETA-SECRET") {
			t.Fatalf("scoped chat zip leaked content from another conversation")
		}
	}
	if !sawNested {
		t.Fatal("scoped chat zip did not include own file")
	}

	doScopedJSON(t, client, http.MethodGet, base+"/files/read?path=/chat/leak.txt", nil, "scope-a", http.StatusForbidden)
	doScopedJSON(t, client, http.MethodGet, base+"/files/read?path=/chat/secret.txt", nil, "scope-a", http.StatusNotFound)
}

func TestTraversalRejectsOutsideSymlinkTargets(t *testing.T) {
	httpServer, _, workspace := newTestServer(t)
	client := httpServer.Client()
	base := httpServer.URL
	outside := t.TempDir()
	outsideDir := filepath.Join(outside, "secret-dir")
	if err := os.MkdirAll(outsideDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(outside, "secret.txt"), []byte("OUTSIDE_FILE_SECRET"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(outsideDir, "nested.txt"), []byte("OUTSIDE_DIR_SECRET"), 0o644); err != nil {
		t.Fatal(err)
	}
	tree := filepath.Join(workspace, "tree")
	if err := os.MkdirAll(tree, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(tree, "visible.txt"), []byte("inside-visible"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(outside, "secret.txt"), filepath.Join(tree, "secret-link.txt")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outsideDir, filepath.Join(tree, "outside-dir")); err != nil {
		t.Fatal(err)
	}

	grep := doJSON(t, client, http.MethodPost, base+"/files/grep",
		map[string]any{"path": "/workspace/tree", "pattern": "OUTSIDE_FILE_SECRET|OUTSIDE_DIR_SECRET"},
		http.StatusOK)
	rawGrep, _ := json.Marshal(grep)
	if strings.Contains(string(rawGrep), "OUTSIDE_") || strings.Contains(string(rawGrep), "secret-link") {
		t.Fatalf("grep followed symlink outside root: %s", rawGrep)
	}

	for _, pattern := range []string{"**/*", "outside-dir/**/*"} {
		glob := doJSON(t, client, http.MethodPost, base+"/files/glob",
			map[string]string{"path": "/workspace/tree", "pattern": pattern},
			http.StatusOK)
		rawGlob, _ := json.Marshal(glob)
		if strings.Contains(string(rawGlob), "secret-link") ||
			strings.Contains(string(rawGlob), "outside-dir") ||
			strings.Contains(string(rawGlob), "nested") {
			t.Fatalf("glob followed symlink outside root for %q: %s", pattern, rawGlob)
		}
		if pattern == "**/*" && !strings.Contains(string(rawGlob), "/workspace/tree/visible.txt") {
			t.Fatalf("glob missed visible file: %s", rawGlob)
		}
	}

	doJSON(t, client, http.MethodPost, base+"/files/zip",
		map[string]string{"path": "/workspace/tree", "dest": "/workspace/tree.zip"},
		http.StatusOK)
	archive, err := zip.OpenReader(filepath.Join(workspace, "tree.zip"))
	if err != nil {
		t.Fatal(err)
	}
	defer archive.Close()
	sawVisible := false
	for _, file := range archive.File {
		if strings.Contains(file.Name, "secret-link") || strings.Contains(file.Name, "outside-dir") {
			t.Fatalf("zip followed symlink outside root: %s", file.Name)
		}
		if strings.HasSuffix(file.Name, "visible.txt") {
			sawVisible = true
		}
		reader, err := file.Open()
		if err != nil {
			t.Fatal(err)
		}
		content, readErr := io.ReadAll(reader)
		reader.Close()
		if readErr != nil {
			t.Fatal(readErr)
		}
		if strings.Contains(string(content), "OUTSIDE_") {
			t.Fatalf("zip included outside symlink content")
		}
	}
	if !sawVisible {
		t.Fatal("zip missed the visible file")
	}
}

func TestExecWebSocket(t *testing.T) {
	httpServer, _, _ := newTestServer(t)
	wsURL := "ws" + strings.TrimPrefix(httpServer.URL, "http") + "/exec"
	conn, _, err := websocket.DefaultDialer.Dial(wsURL, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	start := map[string]any{
		"type":            "start",
		"command":         "printf 'out'; printf 'err' >&2; exit 7",
		"cwd":             "/workspace",
		"timeout_seconds": 10,
	}
	if err := conn.WriteJSON(start); err != nil {
		t.Fatal(err)
	}
	var stdout, stderr bytes.Buffer
	exitCode := -1
	for {
		_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
		var frame wsFrame
		if err := conn.ReadJSON(&frame); err != nil {
			t.Fatal(err)
		}
		switch frame.Type {
		case "output":
			decoded, decodeErr := base64.StdEncoding.DecodeString(frame.Data)
			if decodeErr != nil {
				t.Fatal(decodeErr)
			}
			if frame.Stream == "stderr" {
				stderr.Write(decoded)
			} else {
				stdout.Write(decoded)
			}
		case "exit":
			exitCode = frame.ExitCode
			if stdout.String() != "out" || stderr.String() != "err" || exitCode != 7 {
				t.Fatalf("stdout=%q stderr=%q exit=%d", stdout.String(), stderr.String(), exitCode)
			}
			return
		case "error":
			t.Fatalf("exec error: %s", frame.Error)
		}
	}
}

func TestExecTimeout(t *testing.T) {
	httpServer, _, _ := newTestServer(t)
	wsURL := "ws" + strings.TrimPrefix(httpServer.URL, "http") + "/exec"
	conn, _, err := websocket.DefaultDialer.Dial(wsURL, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if err := conn.WriteJSON(map[string]any{
		"type":            "start",
		"command":         "sleep 5",
		"cwd":             "/workspace",
		"timeout_seconds": 0.2,
	}); err != nil {
		t.Fatal(err)
	}
	for {
		_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
		var frame wsFrame
		if err := conn.ReadJSON(&frame); err != nil {
			t.Fatal(err)
		}
		if frame.Type == "exit" {
			if !frame.TimedOut {
				t.Fatal("expected timeout")
			}
			return
		}
		if frame.Type == "error" {
			t.Fatal(frame.Error)
		}
	}
}

func TestPtyWebSocket(t *testing.T) {
	httpServer, _, _ := newTestServer(t)
	wsURL := "ws" + strings.TrimPrefix(httpServer.URL, "http") + "/pty?cwd=/workspace&cols=80&rows=24"
	conn, _, err := websocket.DefaultDialer.Dial(wsURL, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if err := conn.WriteMessage(websocket.BinaryMessage, []byte("printf pty-ok\\n\nexit\n")); err != nil {
		t.Fatal(err)
	}
	var output bytes.Buffer
	for {
		_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
		messageType, payload, err := conn.ReadMessage()
		if err != nil {
			break
		}
		if messageType == websocket.BinaryMessage {
			output.Write(payload)
		}
		if strings.Contains(output.String(), "pty-ok") {
			return
		}
	}
	t.Fatalf("pty output did not contain marker: %q", output.String())
}

func TestWorkspaceIDValidation(t *testing.T) {
	valid := []string{"default", "ws-1", "abc_DEF.2"}
	for _, id := range valid {
		if _, err := validateWorkspaceID(id); err != nil {
			t.Errorf("expected %q valid: %v", id, err)
		}
	}
	invalid := []string{"../evil", "with space", "a/b", ".hidden", ""}
	// Empty becomes default and is accepted.
	for _, id := range invalid {
		resolved, err := validateWorkspaceID(id)
		if id == "" && err == nil && resolved == "default" {
			continue
		}
		if err == nil {
			t.Errorf("expected %q invalid", id)
		}
	}
}

func TestExtractWorkspaceID(t *testing.T) {
	body := []byte(fmt.Sprintf(`{"microvmId":"vm-1","runHookPayload":%q}`, `{"workspace_id":"alpha-1"}`))
	if got := extractWorkspaceID(body); got != "alpha-1" {
		t.Fatalf("extract workspace: %q", got)
	}
	if got := extractMicrovmID(body); got != "vm-1" {
		t.Fatalf("extract microvm: %q", got)
	}
}
