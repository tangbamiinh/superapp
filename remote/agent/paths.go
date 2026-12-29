package main

import (
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

const (
	chatScopeHeader      = "X-Kelivo-Chat-Scope"
	internalWorkspaceDir = ".kelivo"
)

var chatScopePattern = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`)

var (
	errInvalidPath  = errors.New("path is outside the allowed workspace roots")
	errRootMutation = errors.New("the workspace root cannot be modified")
)

type pathResolver struct {
	workspaceRoot string
	chatRoot      string
	tmpRoot       string
}

func newPathResolver(workspaceRoot, chatRoot, tmpRoot string) *pathResolver {
	return &pathResolver{
		workspaceRoot: filepath.Clean(workspaceRoot),
		chatRoot:      filepath.Clean(chatRoot),
		tmpRoot:       filepath.Clean(tmpRoot),
	}
}

type resolvedPath struct {
	model string
	real  string
	root  string
	rel   string
	zone  string
}

func (s *agentServer) resolvePath(r *http.Request, modelPath string) (resolvedPath, error) {
	return s.files.resolvePath(r, modelPath)
}

func (s *fileServer) resolvePath(r *http.Request, modelPath string) (resolvedPath, error) {
	scope := strings.TrimSpace(r.Header.Get(chatScopeHeader))
	if scope == "" {
		return s.paths.resolve(modelPath)
	}
	if !chatScopePattern.MatchString(scope) {
		return resolvedPath{}, &apiError{
			Status:  http.StatusBadRequest,
			Code:    "invalid_chat_scope",
			Message: "invalid chat scope",
		}
	}
	scoped := *s.paths
	scoped.chatRoot = filepath.Join(s.paths.chatRoot, scope)
	clean := strings.TrimSpace(modelPath)
	if strings.HasPrefix(clean, "/") {
		clean = filepath.ToSlash(filepath.Clean(clean))
		if clean == "/chat" || strings.HasPrefix(clean, "/chat/") {
			if err := os.MkdirAll(scoped.chatRoot, 0o755); err != nil {
				return resolvedPath{}, err
			}
		}
	}
	return scoped.resolve(modelPath)
}

func (r *pathResolver) resolve(modelPath string) (resolvedPath, error) {
	p := strings.TrimSpace(modelPath)
	if p == "" {
		p = "/workspace"
	}
	if !strings.HasPrefix(p, "/") {
		p = "/workspace/" + p
	}
	p = filepath.ToSlash(filepath.Clean(p))

	var zone, root, rel string
	switch {
	case p == "/workspace":
		zone, root, rel = "/workspace", r.workspaceRoot, ""
	case strings.HasPrefix(p, "/workspace/"):
		zone, root = "/workspace", r.workspaceRoot
		rel = strings.TrimPrefix(p, "/workspace/")
	case p == "/chat":
		zone, root, rel = "/chat", r.chatRoot, ""
	case strings.HasPrefix(p, "/chat/"):
		zone, root = "/chat", r.chatRoot
		rel = strings.TrimPrefix(p, "/chat/")
	case p == "/tmp":
		zone, root, rel = "/tmp", r.tmpRoot, ""
	case strings.HasPrefix(p, "/tmp/"):
		zone, root = "/tmp", r.tmpRoot
		rel = strings.TrimPrefix(p, "/tmp/")
	default:
		return resolvedPath{}, errInvalidPath
	}

	if rel == ".." || strings.HasPrefix(rel, "../") || filepath.IsAbs(rel) {
		return resolvedPath{}, errInvalidPath
	}
	if rel == "." {
		rel = ""
	}
	if zone == "/workspace" &&
		(rel == internalWorkspaceDir || strings.HasPrefix(rel, internalWorkspaceDir+"/")) {
		return resolvedPath{}, errInvalidPath
	}
	realRoot, err := resolveRoot(root)
	if err != nil {
		return resolvedPath{}, err
	}
	real, err := secureJoin(realRoot, filepath.FromSlash(rel))
	if err != nil {
		return resolvedPath{}, err
	}
	if zone == "/workspace" && withinRoot(filepath.Join(realRoot, internalWorkspaceDir), real) {
		return resolvedPath{}, errInvalidPath
	}
	model := zone
	if rel != "" {
		model = zone + "/" + filepath.ToSlash(rel)
	}
	return resolvedPath{
		model: model,
		real:  real,
		root:  realRoot,
		rel:   filepath.ToSlash(rel),
		zone:  zone,
	}, nil
}

func (r *pathResolver) traversalExcluded(base resolvedPath) func(string) bool {
	if base.zone == "/chat" {
		allowedRoot := filepath.Clean(base.root)
		return func(candidate string) bool {
			clean := filepath.Clean(candidate)
			if !withinRoot(allowedRoot, clean) {
				return true
			}
			real, err := resolveWithMissingTail(clean)
			if err != nil {
				return true
			}
			return !withinRoot(allowedRoot, real)
		}
	}
	return r.isInternalWorkspacePath
}

func (r *pathResolver) isInternalWorkspacePath(candidate string) bool {
	realRoot, err := resolveRoot(r.workspaceRoot)
	if err != nil {
		return false
	}
	internalRoot := filepath.Join(realRoot, internalWorkspaceDir)
	if withinRoot(internalRoot, filepath.Clean(candidate)) {
		return true
	}
	real, err := resolveWithMissingTail(candidate)
	if err != nil {
		return false
	}
	return withinRoot(internalRoot, real)
}

func resolveRoot(root string) (string, error) {
	clean := filepath.Clean(root)
	if real, err := filepath.EvalSymlinks(clean); err == nil {
		return real, nil
	}
	// The workspace may not have been created yet on a fresh mount. Resolve the
	// nearest existing parent and append the remainder.
	return resolveWithMissingTail(clean)
}

func resolveWithMissingTail(abs string) (string, error) {
	abs = filepath.Clean(abs)
	parts := make([]string, 0, 8)
	current := abs
	for {
		if real, err := filepath.EvalSymlinks(current); err == nil {
			return filepath.Join(append([]string{real}, reverse(parts)...)...), nil
		}
		parent := filepath.Dir(current)
		if parent == current {
			return abs, nil
		}
		parts = append(parts, filepath.Base(current))
		current = parent
	}
}

func secureJoin(root, rel string) (string, error) {
	root = filepath.Clean(root)
	candidate := filepath.Clean(filepath.Join(root, rel))
	if !withinRoot(root, candidate) {
		return "", errInvalidPath
	}
	if real, err := filepath.EvalSymlinks(candidate); err == nil {
		if !withinRoot(root, real) {
			return "", errInvalidPath
		}
		return real, nil
	} else if !os.IsNotExist(err) {
		return "", err
	}
	// Resolve the deepest existing parent so a symlinked directory cannot
	// escape the workspace when a new child is created.
	parent := candidate
	tail := make([]string, 0, 4)
	for {
		realParent, err := filepath.EvalSymlinks(parent)
		if err == nil {
			if !withinRoot(root, realParent) {
				return "", errInvalidPath
			}
			return filepath.Join(append([]string{realParent}, reverse(tail)...)...), nil
		}
		if !os.IsNotExist(err) {
			return "", err
		}
		next := filepath.Dir(parent)
		if next == parent {
			return "", errInvalidPath
		}
		tail = append(tail, filepath.Base(parent))
		parent = next
	}
}

func withinRoot(root, candidate string) bool {
	rel, err := filepath.Rel(root, candidate)
	if err != nil {
		return false
	}
	return rel == "." || (rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)))
}

func reverse(values []string) []string {
	out := make([]string, len(values))
	for i := range values {
		out[i] = values[len(values)-1-i]
	}
	return out
}

func (p resolvedPath) isRoot() bool {
	return p.rel == ""
}
