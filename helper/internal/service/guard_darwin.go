package service

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

const (
	legacyHelperName = "portico-helper"
	// SZOMB in <sys/proc.h>.
	procStatusZombie = 5
	// macOS can list an exiting process as live briefly after kern.procargs2
	// stops returning its arguments.
	legacyHelperRecheckDelay = 10 * time.Millisecond
)

func guardSupported() error { return nil }

// ensureNoLegacyHelper fails with ErrPersistenceUnavailable while a released
// portico-helper for root's state directory is running, or when processes
// cannot be inspected. Mirrors isHelper in Portico/BackgroundService.swift.
// It never signals or stops the helper.
func ensureNoLegacyHelper(root *os.Root) error {
	rootInfo, err := root.Stat(".")
	if err != nil {
		return persistenceErr(err)
	}
	procs, err := unix.SysctlKinfoProcSlice("kern.proc.uid", os.Getuid())
	if err != nil {
		return persistenceErr(err)
	}
	self := int32(os.Getpid())
	for _, p := range procs {
		if p.Proc.P_stat == procStatusZombie || p.Proc.P_pid == self {
			continue
		}
		name := unix.ByteSliceToString(p.Proc.P_comm[:])
		if isLegacyHelper(
			name,
			rootInfo,
			func() ([]string, bool) { return processArgs(p.Proc.P_pid) },
			func() (bool, error) {
				time.Sleep(legacyHelperRecheckDelay)
				return isLiveLegacyHelper(p.Proc.P_pid)
			},
		) {
			return persistenceErr(errors.New("legacy portico-helper is still running"))
		}
	}
	return nil
}

func isLiveLegacyHelper(pid int32) (bool, error) {
	procs, err := unix.SysctlKinfoProcSlice("kern.proc.pid", int(pid))
	if err != nil {
		return false, err
	}
	if len(procs) == 0 {
		return false, nil
	}
	p := procs[0]
	return p.Proc.P_stat != procStatusZombie && unix.ByteSliceToString(p.Proc.P_comm[:]) == legacyHelperName, nil
}

// isLegacyHelper reports whether a process is a released portico-helper for
// rootInfo's state root. When arguments cannot be read, recheck distinguishes
// a live unreadable helper from one that is exiting.
func isLegacyHelper(
	name string,
	rootInfo fs.FileInfo,
	readArgs func() ([]string, bool),
	recheck func() (stillHelper bool, err error),
) bool {
	if name != legacyHelperName {
		return false
	}
	if args, ok := readArgs(); ok {
		return matchesLegacyArgs(args, rootInfo)
	}
	stillHelper, err := recheck()
	if err != nil {
		return true
	}
	if !stillHelper {
		return false
	}
	args, ok := readArgs()
	if !ok {
		return true
	}
	return matchesLegacyArgs(args, rootInfo)
}

func matchesLegacyArgs(args []string, rootInfo fs.FileInfo) bool {
	for i := 1; i < len(args); i++ {
		if matchesLegacyStateRoot(args[i], rootInfo) {
			return true
		}
	}
	return false
}

// matchesLegacyStateRoot reports whether arg names <state root>/tsnet for
// rootInfo, comparing the parent directory by file identity so symlinks and
// case differences resolve to the same root.
func matchesLegacyStateRoot(arg string, rootInfo fs.FileInfo) bool {
	cleaned := filepath.Clean(arg)
	if !filepath.IsAbs(cleaned) || !strings.EqualFold(filepath.Base(cleaned), identitiesDir) {
		return false
	}
	parentInfo, err := os.Stat(filepath.Dir(cleaned))
	if err != nil {
		return false
	}
	return os.SameFile(rootInfo, parentInfo)
}

func processArgs(pid int32) ([]string, bool) {
	raw, err := unix.SysctlRaw("kern.procargs2", int(pid))
	if err != nil {
		return nil, false
	}
	return parseProcArgs(raw)
}

// parseProcArgs decodes a KERN_PROCARGS2 buffer: int32 argc, executable path,
// NUL padding, then NUL-terminated argv strings.
func parseProcArgs(raw []byte) ([]string, bool) {
	if len(raw) <= 4 {
		return nil, false
	}
	argc := int(int32(binary.NativeEndian.Uint32(raw[:4])))
	if argc <= 0 {
		return nil, false
	}
	rest := raw[4:]
	i := bytes.IndexByte(rest, 0)
	if i < 0 {
		return nil, false
	}
	rest = bytes.TrimLeft(rest[i:], "\x00")
	if len(rest) == 0 {
		return nil, false
	}
	parts := bytes.Split(rest, []byte{0})
	if len(parts) < argc {
		return nil, false
	}
	args := make([]string, argc)
	for i := range argc {
		args[i] = string(parts[i])
	}
	return args, true
}

// setImmutable sets or clears name's UF_IMMUTABLE (uchg) flag, which its
// owner may change without root, and verifies the result.
func setImmutable(root *os.Root, name string, on bool) error {
	file, err := root.Open(name)
	if err != nil {
		return persistenceErr(err)
	}
	defer file.Close()
	var st unix.Stat_t
	if err := unix.Fstat(int(file.Fd()), &st); err != nil {
		return persistenceErr(err)
	}
	flags := st.Flags &^ unix.UF_IMMUTABLE
	if on {
		flags |= unix.UF_IMMUTABLE
	}
	if err := unix.Fchflags(int(file.Fd()), int(flags)); err != nil {
		return persistenceErr(err)
	}
	if err := file.Sync(); err != nil {
		return persistenceErr(err)
	}
	if immutable, err := isImmutable(file); err != nil {
		return err
	} else if immutable != on {
		return persistenceErr(os.ErrPermission)
	}
	return nil
}

func isImmutable(file *os.File) (bool, error) {
	var st unix.Stat_t
	if err := unix.Fstat(int(file.Fd()), &st); err != nil {
		return false, persistenceErr(err)
	}
	return st.Flags&unix.UF_IMMUTABLE != 0, nil
}

// refuseFlags refuses a target that already has a flag the guard would
// clear or that would stop it: uchg, uappnd, or any system (SF_*) flag.
// Other user flags, such as hidden, are not preserved by the guard.
func refuseFlags(info fs.FileInfo) error {
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return unsupportedErr(errors.New("no file flags"))
	}
	if st.Flags&(unix.UF_IMMUTABLE|unix.UF_APPEND|unix.SF_SETTABLE|unix.SF_SYNTHETIC) != 0 {
		return unsupportedErr(errors.New(info.Name() + " already has file flags"))
	}
	return nil
}
