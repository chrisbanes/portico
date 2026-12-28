// portico is the command line client of a Portico installation. It
// speaks management v1 to portico-service; the service owns every domain
// rule. See docs/cli.md.
package main

import (
	"context"
	"errors"
	"flag"
	"io"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/chrisbanes/portico/helper/internal/installation"
	"github.com/chrisbanes/portico/helper/internal/ipc"
	"github.com/chrisbanes/portico/helper/internal/management"
	"github.com/chrisbanes/portico/helper/internal/portal"
	"github.com/chrisbanes/portico/helper/internal/service"
)

const usage = `usage: portico <command> [flags]

commands:
  list
  status <portal>
  url <portal>
  diagnostics [<portal>]
  start <portal>
  stop <portal>
  edit <portal> <port | http(s)://host:port>
  remove <portal>
  make-public <portal>
  make-private <portal>
  retry-public <portal>
  logging [enabled|disabled]
  discover
  create <name> <port | http(s)://host:port>
  login <portal>

<portal> is a UUID, or a Portal Name that only one Portal has.

logging is one choice for all Portals: whether Tailscale's standard
operational support logs are sent to Tailscale. It must be made before the
first create.

flags:
  --json          print one JSON document
  --wait          start, stop, remove: wait for the runtime to follow
                  edit: confirm only the saved destination
                  make-public, retry-public: wait for the public listener
                  make-private: wait until the public listener is closed
                  create, login: follow sign-in until the Portal is online
  --no-browser    login, create --wait: do not open the sign-in page
  --yes           remove, make-public: do not ask for confirmation
  --variant       production (default), dev or test
  --runtime-dir   test variant only: absolute directory of the management endpoint
`

// Exit codes.
const (
	exitOK          = 0
	exitService     = 1
	exitUsage       = 2
	exitPortal      = 3
	exitUnreachable = 4
	exitConfirm     = 5
	exitUncertain   = 6
	exitUnsatisfied = 7
	exitInterrupted = 130
)

// client is what the CLI needs of *management.Client.
type client interface {
	Call(ctx context.Context, method string, mutation *management.Mutation, params, result any) error
	Snapshots() <-chan service.Snapshot
	Enrolment() <-chan service.EnrolmentEvent
	Close() error
}

type env struct {
	dial           func(ctx context.Context, variant ipc.Variant, runtimeDir string) (client, error)
	stdin          io.Reader
	terminal       bool // stdin is a terminal
	stdout, stderr io.Writer
	// openURL shows a page in the user's browser, where there is one.
	openURL func(url string) error
}

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	// /dev/null also looks like a terminal here; its EOF declines the prompt.
	info, err := os.Stdin.Stat()
	os.Exit(run(ctx, os.Args[1:], env{
		dial:     dialService,
		stdin:    os.Stdin,
		terminal: err == nil && info.Mode()&os.ModeCharDevice != 0,
		stdout:   os.Stdout,
		stderr:   os.Stderr,
		openURL: func(url string) error {
			return openWith(opener(runtime.GOOS, os.Getenv), url)
		},
	}))
}

// opener is the command that opens a URL, or "" where the user would not see
// a browser.
func opener(goos string, getenv func(string) string) string {
	switch {
	case getenv("SSH_CONNECTION") != "":
	case goos == "darwin":
		return "open"
	case goos == "linux" && (getenv("DISPLAY") != "" || getenv("WAYLAND_DISPLAY") != ""):
		return "xdg-open"
	}
	return ""
}

// openWith runs name on url. xdg-open can last as long as the browser does,
// so a command still running after a few seconds is left alone.
func openWith(name, url string) error {
	if name == "" {
		return nil
	}
	cmd := exec.Command(name, url)
	if err := cmd.Start(); err != nil {
		return err
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case err := <-done:
		return err
	case <-time.After(5 * time.Second):
		return nil
	}
}

func dialService(ctx context.Context, variant ipc.Variant, runtimeDir string) (client, error) {
	var endpoint ipc.Endpoint
	var err error
	if variant == ipc.Test {
		endpoint, err = ipc.EndpointIn(runtimeDir, variant)
	} else {
		endpoint, err = ipc.UserEndpoint(variant)
	}
	if err != nil {
		return nil, err
	}
	c, err := management.Dial(ctx, endpoint)
	if err != nil {
		return nil, err
	}
	return c, nil
}

type options struct {
	command          string
	args             []string
	json, wait, yes  bool
	noBrowser        bool
	variant          ipc.Variant
	runtimeDir       string
	destinationInput portal.Destination
}

var argCounts = map[string][2]int{
	"list": {0, 0}, "status": {1, 1}, "url": {1, 1}, "diagnostics": {0, 1},
	"start": {1, 1}, "stop": {1, 1}, "edit": {2, 2}, "remove": {1, 1},
	"make-public": {1, 1}, "make-private": {1, 1}, "retry-public": {1, 1},
	"logging": {0, 1}, "discover": {0, 0}, "create": {2, 2}, "login": {1, 1},
}

var waitable = []string{"start", "stop", "edit", "remove", "create", "login", "make-public", "make-private", "retry-public"}

// parse accepts flags before, between and after the positional arguments.
func parse(args []string) (options, error) {
	var o options
	flags := flag.NewFlagSet("portico", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	flags.BoolVar(&o.json, "json", false, "")
	flags.BoolVar(&o.wait, "wait", false, "")
	flags.BoolVar(&o.yes, "yes", false, "")
	flags.BoolVar(&o.noBrowser, "no-browser", false, "")
	variant := flags.String("variant", "production", "")
	flags.StringVar(&o.runtimeDir, "runtime-dir", "", "")
	var positional []string
	for {
		if err := flags.Parse(args); err != nil {
			o.json = o.json || slices.Contains(args, "--json")
			return o, err
		}
		if args = flags.Args(); len(args) == 0 {
			break
		}
		positional, args = append(positional, args[0]), args[1:]
	}
	if len(positional) == 0 {
		return o, errors.New("no command")
	}
	o.command, o.args = positional[0], positional[1:]
	count, ok := argCounts[o.command]
	switch {
	case !ok:
		return o, errors.New("unknown command " + strconv.Quote(o.command))
	case len(o.args) < count[0] || len(o.args) > count[1]:
		return o, errors.New("wrong number of arguments for " + o.command)
	case o.wait && !slices.Contains(waitable, o.command):
		return o, errors.New("--wait does not apply to " + o.command)
	case o.yes && o.command != "remove" && o.command != "make-public":
		return o, errors.New("--yes applies only to remove and make-public")
	case o.noBrowser && o.command != "login" && !(o.command == "create" && o.wait):
		return o, errors.New("--no-browser applies only to login and create --wait")
	case o.command == "logging" && len(o.args) == 1 &&
		o.args[0] != string(installation.LoggingEnabled) && o.args[0] != string(installation.LoggingDisabled):
		return o, errors.New("logging is enabled or disabled")
	}
	switch *variant {
	case "production":
		o.variant = ipc.Production
	case "dev":
		o.variant = ipc.Dev
	case "test":
		o.variant = ipc.Test
	default:
		return o, errors.New("--variant is production, dev or test")
	}
	if o.variant == ipc.Test && !filepath.IsAbs(o.runtimeDir) {
		return o, errors.New("--variant test needs an absolute --runtime-dir")
	}
	if o.variant != ipc.Test && o.runtimeDir != "" {
		return o, errors.New("--runtime-dir applies only to --variant test")
	}
	if o.command == "edit" || o.command == "create" {
		var err error
		if o.destinationInput, err = parseDestination(o.args[1]); err != nil {
			return o, err
		}
	}
	return o, nil
}

// parseDestination reads syntax only; the service validates the values.
func parseDestination(s string) (portal.Destination, error) {
	bad := errors.New("destination is a port or http(s)://host:port")
	if port, err := strconv.ParseUint(s, 10, 16); err == nil {
		return portal.Destination{Kind: portal.DestinationLocalApp, Port: uint16(port)}, nil
	}
	u, err := url.Parse(s)
	// A copied URL often ends in "/"; the suffix check keeps "/#" refused.
	if err == nil && u.Path == "/" && strings.HasSuffix(s, "/") {
		u.Path = ""
	}
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.User != nil || u.Hostname() == "" ||
		u.Path != "" || u.RawQuery != "" || u.ForceQuery || u.Fragment != "" {
		return portal.Destination{}, bad
	}
	port, err := strconv.ParseUint(u.Port(), 10, 16)
	if err != nil {
		return portal.Destination{}, bad
	}
	return portal.Destination{Kind: portal.DestinationRemoteApp, Scheme: u.Scheme, Host: strings.ToLower(u.Hostname()), Port: uint16(port)}, nil
}

func run(ctx context.Context, args []string, e env) int {
	o, err := parse(args)
	if errors.Is(err, flag.ErrHelp) {
		io.WriteString(e.stdout, usage)
		return exitOK
	}
	s := &session{env: e, o: o}
	if err != nil {
		code := s.fail(&failure{exit: exitUsage, message: err.Error(), wire: wireError{Code: "usage"}})
		if !o.json {
			io.WriteString(e.stderr, usage)
		}
		return code
	}
	defer s.close()
	if err := s.run(ctx); err != nil {
		if ctx.Err() != nil && err.exit != exitUncertain {
			err = &failure{exit: exitInterrupted, message: "interrupted", wire: wireError{Code: "interrupted"}}
		} else if ctx.Err() != nil {
			err.exit = exitInterrupted
		}
		return s.fail(err)
	}
	return s.exit
}
