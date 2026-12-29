package main

import (
	"encoding/json"
	"errors"
	"io/fs"
	"net/http"
	"os"
	"strings"
	"syscall"
)

type apiError struct {
	Status  int
	Code    string
	Message string
}

func (e *apiError) Error() string { return e.Message }

func writeJSON(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(value)
}

func writeAPIError(w http.ResponseWriter, status int, code, message string) {
	writeJSON(w, status, map[string]any{
		"error": map[string]any{"code": code, "message": message},
	})
}

func classifyFileError(err error) *apiError {
	if err == nil {
		return nil
	}
	var ae *apiError
	if errors.As(err, &ae) {
		return ae
	}
	switch {
	case errors.Is(err, errInvalidPath), errors.Is(err, errRootMutation):
		return &apiError{Status: http.StatusForbidden, Code: "forbidden", Message: err.Error()}
	case errors.Is(err, fs.ErrNotExist), errors.Is(err, os.ErrNotExist):
		return &apiError{Status: http.StatusNotFound, Code: "not_found", Message: "path not found"}
	case errors.Is(err, fs.ErrPermission), errors.Is(err, os.ErrPermission):
		return &apiError{Status: http.StatusForbidden, Code: "permission_denied", Message: "permission denied"}
	case errors.Is(err, fs.ErrExist), errors.Is(err, os.ErrExist):
		return &apiError{Status: http.StatusConflict, Code: "already_exists", Message: "destination already exists"}
	case strings.Contains(strings.ToLower(err.Error()), "is a directory"):
		return &apiError{Status: http.StatusBadRequest, Code: "is_directory", Message: "path is a directory"}
	case strings.Contains(strings.ToLower(err.Error()), "not a directory"):
		return &apiError{Status: http.StatusBadRequest, Code: "not_a_directory", Message: "path is not a directory"}
	case errors.Is(err, syscall.ELOOP),
		strings.Contains(strings.ToLower(err.Error()), "too many links"):
		return &apiError{Status: http.StatusBadRequest, Code: "invalid_path", Message: "too many levels of symbolic links"}
	default:
		return &apiError{Status: http.StatusInternalServerError, Code: "internal_error", Message: err.Error()}
	}
}

func respondError(w http.ResponseWriter, err error) {
	ae := classifyFileError(err)
	writeAPIError(w, ae.Status, ae.Code, ae.Message)
}
