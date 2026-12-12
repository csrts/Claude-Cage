//go:build !unix

package apns

import (
	"errors"
	"os"

	"github.com/Lee-xeo/Claude-Cage/internal/host"
)

func openPrivateKeyFile(path string) (*os.File, error) {
	privateFileError := errors.New("apns: key file must be a private regular file")
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || host.CheckPrivateFile(path) != nil {
		return nil, privateFileError
	}
	file, err := os.Open(path)
	if err != nil {
		return nil, errors.New("apns: could not open key file")
	}
	opened, err := file.Stat()
	if err != nil || !opened.Mode().IsRegular() || !os.SameFile(info, opened) {
		file.Close()
		return nil, privateFileError
	}
	return file, nil
}
