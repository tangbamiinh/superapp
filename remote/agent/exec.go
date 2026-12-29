package main

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/creack/pty"
	"github.com/gorilla/websocket"
)

var wsUpgrader = websocket.Upgrader{
	CheckOrigin: func(*http.Request) bool { return true },
}

type wsFrame struct {
	Type           string            `json:"type"`
	Data           string            `json:"data,omitempty"`
	Error          string            `json:"error,omitempty"`
	ExitCode       int               `json:"exit_code,omitempty"`
	TimedOut       bool              `json:"timed_out,omitempty"`
	Cancelled      bool              `json:"cancelled,omitempty"`
	DurationMS     int64             `json:"duration_ms,omitempty"`
	PID            int               `json:"pid,omitempty"`
	Command        string            `json:"command,omitempty"`
	Cwd            string            `json:"cwd,omitempty"`
	TimeoutSeconds float64           `json:"timeout_seconds,omitempty"`
	KeepStdinOpen  bool              `json:"keep_stdin_open,omitempty"`
	Env            map[string]string `json:"env,omitempty"`
	Cols           int               `json:"cols,omitempty"`
	Rows           int               `json:"rows,omitempty"`
	Stream         string            `json:"stream,omitempty"`
}

func (s *agentServer) handleExec(w http.ResponseWriter, r *http.Request) {
	conn, err := wsUpgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	defer conn.Close()
	conn.SetReadLimit(1 << 20)

	var writerMu sync.Mutex
	send := func(frame wsFrame) error {
		writerMu.Lock()
		defer writerMu.Unlock()
		return conn.WriteJSON(frame)
	}
	sendError := func(message string) {
		_ = send(wsFrame{Type: "error", Error: message})
	}

	_ = conn.SetReadDeadline(time.Now().Add(30 * time.Second))
	var start wsFrame
	if err := conn.ReadJSON(&start); err != nil {
		sendError("expected a start frame: " + err.Error())
		return
	}
	_ = conn.SetReadDeadline(time.Time{})
	if start.Type != "start" {
		sendError("first frame must be of type start")
		return
	}
	if strings.TrimSpace(start.Command) == "" {
		sendError("command is required")
		return
	}
	cwdModel := start.Cwd
	if cwdModel == "" {
		cwdModel = "/workspace"
	}
	resolved, err := s.resolvePath(r, cwdModel)
	if err != nil {
		sendError(err.Error())
		return
	}
	info, err := os.Stat(resolved.real)
	if err != nil || !info.IsDir() {
		sendError("working directory does not exist")
		return
	}

	cmd := exec.Command("/bin/bash", "-lc", start.Command)
	cmd.Dir = resolved.real
	env := append([]string{}, os.Environ()...)
	if _, ok := start.Env["TERM"]; !ok {
		env = append(env, "TERM=dumb")
	}
	for key, value := range start.Env {
		if key != "" && !strings.Contains(key, "=") {
			env = append(env, key+"="+value)
		}
	}
	cmd.Env = env
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	stdin, err := cmd.StdinPipe()
	if err != nil {
		sendError("stdin pipe: " + err.Error())
		return
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		sendError("stdout pipe: " + err.Error())
		return
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		sendError("stderr pipe: " + err.Error())
		return
	}
	startedAt := time.Now()
	if err := cmd.Start(); err != nil {
		sendError("start command: " + err.Error())
		return
	}
	if !start.KeepStdinOpen {
		_ = stdin.Close()
	}
	pid := cmd.Process.Pid
	_ = send(wsFrame{Type: "started", PID: pid})

	var timedOut atomic.Bool
	var cancelled atomic.Bool
	var killOnce sync.Once
	killGroup := func() {
		killOnce.Do(func() {
			if pid > 0 {
				_ = syscall.Kill(-pid, syscall.SIGKILL)
			}
		})
	}
	timeout := time.Duration(start.TimeoutSeconds * float64(time.Second))
	if timeout < 0 {
		timeout = 0
	}
	if timeout > time.Hour {
		timeout = time.Hour
	}
	var timer *time.Timer
	if timeout > 0 {
		timer = time.AfterFunc(timeout, func() {
			timedOut.Store(true)
			killGroup()
		})
	}
	defer func() {
		if timer != nil {
			timer.Stop()
		}
	}()

	go func() {
		stdinClosed := false
		for {
			var frame wsFrame
			if err := conn.ReadJSON(&frame); err != nil {
				cancelled.Store(true)
				killGroup()
				return
			}
			switch frame.Type {
			case "stdin":
				decoded, decodeErr := base64.StdEncoding.DecodeString(frame.Data)
				if !stdinClosed && stdin != nil && decodeErr == nil && len(decoded) > 0 {
					_, _ = stdin.Write(decoded)
				}
			case "stdin_close":
				if !stdinClosed && stdin != nil {
					stdinClosed = true
					_ = stdin.Close()
				}
			case "cancel":
				cancelled.Store(true)
				killGroup()
			}
		}
	}()

	var outputWG sync.WaitGroup
	copyOutput := func(stream string, reader io.Reader) {
		outputWG.Add(1)
		go func() {
			defer outputWG.Done()
			buffer := make([]byte, 32*1024)
			for {
				n, readErr := reader.Read(buffer)
				if n > 0 {
					_ = send(wsFrame{
						Type:   "output",
						Stream: stream,
						Data:   base64.StdEncoding.EncodeToString(buffer[:n]),
					})
				}
				if readErr != nil {
					return
				}
			}
		}()
	}
	copyOutput("stdout", stdout)
	copyOutput("stderr", stderr)

	waitErr := cmd.Wait()
	outputWG.Wait()
	exitCode := 0
	if waitErr != nil {
		exitCode = exitCodeFor(waitErr)
	}
	_ = send(wsFrame{
		Type:       "exit",
		ExitCode:   exitCode,
		TimedOut:   timedOut.Load(),
		Cancelled:  cancelled.Load(),
		DurationMS: time.Since(startedAt).Milliseconds(),
	})
}

func exitCodeFor(err error) int {
	var exitErr *exec.ExitError
	if errors.As(err, &exitErr) {
		if status, ok := exitErr.Sys().(syscall.WaitStatus); ok {
			if status.Signaled() {
				return 128 + int(status.Signal())
			}
			return status.ExitStatus()
		}
		return exitErr.ExitCode()
	}
	return 1
}

func (s *agentServer) handlePTY(w http.ResponseWriter, r *http.Request) {
	conn, err := wsUpgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	defer conn.Close()
	conn.SetReadLimit(1 << 20)
	query := r.URL.Query()
	cwdModel := query.Get("cwd")
	if cwdModel == "" {
		cwdModel = "/workspace"
	}
	resolved, err := s.resolvePath(r, cwdModel)
	if err != nil {
		_ = conn.WriteMessage(websocket.TextMessage, []byte("ERR: "+err.Error()))
		return
	}
	cols := parseBoundedInt(query.Get("cols"), 120, 2, 500)
	rows := parseBoundedInt(query.Get("rows"), 30, 2, 300)
	env := append([]string{}, os.Environ()...)
	env = append(env, "TERM=xterm-256color")
	if rawEnv := query.Get("env"); rawEnv != "" {
		if decoded, decodeErr := base64.RawURLEncoding.DecodeString(rawEnv); decodeErr == nil {
			var extra map[string]string
			if json.Unmarshal(decoded, &extra) == nil {
				for key, value := range extra {
					if key != "" && !strings.Contains(key, "=") {
						env = append(env, key+"="+value)
					}
				}
			}
		}
	}
	cmd := exec.Command("/bin/bash", "-l")
	cmd.Dir = resolved.real
	cmd.Env = env
	ptmx, err := pty.StartWithSize(cmd, &pty.Winsize{Rows: uint16(rows), Cols: uint16(cols)})
	if err != nil {
		_ = conn.WriteMessage(websocket.TextMessage, []byte("ERR: "+err.Error()))
		return
	}
	defer func() {
		_ = ptmx.Close()
		if cmd.Process != nil {
			_ = cmd.Process.Kill()
		}
		_ = cmd.Wait()
	}()
	go func() {
		buffer := make([]byte, 8192)
		for {
			n, readErr := ptmx.Read(buffer)
			if n > 0 {
				if writeErr := conn.WriteMessage(websocket.BinaryMessage, buffer[:n]); writeErr != nil {
					_ = conn.Close()
					return
				}
			}
			if readErr != nil {
				_ = conn.Close()
				return
			}
		}
	}()
	for {
		messageType, message, err := conn.ReadMessage()
		if err != nil {
			return
		}
		if messageType == websocket.TextMessage {
			var frame wsFrame
			if json.Unmarshal(message, &frame) == nil && frame.Type == "resize" {
				if frame.Cols > 0 && frame.Rows > 0 {
					_ = pty.Setsize(ptmx, &pty.Winsize{Cols: uint16(frame.Cols), Rows: uint16(frame.Rows)})
				}
				continue
			}
		}
		if _, err := ptmx.Write(message); err != nil {
			return
		}
	}
}

func parseBoundedInt(raw string, fallback, minimum, maximum int) int {
	if raw == "" {
		return fallback
	}
	value, err := strconv.Atoi(raw)
	if err != nil || value < minimum {
		return fallback
	}
	if value > maximum {
		return maximum
	}
	return value
}

func (s *agentServer) mux() http.Handler {
	mux := http.NewServeMux()
	files := s.files.mux()
	mux.Handle("/", files)
	mux.HandleFunc("/exec", s.handleExec)
	mux.HandleFunc("/pty", s.handlePTY)
	return mux
}

func debugAddress(addr string) string {
	host, port, err := strings.Cut(addr, ":")
	if !err {
		return fmt.Sprintf("%s:%s", host, port)
	}
	return addr
}
