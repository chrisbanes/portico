package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"strconv"
	"strings"
	"text/tabwriter"

	"github.com/chrisbanes/portico/helper/internal/discovery"
	"github.com/chrisbanes/portico/helper/internal/installation"
	"github.com/chrisbanes/portico/helper/internal/ipc"
	"github.com/chrisbanes/portico/helper/internal/management"
	"github.com/chrisbanes/portico/helper/internal/portal"
	"github.com/chrisbanes/portico/helper/internal/service"
)

// document is the one JSON object --json prints.
type document struct {
	Version int                      `json:"version"`
	Command string                   `json:"command"`
	Portals []service.PortalSnapshot `json:"portals,omitzero"`
	Portal  *service.PortalSnapshot  `json:"portal,omitempty"`
	URL     string                   `json:"url,omitempty"`
	Report  string                   `json:"report,omitempty"`
	Receipt *management.Receipt      `json:"receipt,omitempty"`
	Wait    *waitResult              `json:"wait,omitempty"`
	Error   *wireError               `json:"error,omitempty"`

	Logging           installation.Logging  `json:"logging,omitempty"`
	Candidates        []discovery.Candidate `json:"candidates,omitzero"`
	AuthenticationURL string                `json:"authenticationURL,omitempty"`
}

type wireError struct {
	Code      string `json:"code"`
	Field     string `json:"field,omitempty"`
	PortalID  string `json:"portalID,omitempty"`
	Retryable bool   `json:"retryable"`
	RequestID string `json:"requestID,omitempty"`
}

type failure struct {
	exit    int
	message string
	wire    wireError
	portals []service.PortalSnapshot // the matches of an ambiguous name
}

func unreachable(code, message string, retryable bool) *failure {
	return &failure{exit: exitUnreachable, message: message, wire: wireError{Code: code, Retryable: retryable}}
}

// callFailure maps a management call's error. Transport errors carry no
// endpoint path, and their text is not repeated.
func callFailure(err error) *failure {
	var wire *management.Error
	switch {
	case errors.As(err, &wire):
		f := &failure{exit: exitService, message: string(wire.Code), wire: wireError{Code: string(wire.Code), Field: wire.Field, PortalID: wire.PortalID, Retryable: wire.Retryable}}
		if wire.Field != "" {
			f.message += " (" + wire.Field + ")"
		}
		switch service.Code(wire.Code) {
		case service.CodeNotFound:
			f.exit = exitPortal
		case service.CodeConfirmationRequired:
			f.exit = exitConfirm
		case service.CodeLoggingChoiceRequired:
			f.message += ": " + loggingHint
		case service.CodeRevisionConflict:
			f.message += ": the state changed since it was read; check it and run the command again"
		}
		if wire.Code == ipc.CodeIncompatibleVersion {
			f.exit = exitUnreachable
		}
		return f
	case errors.Is(err, context.DeadlineExceeded), errors.Is(err, net.ErrClosed):
		return unreachable("unreachable", "the service stopped answering", true)
	}
	return unreachable("unreachable", "could not talk to the service", true)
}

func dialFailure(err error) *failure {
	switch {
	case errors.Is(err, ipc.ErrNotRunning):
		return unreachable("serviceNotRunning", "portico-service is not running", true)
	case errors.Is(err, ipc.ErrUnsafeEndpoint), errors.Is(err, ipc.ErrPeerRejected), errors.Is(err, ipc.ErrRoot):
		return unreachable("unsafeEndpoint", strings.TrimPrefix(err.Error(), "ipc: "), false)
	}
	return callFailure(err)
}

func (s *session) emit(d document) {
	d.Version, d.Command = 1, s.o.command
	_ = json.NewEncoder(s.stdout).Encode(d)
}

func (s *session) fail(f *failure) int {
	switch {
	case s.o.json:
		s.emit(document{Error: &f.wire, Portals: f.portals})
	case f.message != "":
		fmt.Fprintln(s.stderr, "portico: "+f.message)
	}
	return f.exit
}

// state summarises a Portal in one word or two.
func state(p service.PortalSnapshot) string {
	switch {
	case p.Lifecycle != installation.LifecycleActive && p.Problem != "":
		return fmt.Sprintf("%s (%s)", p.Lifecycle, p.Problem)
	case p.Lifecycle != installation.LifecycleActive:
		return string(p.Lifecycle)
	case p.Problem != "":
		return string(p.Problem)
	case p.Connection == nil:
		return "-"
	case p.Connection.Freshness != "current" && p.Connection.State != portal.StateStopped:
		return string(p.Connection.State) + " (last known)"
	}
	return string(p.Connection.State)
}

func destination(d portal.Destination) string {
	if d.Kind == portal.DestinationLocalApp {
		return "127.0.0.1:" + strconv.Itoa(int(d.Port))
	}
	return d.Scheme + "://" + net.JoinHostPort(d.Host, strconv.Itoa(int(d.Port)))
}

func portalURL(p service.PortalSnapshot) string {
	if p.Connection == nil {
		return ""
	}
	return p.Connection.PortalURL
}

func (s *session) printList(portals []service.PortalSnapshot) {
	switch {
	case s.o.json:
		s.emit(document{Portals: append([]service.PortalSnapshot{}, portals...)})
	case len(portals) == 0:
		fmt.Fprintln(s.stdout, "No Portals.")
	default:
		w := tabwriter.NewWriter(s.stdout, 0, 0, 2, ' ', 0)
		fmt.Fprintln(w, "NAME\tID\tDESIRED\tSTATE\tDESTINATION\tURL")
		for _, p := range portals {
			fmt.Fprintf(w, "%s\t%s\t%s\t%s\t%s\t%s\n", p.Name, p.ID, p.DesiredState, state(p), destination(p.Destination), portalURL(p))
		}
		w.Flush()
	}
}

func (s *session) printStatus(p service.PortalSnapshot) {
	if s.o.json {
		s.emit(document{Portal: &p})
		return
	}
	w := tabwriter.NewWriter(s.stdout, 0, 0, 2, ' ', 0)
	row := func(name, value string) {
		if value != "" {
			fmt.Fprintf(w, "%s:\t%s\n", name, value)
		}
	}
	row("Name", p.Name)
	row("ID", p.ID)
	row("Desired", string(p.DesiredState))
	row("State", state(p))
	row("Destination", destination(p.Destination))
	row("Public access", string(p.PublicAccess))
	blocked := false
	if c := p.Connection; c != nil {
		status := string(c.PublicAccessStatus)
		if c.Freshness != "current" && c.PublicAccessStatus != portal.PublicAccessStatusOff && status != "" {
			status += " (last known)"
		}
		row("Public status", status)
		blocked = c.PublicAccessStatus == portal.PublicAccessStatusBlocked
	}
	row("Reachability", string(p.Reachability))
	row("URL", portalURL(p))
	if p.Connection != nil {
		row("Addresses", strings.Join(p.Connection.Addresses, ", "))
	}
	if p.RemovalAssignedName != nil {
		row("Tailnet device", *p.RemovalAssignedName)
	}
	w.Flush()
	if blocked {
		fmt.Fprintln(s.stdout, blockedGuidance)
	}
}

// blockedGuidance is fixed text: the service does not say why Funnel refused.
const blockedGuidance = "The Portal is not public; it still serves your tailnet. A tailnet administrator must allow Funnel for this device " +
	"and turn on MagicDNS and HTTPS certificates; Portico cannot change these settings. Then run: portico retry-public"

func (s *session) printURL(p service.PortalSnapshot) *failure {
	u := portalURL(p)
	if u == "" {
		return &failure{exit: exitService, message: "no Portal URL is known for " + p.Name, wire: wireError{Code: string(service.CodeNotAvailable), PortalID: p.ID}}
	}
	if p.Connection.Freshness != "current" {
		fmt.Fprintln(s.stderr, "portico: warning: this URL is last known, not current")
	}
	if s.o.json {
		s.emit(document{Portal: &p, URL: u})
	} else {
		fmt.Fprintln(s.stdout, u)
	}
	return nil
}

func (s *session) printReport(report string) {
	if s.o.json {
		s.emit(document{Report: report})
		return
	}
	fmt.Fprintln(s.stdout, strings.TrimSuffix(report, "\n"))
}

// printAccepted tells a human the intent is in before any waiting starts.
func (s *session) printAccepted(subject string, r management.Receipt) {
	if s.o.json {
		return
	}
	verb := "Accepted"
	if r.Outcome == service.OutcomeNoOp {
		verb = "No change"
	}
	fmt.Fprintf(s.stdout, "%s: %s %s\n", verb, s.o.command, subject)
}

func (s *session) printReceipt(r management.Receipt, wait *waitResult) {
	switch {
	case s.o.json:
		s.emit(document{Receipt: &r, Wait: wait})
	case wait == nil:
	case wait.Satisfied:
		fmt.Fprintln(s.stdout, "Done.")
	case wait.Reason == reasonDetached:
		fmt.Fprintln(s.stderr, "portico: stopped waiting; the request stays accepted")
	default:
		fmt.Fprintln(s.stderr, "portico: accepted, but not done: "+wait.Reason)
		if wait.Reason == reasonBlocked {
			fmt.Fprintln(s.stderr, blockedGuidance)
		}
	}
}
