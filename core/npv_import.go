package core

import (
	"errors"
	"os"

	"core/npvimport"
)

func handleNpvImport(params NpvImportParams) ([]string, error) {
	if params.Extension != ".npvt" && params.Extension != ".npvs" {
		return nil, npvMethodError("npv_unsupported", "This NapsternetV file type is not supported")
	}
	data, err := os.ReadFile(params.Path)
	if err != nil {
		return nil, npvMethodError("npv_invalid", "The selected file could not be read")
	}
	links, err := npvimport.Decode(data, params.Extension, params.Password)
	if err == nil {
		return links, nil
	}
	switch {
	case errors.Is(err, npvimport.ErrPasswordRequired):
		return nil, npvMethodError("npv_password_required", "This file requires a password")
	case errors.Is(err, npvimport.ErrInvalidPassword):
		return nil, npvMethodError("npv_invalid_password", "The password could not unlock this file")
	case errors.Is(err, npvimport.ErrUnsupported):
		return nil, npvMethodError("npv_unsupported", "This NapsternetV file variant is not supported")
	case errors.Is(err, npvimport.ErrNoProfiles):
		return nil, npvMethodError("npv_no_profiles", "No importable profiles were found in this file")
	default:
		return nil, npvMethodError("npv_invalid", "This NapsternetV file could not be decoded")
	}
}

func npvMethodError(code, message string) error {
	return &MethodError{Code: code, Message: message}
}
