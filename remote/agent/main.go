package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	agentVersion = "2.0.0"
	dataAddr     = ":8080"
	hookAddr     = ":9000"
	baseHookPath = "/aws/lambda-microvms/runtime/v1"
)

var (
	stateMu   sync.RWMutex
	vmID      = "unknown"
	workspace = "default"
	mountNote = ""
)

var workspaceIDPattern = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$`)

type agentServer struct {
	paths *pathResolver
	files *fileServer
}

func newAgentServer(paths *pathResolver) *agentServer {
	return &agentServer{paths: paths, files: &fileServer{paths: paths}}
}

func hostname() string {
	name, err := os.Hostname()
	if err != nil {
		return "unknown"
	}
	return name
}

func readMicrovmID() string {
	stateMu.RLock()
	defer stateMu.RUnlock()
	if vmID != "" {
		return vmID
	}
	if raw, err := os.ReadFile("/run/microvm-id"); err == nil {
		return strings.TrimSpace(string(raw))
	}
	return "unknown"
}

func workspaceID() string {
	stateMu.RLock()
	defer stateMu.RUnlock()
	return workspace
}

func defaultRoots() *pathResolver {
	if override := strings.TrimSpace(os.Getenv("AGENT_WORKSPACE_ROOT")); override != "" {
		root := filepath.Clean(override)
		chat := strings.TrimSpace(os.Getenv("AGENT_CHAT_ROOT"))
		if chat == "" {
			chat = filepath.Join(root, ".kelivo", "chat")
		}
		tmp := strings.TrimSpace(os.Getenv("AGENT_TMP_ROOT"))
		if tmp == "" {
			tmp = filepath.Join(root, ".tmp")
		}
		return newPathResolver(root, chat, tmp)
	}
	return newPathResolver("/workspace", "/workspace/.kelivo/chat", "/tmp")
}

func isOverrideMode() bool {
	return strings.TrimSpace(os.Getenv("AGENT_WORKSPACE_ROOT")) != ""
}

func ensureDirectories(paths *pathResolver) error {
	if err := os.MkdirAll(paths.workspaceRoot, 0o755); err != nil {
		return err
	}
	if err := os.MkdirAll(paths.chatRoot, 0o755); err != nil {
		return err
	}
	if err := os.MkdirAll(paths.tmpRoot, 0o755); err != nil {
		return err
	}
	return nil
}

func validateWorkspaceID(id string) (string, error) {
	id = strings.TrimSpace(id)
	if id == "" {
		id = "default"
	}
	if !workspaceIDPattern.MatchString(id) {
		return "", fmt.Errorf("invalid workspace id")
	}
	return id, nil
}

func extractJSONField(body []byte, names ...string) string {
	var raw map[string]json.RawMessage
	if json.Unmarshal(body, &raw) != nil {
		return ""
	}
	for _, name := range names {
		if value, ok := raw[name]; ok {
			var text string
			if json.Unmarshal(value, &text) == nil && text != "" {
				return text
			}
			var object map[string]any
			if json.Unmarshal(value, &object) == nil {
				for _, nestedName := range []string{"workspace_id", "workspaceId"} {
					if nested, ok := object[nestedName].(string); ok && nested != "" {
						return nested
					}
				}
			}
		}
	}
	return ""
}

func extractWorkspaceID(body []byte) string {
	if id := extractJSONField(body, "workspace_id", "workspaceId"); id != "" {
		return id
	}
	if payload := extractJSONField(body, "runHookPayload", "payload"); payload != "" {
		return extractJSONField([]byte(payload), "workspace_id", "workspaceId")
	}
	return ""
}

func extractMicrovmID(body []byte) string {
	if id := extractJSONField(body, "microvmId", "microvm_id"); id != "" {
		return id
	}
	if payload := extractJSONField(body, "runHookPayload", "payload"); payload != "" {
		return extractJSONField([]byte(payload), "microvm_id", "microvmId")
	}
	return ""
}

func setVMID(id string) {
	if id == "" {
		id = "unknown"
	}
	stateMu.Lock()
	vmID = id
	stateMu.Unlock()
	_ = syscall.Sethostname([]byte(id))
	_ = os.MkdirAll("/run", 0o755)
	_ = os.WriteFile("/run/microvm-id", []byte(id+"\n"), 0o644)
}

func setWorkspaceID(id string) {
	stateMu.Lock()
	workspace = id
	stateMu.Unlock()
}

func ensureMounted() error {
	if isOverrideMode() {
		return nil
	}
	fsid := strings.TrimSpace(os.Getenv("S3FILES_FS_ID"))
	if fsid == "" {
		return errors.New("S3FILES_FS_ID is not set")
	}
	mountPoint := strings.TrimSpace(os.Getenv("S3FILES_MOUNT"))
	if mountPoint == "" {
		mountPoint = "/s3files"
	}
	if err := os.MkdirAll(mountPoint, 0o755); err != nil {
		return err
	}
	mounted, err := isMountPoint(mountPoint)
	if err != nil {
		// /proc can be unavailable in a local smoke test. Attempt the mount.
		log.Printf("mountinfo check failed: %v", err)
	} else if mounted {
		setMountNote("mounted " + mountPoint)
		return nil
	}
	command := exec.Command("mount", "-t", "s3files", fsid, mountPoint)
	output, mountErr := command.CombinedOutput()
	message := strings.TrimSpace(string(output))
	setMountNote(message)
	if mountErr != nil {
		return fmt.Errorf("mount s3files: %w: %s", mountErr, message)
	}
	return nil
}

func isMountPoint(path string) (bool, error) {
	raw, err := os.ReadFile("/proc/self/mountinfo")
	if err != nil {
		return false, err
	}
	clean := filepath.Clean(path)
	for _, line := range strings.Split(string(raw), "\n") {
		fields := strings.Fields(line)
		if len(fields) > 4 && fields[4] == clean {
			return true, nil
		}
	}
	return false, nil
}

func setMountNote(note string) {
	stateMu.Lock()
	mountNote = note
	stateMu.Unlock()
}

func linkWorkspace(id string) error {
	if isOverrideMode() {
		return ensureDirectories(defaultRoots())
	}
	id, err := validateWorkspaceID(id)
	if err != nil {
		return err
	}
	mountPoint := strings.TrimSpace(os.Getenv("S3FILES_MOUNT"))
	if mountPoint == "" {
		mountPoint = "/s3files"
	}
	target := filepath.Join(mountPoint, "workspaces", id)
	if err := os.MkdirAll(filepath.Join(target, ".kelivo", "chat"), 0o755); err != nil {
		return err
	}
	if err := replaceSymlink("/workspace", target); err != nil {
		return err
	}
	if err := replaceSymlink("/chat", "/workspace/.kelivo/chat"); err != nil {
		return err
	}
	if err := os.MkdirAll("/tmp", 0o1777); err != nil {
		return err
	}
	return nil
}

func replaceSymlink(link, target string) error {
	if current, err := os.Readlink(link); err == nil {
		if current == target {
			return nil
		}
		if err := os.Remove(link); err != nil {
			return err
		}
	} else if _, statErr := os.Lstat(link); statErr == nil {
		if err := os.RemoveAll(link); err != nil {
			return err
		}
	}
	if err := os.MkdirAll(filepath.Dir(link), 0o755); err != nil {
		return err
	}
	return os.Symlink(target, link)
}

func prepareRun(body []byte) (string, error) {
	id := extractWorkspaceID(body)
	resolved, err := validateWorkspaceID(id)
	if err != nil {
		return "", err
	}
	if err := ensureMounted(); err != nil {
		return "", err
	}
	if err := linkWorkspace(resolved); err != nil {
		return "", err
	}
	setWorkspaceID(resolved)
	if vm := extractMicrovmID(body); vm != "" {
		setVMID(vm)
	}
	return resolved, nil
}

func prepareResume(body []byte) error {
	if id := extractWorkspaceID(body); id != "" {
		resolved, err := validateWorkspaceID(id)
		if err != nil {
			return err
		}
		setWorkspaceID(resolved)
	}
	if err := ensureMounted(); err != nil {
		return err
	}
	return linkWorkspace(workspaceID())
}

func hookMux(server *agentServer) http.Handler {
	mux := http.NewServeMux()
	ok := func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
	}
	readBody := func(r *http.Request) []byte {
		body, _ := readAllLimited(r, 64<<10)
		return body
	}
	mux.HandleFunc(baseHookPath+"/ready", ok)
	mux.HandleFunc(baseHookPath+"/validate", ok)
	mux.HandleFunc(baseHookPath+"/run", func(w http.ResponseWriter, r *http.Request) {
		body := readBody(r)
		id := extractMicrovmID(body)
		if id != "" {
			setVMID(id)
		}
		log.Printf("run hook id=%s workspace=%s payload=%s", readMicrovmID(), extractWorkspaceID(body), string(body))
		workspaceName, err := prepareRun(body)
		if err != nil {
			log.Printf("run hook prepare error: %v", err)
			writeAPIError(w, http.StatusInternalServerError, "prepare_failed", err.Error())
			return
		}
		_ = server
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "mounted": true, "workspace_id": workspaceName})
	})
	mux.HandleFunc(baseHookPath+"/resume", func(w http.ResponseWriter, r *http.Request) {
		body := readBody(r)
		log.Printf("resume hook payload=%s", string(body))
		if err := prepareResume(body); err != nil {
			log.Printf("resume hook error: %v", err)
			writeAPIError(w, http.StatusInternalServerError, "resume_failed", err.Error())
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "mounted": true})
	})
	syncHandler := func(w http.ResponseWriter, r *http.Request) {
		syscall.Sync()
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "synced": true})
	}
	mux.HandleFunc(baseHookPath+"/suspend", syncHandler)
	mux.HandleFunc(baseHookPath+"/terminate", syncHandler)
	return mux
}

func readAllLimited(r *http.Request, max int64) ([]byte, error) {
	data := make([]byte, 0, 4096)
	buffer := make([]byte, 4096)
	var total int64
	for {
		n, err := r.Body.Read(buffer)
		if n > 0 {
			remaining := max - total
			if remaining <= 0 {
				break
			}
			if int64(n) > remaining {
				n = int(remaining)
			}
			data = append(data, buffer[:n]...)
			total += int64(n)
		}
		if err != nil {
			break
		}
	}
	return data, nil
}

func main() {
	log.SetFlags(log.LstdFlags | log.LUTC)
	paths := defaultRoots()
	server := newAgentServer(paths)
	if isOverrideMode() {
		if err := ensureDirectories(paths); err != nil {
			log.Fatalf("prepare override roots: %v", err)
		}
	} else if err := os.MkdirAll("/workspace", 0o755); err != nil {
		log.Printf("initial workspace directory: %v", err)
	}
	_ = syscall.Sethostname([]byte(truncateHostname(readMicrovmID())))
	go func() {
		log.Printf("hook server on %s", hookAddr)
		if err := http.ListenAndServe(hookAddr, hookMux(server)); err != nil {
			log.Fatalf("hook server: %v", err)
		}
	}()
	log.Printf("data server on %s, workspace=%s, version=%s", dataAddr, workspaceID(), agentVersion)
	if err := http.ListenAndServe(dataAddr, server.mux()); err != nil {
		log.Fatalf("data server: %v", err)
	}
}

func truncateHostname(value string) string {
	if value == "" {
		value = "microvm"
	}
	if len(value) > 63 {
		value = value[:63]
	}
	value = strings.Trim(value, "-.")
	if value == "" {
		return "microvm"
	}
	return value
}

func nowUnix() int64 { return time.Now().Unix() }
