package main

import (
	"archive/zip"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/bmatcuk/doublestar/v4"
)

const (
	maxReadBytes     = 128 << 20
	maxGrepFileBytes = 8 << 20
	maxGlobResults   = 2000
	maxGrepResults   = 500
	maxGrepLineBytes = 1 << 20
	writeTempPattern = ".kelivo-write-*"
	zipTempPattern   = ".kelivo-zip-*"
)

type fileServer struct {
	paths *pathResolver
}

type fileItem struct {
	Name      string `json:"name"`
	IsDir     bool   `json:"is_dir"`
	IsSymlink bool   `json:"is_symlink"`
	Size      int64  `json:"size"`
	ModTime   string `json:"mod_time"`
	Mode      string `json:"mode"`
}

func (s *fileServer) mux() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/health", s.handleHealth)
	mux.HandleFunc("/files/stat", s.handleStat)
	mux.HandleFunc("/files/list", s.handleList)
	mux.HandleFunc("/files/read", s.handleRead)
	mux.HandleFunc("/files/write", s.handleWrite)
	mux.HandleFunc("/files/mkdir", s.handleMkdir)
	mux.HandleFunc("/files/rename", s.handleRename)
	mux.HandleFunc("/files/delete", s.handleDelete)
	mux.HandleFunc("/files/copy", s.handleCopy)
	mux.HandleFunc("/files/glob", s.handleGlob)
	mux.HandleFunc("/files/grep", s.handleGrep)
	mux.HandleFunc("/files/zip", s.handleZip)
	return mux
}

func methodNotAllowed(w http.ResponseWriter) {
	writeAPIError(w, http.StatusMethodNotAllowed, "method_not_allowed", "method not allowed")
}

func queryPath(r *http.Request) string {
	return r.URL.Query().Get("path")
}

func (s *fileServer) handleHealth(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		methodNotAllowed(w)
		return
	}
	workspaceInfo, workspaceErr := os.Stat(s.paths.workspaceRoot)
	chatInfo, chatErr := os.Stat(s.paths.chatRoot)
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":           workspaceErr == nil && workspaceInfo.IsDir() && chatErr == nil && chatInfo.IsDir(),
		"hostname":     hostname(),
		"microvm_id":   readMicrovmID(),
		"workspace_id": workspaceID(),
		"mounted":      workspaceErr == nil && chatErr == nil,
		"version":      agentVersion,
	})
}

func (s *fileServer) handleStat(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		methodNotAllowed(w)
		return
	}
	resolved, err := s.resolvePath(r, queryPath(r))
	if err != nil {
		respondError(w, err)
		return
	}
	info, err := os.Lstat(resolved.real)
	if errors.Is(err, os.ErrNotExist) || errors.Is(err, fs.ErrNotExist) {
		writeJSON(w, http.StatusOK, map[string]any{
			"path":     resolved.model,
			"exists":   false,
			"is_dir":   false,
			"size":     0,
			"mod_time": "",
			"mode":     "",
		})
		return
	}
	if err != nil {
		respondError(w, err)
		return
	}
	info, err = os.Stat(resolved.real)
	if err != nil {
		respondError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"path":      resolved.model,
		"real_path": resolved.real,
		"exists":    true,
		"is_dir":    info.IsDir(),
		"is_file":   info.Mode().IsRegular(),
		"size":      info.Size(),
		"mod_time":  info.ModTime().UTC().Format(time.RFC3339Nano),
		"mode":      fmt.Sprintf("%04o", info.Mode().Perm()),
	})
}

func (s *fileServer) handleList(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		methodNotAllowed(w)
		return
	}
	resolved, err := s.resolvePath(r, queryPath(r))
	if err != nil {
		respondError(w, err)
		return
	}
	info, err := os.Stat(resolved.real)
	if err != nil {
		respondError(w, err)
		return
	}
	if !info.IsDir() {
		writeAPIError(w, http.StatusBadRequest, "not_a_directory", "path is not a directory")
		return
	}
	entries, err := os.ReadDir(resolved.real)
	if err != nil {
		respondError(w, err)
		return
	}
	excluded := s.paths.traversalExcluded(resolved)
	items := make([]fileItem, 0, len(entries))
	for _, entry := range entries {
		if excluded(filepath.Join(resolved.real, entry.Name())) {
			continue
		}
		info, statErr := entry.Info()
		if statErr != nil {
			continue
		}
		item := fileItem{
			Name:    entry.Name(),
			IsDir:   info.IsDir(),
			Size:    info.Size(),
			ModTime: info.ModTime().UTC().Format(time.RFC3339Nano),
			Mode:    fmt.Sprintf("%04o", info.Mode().Perm()),
		}
		if info.Mode()&os.ModeSymlink != 0 {
			item.IsSymlink = true
			if target, targetErr := os.Stat(filepath.Join(resolved.real, entry.Name())); targetErr == nil {
				item.IsDir = target.IsDir()
				item.Size = target.Size()
				item.ModTime = target.ModTime().UTC().Format(time.RFC3339Nano)
			}
		}
		items = append(items, item)
	}
	sort.Slice(items, func(i, j int) bool {
		if items[i].IsDir != items[j].IsDir {
			return items[i].IsDir
		}
		return strings.ToLower(items[i].Name) < strings.ToLower(items[j].Name)
	})
	writeJSON(w, http.StatusOK, map[string]any{
		"path":  resolved.model,
		"items": items,
	})
}

func (s *fileServer) handleRead(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		methodNotAllowed(w)
		return
	}
	resolved, err := s.resolvePath(r, queryPath(r))
	if err != nil {
		respondError(w, err)
		return
	}
	file, err := os.Open(resolved.real)
	if err != nil {
		respondError(w, err)
		return
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		respondError(w, err)
		return
	}
	if info.IsDir() {
		writeAPIError(w, http.StatusBadRequest, "is_directory", "path is a directory")
		return
	}
	offset := int64(0)
	if raw := r.URL.Query().Get("offset"); raw != "" {
		parsed, parseErr := strconv.ParseInt(raw, 10, 64)
		if parseErr != nil || parsed < 0 {
			writeAPIError(w, http.StatusBadRequest, "invalid_offset", "offset must be a non-negative integer")
			return
		}
		offset = parsed
	}
	limit := int64(maxReadBytes)
	if raw := r.URL.Query().Get("limit"); raw != "" {
		parsed, parseErr := strconv.ParseInt(raw, 10, 64)
		if parseErr != nil || parsed < 0 {
			writeAPIError(w, http.StatusBadRequest, "invalid_limit", "limit must be a non-negative integer")
			return
		}
		limit = parsed
	}
	if limit > maxReadBytes {
		limit = maxReadBytes
	}
	if offset > info.Size() {
		offset = info.Size()
	}
	if _, err := file.Seek(offset, io.SeekStart); err != nil {
		respondError(w, err)
		return
	}
	length := info.Size() - offset
	if length > limit {
		length = limit
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Content-Length", strconv.FormatInt(length, 10))
	w.Header().Set("X-File-Size", strconv.FormatInt(info.Size(), 10))
	w.Header().Set("X-File-Offset", strconv.FormatInt(offset, 10))
	w.Header().Set("X-File-Mode", fmt.Sprintf("%04o", info.Mode().Perm()))
	w.Header().Set("X-File-ModTime", info.ModTime().UTC().Format(time.RFC3339Nano))
	w.WriteHeader(http.StatusOK)
	_, _ = io.CopyN(w, file, length)
}

func (s *fileServer) handleWrite(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		methodNotAllowed(w)
		return
	}
	resolved, err := s.resolvePath(r, queryPath(r))
	if err != nil {
		respondError(w, err)
		return
	}
	if resolved.isRoot() {
		writeAPIError(w, http.StatusBadRequest, "is_directory", "cannot write a directory")
		return
	}
	appendMode := r.URL.Query().Get("append") == "true" || r.URL.Query().Get("append") == "1"
	if err := os.MkdirAll(filepath.Dir(resolved.real), 0o755); err != nil {
		respondError(w, err)
		return
	}
	if appendMode {
		file, openErr := os.OpenFile(resolved.real, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
		if openErr != nil {
			respondError(w, openErr)
			return
		}
		written, copyErr := io.Copy(file, io.LimitReader(r.Body, maxReadBytes+1))
		closeErr := file.Close()
		if copyErr != nil {
			respondError(w, copyErr)
			return
		}
		if closeErr != nil {
			respondError(w, closeErr)
			return
		}
		if written > maxReadBytes {
			writeAPIError(w, http.StatusRequestEntityTooLarge, "file_too_large", "file exceeds the write limit")
			return
		}
		info, _ := os.Stat(resolved.real)
		writeJSON(w, http.StatusOK, map[string]any{"path": resolved.model, "bytes": written, "size": info.Size()})
		return
	}
	perm := os.FileMode(0o644)
	if existing, statErr := os.Stat(resolved.real); statErr == nil {
		if existing.IsDir() {
			writeAPIError(w, http.StatusBadRequest, "is_directory", "cannot overwrite a directory")
			return
		}
		perm = existing.Mode().Perm()
	}
	temp, err := os.CreateTemp(filepath.Dir(resolved.real), writeTempPattern)
	if err != nil {
		respondError(w, err)
		return
	}
	tempName := temp.Name()
	defer os.Remove(tempName)
	if err := temp.Chmod(perm); err != nil {
		_ = temp.Close()
		respondError(w, err)
		return
	}
	written, copyErr := io.Copy(temp, io.LimitReader(r.Body, maxReadBytes+1))
	closeErr := temp.Close()
	if copyErr != nil {
		respondError(w, copyErr)
		return
	}
	if closeErr != nil {
		respondError(w, closeErr)
		return
	}
	if written > maxReadBytes {
		writeAPIError(w, http.StatusRequestEntityTooLarge, "file_too_large", "file exceeds the write limit")
		return
	}
	if err := os.Rename(tempName, resolved.real); err != nil {
		respondError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"path": resolved.model, "bytes": written, "size": written})
}

type pathRequest struct {
	Path string `json:"path"`
}

func (s *fileServer) readJSONRequest(w http.ResponseWriter, r *http.Request, target any) bool {
	if r.Method != http.MethodPost {
		methodNotAllowed(w)
		return false
	}
	r.Body = http.MaxBytesReader(w, r.Body, 1<<20)
	decoder := json.NewDecoder(r.Body)
	if err := decoder.Decode(target); err != nil {
		writeAPIError(w, http.StatusBadRequest, "invalid_json", "request body must be valid JSON")
		return false
	}
	return true
}

func (s *fileServer) handleMkdir(w http.ResponseWriter, r *http.Request) {
	var req pathRequest
	if !s.readJSONRequest(w, r, &req) {
		return
	}
	resolved, err := s.resolvePath(r, req.Path)
	if err != nil {
		respondError(w, err)
		return
	}
	if err := os.MkdirAll(resolved.real, 0o755); err != nil {
		respondError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"path": resolved.model})
}

type renameRequest struct {
	From string `json:"from"`
	To   string `json:"to"`
}

func (s *fileServer) handleRename(w http.ResponseWriter, r *http.Request) {
	var req renameRequest
	if !s.readJSONRequest(w, r, &req) {
		return
	}
	from, err := s.resolvePath(r, req.From)
	if err != nil {
		respondError(w, err)
		return
	}
	to, err := s.resolvePath(r, req.To)
	if err != nil {
		respondError(w, err)
		return
	}
	if from.isRoot() || to.isRoot() {
		writeAPIError(w, http.StatusBadRequest, "invalid_path", "the workspace root cannot be renamed")
		return
	}
	if from.real == to.real {
		writeJSON(w, http.StatusOK, map[string]any{"from": from.model, "path": to.model})
		return
	}
	if _, err := os.Lstat(from.real); err != nil {
		respondError(w, err)
		return
	}
	if _, err := os.Lstat(to.real); err == nil {
		writeAPIError(w, http.StatusConflict, "already_exists", "destination already exists")
		return
	} else if !errors.Is(err, os.ErrNotExist) {
		respondError(w, err)
		return
	}
	if err := os.MkdirAll(filepath.Dir(to.real), 0o755); err != nil {
		respondError(w, err)
		return
	}
	if err := os.Rename(from.real, to.real); err != nil {
		respondError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"from": from.model, "path": to.model})
}

func (s *fileServer) handleDelete(w http.ResponseWriter, r *http.Request) {
	var req pathRequest
	if !s.readJSONRequest(w, r, &req) {
		return
	}
	resolved, err := s.resolvePath(r, req.Path)
	if err != nil {
		respondError(w, err)
		return
	}
	if resolved.isRoot() {
		writeAPIError(w, http.StatusBadRequest, "invalid_path", "the workspace root cannot be deleted")
		return
	}
	if err := os.RemoveAll(resolved.real); err != nil {
		respondError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"path": resolved.model, "deleted": true})
}

type copyRequest struct {
	From string `json:"from"`
	To   string `json:"to"`
}

func (s *fileServer) handleCopy(w http.ResponseWriter, r *http.Request) {
	var req copyRequest
	if !s.readJSONRequest(w, r, &req) {
		return
	}
	from, err := s.resolvePath(r, req.From)
	if err != nil {
		respondError(w, err)
		return
	}
	to, err := s.resolvePath(r, req.To)
	if err != nil {
		respondError(w, err)
		return
	}
	if to.isRoot() {
		writeAPIError(w, http.StatusBadRequest, "invalid_path", "cannot copy over the workspace root")
		return
	}
	fromInfo, err := os.Lstat(from.real)
	if err != nil {
		respondError(w, err)
		return
	}
	if fromInfo.IsDir() && withinRoot(from.real, to.real) {
		writeAPIError(w, http.StatusBadRequest, "copy_into_self", "cannot copy a folder into itself")
		return
	}
	if _, err := os.Lstat(to.real); err == nil {
		writeAPIError(w, http.StatusConflict, "already_exists", "destination already exists")
		return
	} else if !errors.Is(err, os.ErrNotExist) {
		respondError(w, err)
		return
	}
	if err := os.MkdirAll(filepath.Dir(to.real), 0o755); err != nil {
		respondError(w, err)
		return
	}
	count, bytes, err := copyTree(from.real, to.real, s.paths.traversalExcluded(from))
	if err != nil {
		respondError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"from": from.model, "path": to.model, "files": count, "bytes": bytes,
	})
}

func copyTree(from, to string, excluded func(string) bool) (int, int64, error) {
	if excluded != nil && excluded(from) {
		return 0, 0, nil
	}
	info, err := os.Lstat(from)
	if err != nil {
		return 0, 0, err
	}
	if info.Mode()&os.ModeSymlink != 0 {
		target, readErr := os.Readlink(from)
		if readErr != nil {
			return 0, 0, readErr
		}
		return 1, 0, os.Symlink(target, to)
	}
	if info.IsDir() {
		if err := os.MkdirAll(to, info.Mode().Perm()); err != nil {
			return 0, 0, err
		}
		entries, err := os.ReadDir(from)
		if err != nil {
			return 0, 0, err
		}
		files := 1
		var bytes int64
		for _, entry := range entries {
			subFiles, subBytes, err := copyTree(filepath.Join(from, entry.Name()), filepath.Join(to, entry.Name()), excluded)
			if err != nil {
				return files, bytes, err
			}
			files += subFiles
			bytes += subBytes
		}
		return files, bytes, nil
	}
	source, err := os.Open(from)
	if err != nil {
		return 0, 0, err
	}
	defer source.Close()
	dest, err := os.OpenFile(to, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, info.Mode().Perm())
	if err != nil {
		return 0, 0, err
	}
	written, copyErr := io.Copy(dest, source)
	closeErr := dest.Close()
	if copyErr != nil {
		return 0, written, copyErr
	}
	if closeErr != nil {
		return 0, written, closeErr
	}
	return 1, written, nil
}

type traversalFS struct {
	base     string
	excluded func(string) bool
}

func (f *traversalFS) path(name string) (string, error) {
	if !fs.ValidPath(name) {
		return "", &fs.PathError{Op: "open", Path: name, Err: fs.ErrInvalid}
	}
	full := filepath.Join(f.base, filepath.FromSlash(name))
	if f.excluded(full) {
		return "", &fs.PathError{Op: "open", Path: name, Err: fs.ErrNotExist}
	}
	return full, nil
}

func (f *traversalFS) Open(name string) (fs.File, error) {
	full, err := f.path(name)
	if err != nil {
		return nil, err
	}
	return os.Open(full)
}

func (f *traversalFS) ReadDir(name string) ([]fs.DirEntry, error) {
	full, err := f.path(name)
	if err != nil {
		return nil, err
	}
	return os.ReadDir(full)
}

func (f *traversalFS) Stat(name string) (fs.FileInfo, error) {
	full, err := f.path(name)
	if err != nil {
		return nil, err
	}
	return os.Stat(full)
}

type globRequest struct {
	Pattern string `json:"pattern"`
	Path    string `json:"path,omitempty"`
}

func (s *fileServer) handleGlob(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		methodNotAllowed(w)
		return
	}
	var req globRequest
	if !s.readJSONRequest(w, r, &req) {
		return
	}
	req.Pattern = strings.TrimSpace(req.Pattern)
	if req.Pattern == "" {
		writeAPIError(w, http.StatusBadRequest, "invalid_pattern", "pattern is required")
		return
	}
	if filepath.IsAbs(req.Pattern) || strings.HasPrefix(req.Pattern, "../") || req.Pattern == ".." {
		writeAPIError(w, http.StatusBadRequest, "invalid_pattern", "pattern must be relative to the search path")
		return
	}
	if req.Path == "" {
		req.Path = "/workspace"
	}
	base, err := s.resolvePath(r, req.Path)
	if err != nil {
		respondError(w, err)
		return
	}
	info, err := os.Stat(base.real)
	if err != nil {
		respondError(w, err)
		return
	}
	if !info.IsDir() {
		writeAPIError(w, http.StatusBadRequest, "not_a_directory", "search path is not a directory")
		return
	}
	matches, err := doublestar.Glob(
		&traversalFS{base: base.real, excluded: s.paths.traversalExcluded(base)},
		filepath.ToSlash(req.Pattern),
		doublestar.WithFilesOnly(),
		doublestar.WithNoFollow(),
	)
	if err != nil {
		writeAPIError(w, http.StatusBadRequest, "invalid_pattern", err.Error())
		return
	}
	excluded := s.paths.traversalExcluded(base)
	visible := make([]string, 0, len(matches))
	for _, match := range matches {
		candidate := filepath.Join(base.real, filepath.FromSlash(match))
		if excluded(candidate) {
			continue
		}
		info, statErr := os.Stat(candidate)
		if statErr != nil || info.IsDir() {
			continue
		}
		visible = append(visible, match)
	}
	matches = visible
	sort.Strings(matches)
	truncated := len(matches) > maxGlobResults
	if truncated {
		matches = matches[:maxGlobResults]
	}
	paths := make([]string, 0, len(matches))
	for _, match := range matches {
		if base.rel == "" {
			paths = append(paths, strings.TrimSuffix(base.model, "/")+"/"+filepath.ToSlash(match))
		} else {
			paths = append(paths, strings.TrimSuffix(base.model, "/")+"/"+filepath.ToSlash(match))
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"matches": paths, "truncated": truncated})
}

type grepRequest struct {
	Pattern         string `json:"pattern"`
	Path            string `json:"path,omitempty"`
	Glob            string `json:"glob,omitempty"`
	CaseInsensitive bool   `json:"case_insensitive,omitempty"`
	FilesOnly       bool   `json:"files_with_matches,omitempty"`
	MaxResults      int    `json:"max_results,omitempty"`
}

type grepMatch struct {
	Path       string `json:"path"`
	LineNumber int    `json:"line_number"`
	Line       string `json:"line"`
}

func (s *fileServer) handleGrep(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		methodNotAllowed(w)
		return
	}
	var req grepRequest
	if !s.readJSONRequest(w, r, &req) {
		return
	}
	if req.Pattern == "" {
		writeAPIError(w, http.StatusBadRequest, "invalid_pattern", "pattern is required")
		return
	}
	expression := req.Pattern
	if req.CaseInsensitive {
		expression = "(?i)" + expression
	}
	re, err := regexp.Compile(expression)
	if err != nil {
		writeAPIError(w, http.StatusBadRequest, "invalid_pattern", err.Error())
		return
	}
	if req.Path == "" {
		req.Path = "/workspace"
	}
	base, err := s.resolvePath(r, req.Path)
	if err != nil {
		respondError(w, err)
		return
	}
	info, err := os.Stat(base.real)
	if err != nil {
		respondError(w, err)
		return
	}
	if req.Glob == "" {
		req.Glob = "**/*"
	}
	if filepath.IsAbs(req.Glob) || strings.HasPrefix(req.Glob, "../") {
		writeAPIError(w, http.StatusBadRequest, "invalid_pattern", "glob must be relative")
		return
	}
	maxResults := req.MaxResults
	if maxResults <= 0 || maxResults > maxGrepResults {
		maxResults = maxGrepResults
	}
	matches := make([]grepMatch, 0, min(maxResults, 64))
	truncated := false
	addMatch := func(path, line string, lineNumber int) bool {
		if len(matches) >= maxResults {
			truncated = true
			return false
		}
		matches = append(matches, grepMatch{Path: path, LineNumber: lineNumber, Line: line})
		return true
	}
	searchFile := func(realPath, relative, modelPath string) error {
		fileInfo, statErr := os.Stat(realPath)
		if statErr != nil {
			return nil
		}
		if fileInfo.IsDir() || fileInfo.Size() > maxGrepFileBytes {
			return nil
		}
		if req.Glob != "" && req.Glob != "**/*" {
			matched, matchErr := doublestar.Match(req.Glob, filepath.ToSlash(relative))
			if matchErr != nil || !matched {
				return nil
			}
		}
		file, openErr := os.Open(realPath)
		if openErr != nil {
			return nil
		}
		defer file.Close()
		header := make([]byte, 8192)
		n, _ := file.Read(header)
		if strings.ContainsRune(string(header[:n]), 0) {
			return nil
		}
		if _, seekErr := file.Seek(0, io.SeekStart); seekErr != nil {
			return nil
		}
		buffered := make([]byte, 0, 64*1024)
		buf := make([]byte, 32*1024)
		lineNumber := 1
		foundInFile := false
		scanLine := func(raw string) bool {
			line := strings.TrimSuffix(raw, "\r")
			if int64(len(line)) > maxGrepLineBytes {
				line = line[:maxGrepLineBytes]
			}
			if !re.MatchString(line) {
				lineNumber++
				return true
			}
			foundInFile = true
			if req.FilesOnly {
				if !addMatch(modelPath, "", 0) {
					return false
				}
				return false
			}
			if !addMatch(modelPath, line, lineNumber) {
				return false
			}
			lineNumber++
			return true
		}
		for {
			readN, readErr := file.Read(buf)
			if readN > 0 {
				buffered = append(buffered, buf[:readN]...)
				for {
					index := strings.IndexByte(string(buffered), '\n')
					if index < 0 {
						break
					}
					line := string(buffered[:index])
					buffered = buffered[index+1:]
					if !scanLine(line) {
						return nil
					}
				}
				if len(buffered) > maxGrepLineBytes*2 {
					buffered = buffered[:maxGrepLineBytes]
				}
			}
			if readErr != nil {
				break
			}
		}
		if len(buffered) > 0 && (!req.FilesOnly || !foundInFile) {
			if !scanLine(string(buffered)) {
				return nil
			}
		}
		return nil
	}
	if info.IsDir() {
		excluded := s.paths.traversalExcluded(base)
		walkErr := filepath.WalkDir(base.real, func(realPath string, entry fs.DirEntry, walkErr error) error {
			if walkErr != nil {
				return nil
			}
			if excluded(realPath) {
				if entry.IsDir() {
					return filepath.SkipDir
				}
				return nil
			}
			if entry.IsDir() {
				return nil
			}
			relative, relErr := filepath.Rel(base.real, realPath)
			if relErr != nil {
				return nil
			}
			modelPath := strings.TrimSuffix(base.model, "/") + "/" + filepath.ToSlash(relative)
			_ = searchFile(realPath, relative, modelPath)
			if truncated || (req.FilesOnly && len(matches) >= maxResults) {
				return filepath.SkipAll
			}
			return nil
		})
		if walkErr != nil {
			respondError(w, walkErr)
			return
		}
	} else {
		modelPath := base.model
		if base.rel != "" {
			modelPath = strings.TrimSuffix(base.model, "/")
		}
		_ = searchFile(base.real, filepath.Base(base.real), modelPath)
	}
	writeJSON(w, http.StatusOK, map[string]any{"matches": matches, "truncated": truncated})
}

type zipRequest struct {
	Path string `json:"path"`
	Dest string `json:"dest"`
}

func (s *fileServer) handleZip(w http.ResponseWriter, r *http.Request) {
	var req zipRequest
	if !s.readJSONRequest(w, r, &req) {
		return
	}
	source, err := s.resolvePath(r, req.Path)
	if err != nil {
		respondError(w, err)
		return
	}
	if source.isRoot() {
		writeAPIError(w, http.StatusBadRequest, "invalid_path", "the workspace root cannot be zipped in place")
		return
	}
	info, err := os.Stat(source.real)
	if err != nil {
		respondError(w, err)
		return
	}
	if req.Dest == "" {
		req.Dest = source.model + ".zip"
	}
	dest, err := s.resolvePath(r, req.Dest)
	if err != nil {
		respondError(w, err)
		return
	}
	if dest.isRoot() || dest.real == source.real {
		writeAPIError(w, http.StatusBadRequest, "invalid_path", "invalid zip destination")
		return
	}
	if info.IsDir() && withinRoot(source.real, dest.real) {
		writeAPIError(w, http.StatusBadRequest, "invalid_path", "zip destination cannot be inside the source folder")
		return
	}
	if _, err := os.Lstat(dest.real); err == nil {
		writeAPIError(w, http.StatusConflict, "already_exists", "destination already exists")
		return
	} else if !errors.Is(err, os.ErrNotExist) {
		respondError(w, err)
		return
	}
	if err := os.MkdirAll(filepath.Dir(dest.real), 0o755); err != nil {
		respondError(w, err)
		return
	}
	temp, err := os.CreateTemp(filepath.Dir(dest.real), zipTempPattern)
	if err != nil {
		respondError(w, err)
		return
	}
	tempName := temp.Name()
	defer os.Remove(tempName)
	archive := zip.NewWriter(temp)
	rootName := filepath.Base(source.real)
	writeEntry := func(realPath, archiveName string, isDir bool) error {
		if isDir {
			header := &zip.FileHeader{Name: strings.TrimSuffix(archiveName, "/") + "/"}
			header.SetMode(0o755 | os.ModeDir)
			_, err := archive.CreateHeader(header)
			return err
		}
		entryInfo, statErr := os.Stat(realPath)
		if statErr != nil {
			return statErr
		}
		header, headerErr := zip.FileInfoHeader(entryInfo)
		if headerErr != nil {
			return headerErr
		}
		header.Name = archiveName
		header.Method = zip.Deflate
		writer, createErr := archive.CreateHeader(header)
		if createErr != nil {
			return createErr
		}
		file, openErr := os.Open(realPath)
		if openErr != nil {
			return openErr
		}
		defer file.Close()
		_, copyErr := io.Copy(writer, file)
		return copyErr
	}
	var zipErr error
	if info.IsDir() {
		if err := writeEntry(source.real, rootName, true); err != nil {
			zipErr = err
		}
		if zipErr == nil {
			excluded := s.paths.traversalExcluded(source)
			zipErr = filepath.WalkDir(source.real, func(realPath string, entry fs.DirEntry, walkErr error) error {
				if walkErr != nil {
					return walkErr
				}
				if excluded(realPath) {
					if entry.IsDir() {
						return filepath.SkipDir
					}
					return nil
				}
				relative, relErr := filepath.Rel(filepath.Dir(source.real), realPath)
				if relErr != nil {
					return relErr
				}
				if realPath == source.real {
					relative = rootName
				}
				if dest.real == realPath || filepath.Dir(dest.real) == realPath && filepath.Base(dest.real) == filepath.Base(realPath) {
					return nil
				}
				archiveName := filepath.ToSlash(relative)
				if entry.IsDir() {
					if realPath == source.real {
						return nil
					}
					return writeEntry(realPath, archiveName, true)
				}
				return writeEntry(realPath, archiveName, false)
			})
		}
	} else {
		zipErr = writeEntry(source.real, rootName, false)
	}
	if closeErr := archive.Close(); zipErr == nil {
		zipErr = closeErr
	}
	if closeErr := temp.Close(); zipErr == nil {
		zipErr = closeErr
	}
	if zipErr != nil {
		respondError(w, zipErr)
		return
	}
	zipInfo, statErr := os.Stat(tempName)
	if statErr != nil {
		respondError(w, statErr)
		return
	}
	if err := os.Rename(tempName, dest.real); err != nil {
		respondError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"path": dest.model, "bytes": zipInfo.Size()})
}
