//go:build unix

package apns

import (
	"errors"
	"os"
	"syscall"
)

func openPrivateKeyFile(path string) (*os.File, error) {
	// Refuse symlinks and avoid blocking on a FIFO even if a path is replaced
	// concurrently. Validate permissions on the open file before reading it.
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, errors.New("apns: could not open key file")
	}
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm()&0o077 != 0 {
		file.Close()
		return nil, errors.New("apns: key file must be a private regular file (for example, mode 0600)")
	}
	return file, nil
}
