package main

import (
	"bufio"
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"io"
	"strings"
	"time"

	"github.com/chrisbanes/portico/helper/internal/installation"
	"github.com/chrisbanes/portico/helper/internal/management"
	"github.com/chrisbanes/portico/helper/internal/portal"
	"github.com/chrisbanes/portico/helper/internal/service"
)

// callTimeout is longer than the service's own deadline, so it only bounds a
// service that has stopped answering.
const callTimeout = 30 * time.Second

type session struct {
	env
	o options
	c client
	// exit is the status of a run that printed its own result.
	exit int
}

func (s *session) close() {
	if s.c != nil {
		s.c.Close()
		s.c = nil
	}
}

func (s *session) connect(ctx context.Context) error {
	s.close()
	ctx, cancel := context.WithTimeout(ctx, callTimeout)
	defer cancel()
	c, err := s.dial(ctx, s.o.variant, s.o.runtimeDir)
	if err != nil {
		return err
	}
	s.c = c
	return nil
}

func (s *session) call(ctx context.Context, method string, mutation *management.Mutation, params, result any) error {
	ctx, cancel := context.WithTimeout(ctx, callTimeout)
	defer cancel()
	return s.c.Call(ctx, method, mutation, params, result)
}

func (s *session) snapshot(ctx context.Context) (service.Snapshot, *failure) {
	var snap service.Snapshot
	if err := s.call(ctx, "getSnapshot", nil, nil, &snap); err != nil {
		return snap, callFailure(err)
	}
	if code := snap.Service.StartupFailure; code != "" {
		return snap, &failure{exit: exitService, message: "the service could not load its state: " + string(code), wire: wireError{Code: string(code)}}
	}
	return snap, nil
}

func (s *session) run(ctx context.Context) *failure {
	if err := s.connect(ctx); err != nil {
		return dialFailure(err)
	}
	if s.o.command == "diagnostics" && len(s.o.args) == 0 {
		return s.diagnostics(ctx, "")
	}
	snap, failed := s.snapshot(ctx)
	if failed != nil {
		return failed
	}
	switch s.o.command {
	case "list":
		s.printList(snap.Portals)
		return nil
	case "logging":
		return s.logging(ctx, snap)
	case "discover":
		return s.discover(ctx)
	case "create":
		return s.create(ctx, snap.Revision)
	}
	p, failed := find(snap.Portals, s.o.args[0])
	if failed != nil {
		return failed
	}
	switch s.o.command {
	case "status":
		s.printStatus(p)
	case "url":
		return s.printURL(p)
	case "diagnostics":
		return s.diagnostics(ctx, p.ID)
	case "login":
		s.login(ctx, p.ID)
	default:
		return s.mutate(ctx, snap.Revision, p)
	}
	return nil
}

// find selects by UUID, then by a Portal Name exactly one Portal has.
func find(portals []service.PortalSnapshot, selector string) (service.PortalSnapshot, *failure) {
	var named []service.PortalSnapshot
	for _, p := range portals {
		if p.ID == strings.ToLower(selector) {
			return p, nil
		}
		if p.Name == selector {
			named = append(named, p)
		}
	}
	switch len(named) {
	case 1:
		return named[0], nil
	case 0:
		return service.PortalSnapshot{}, &failure{exit: exitPortal, message: fmt.Sprintf("no Portal %q", selector), wire: wireError{Code: string(service.CodeNotFound)}}
	}
	ids := make([]string, len(named))
	for i, p := range named {
		ids[i] = p.ID
	}
	return service.PortalSnapshot{}, &failure{
		exit:    exitPortal,
		message: fmt.Sprintf("%d Portals are named %q; use a UUID: %s", len(named), selector, strings.Join(ids, ", ")),
		wire:    wireError{Code: "ambiguousPortal"},
		portals: named,
	}
}

func (s *session) diagnostics(ctx context.Context, portalID string) *failure {
	var result management.DiagnosticsResult
	if err := s.call(ctx, "getDiagnostics", nil, management.DiagnosticsParams{PortalID: portalID}, &result); err != nil {
		return callFailure(err)
	}
	s.printReport(result.Report)
	return nil
}

// confirm guards an action behind notice: a terminal answers a prompt, anything
// else --yes.
func (s *session) confirm(ctx context.Context, p service.PortalSnapshot, notice, action string) *failure {
	fmt.Fprintln(s.stderr, notice)
	if s.o.yes {
		return nil
	}
	refused := &failure{exit: exitConfirm, message: s.o.command + " needs confirmation; pass --yes", wire: wireError{Code: string(service.CodeConfirmationRequired), PortalID: p.ID}}
	if !s.terminal || s.o.json {
		return refused
	}
	fmt.Fprintf(s.stderr, "%s %s (%s)? Type yes: ", action, p.Name, p.ID)
	answer := make(chan string, 1)
	go func() {
		line, _ := bufio.NewReader(s.stdin).ReadString('\n')
		answer <- strings.TrimSpace(line)
	}()
	select {
	case line := <-answer:
		if line == "yes" {
			return nil
		}
		refused.message = s.o.command + " declined"
		return refused
	case <-ctx.Done():
		return &failure{exit: exitInterrupted}
	}
}

const (
	removalNotice = "Removing a Portal deletes only local state. Its Tailscale device may remain in your tailnet."
	publicNotice  = "Anyone on the internet who has the URL can use a public Portal. Your tailnet policy does not protect public traffic, so the Local App needs its own security."
)

// mutate sends one intent against the revision p was read at. A conflict is
// reported, never retried: the user decides against fresh state.
func (s *session) mutate(ctx context.Context, revision uint64, p service.PortalSnapshot) *failure {
	var method string
	var params any
	switch s.o.command {
	case "start":
		method, params = "setDesiredState", service.SetDesiredStateParams{PortalID: p.ID, State: portal.DesiredStateEnabled}
	case "stop":
		method, params = "setDesiredState", service.SetDesiredStateParams{PortalID: p.ID, State: portal.DesiredStateStopped}
	case "edit":
		method, params = "setDestination", service.SetDestinationParams{PortalID: p.ID, Destination: s.o.destinationInput}
	case "remove":
		if failed := s.confirm(ctx, p, removalNotice, "Remove"); failed != nil {
			return failed
		}
		method, params = "removePortal", service.RemovePortalParams{PortalID: p.ID, Confirmed: true}
		if p.Lifecycle == installation.LifecyclePendingRemoval && p.Availability[service.OpRetryRemoval].Available {
			method, params = "retryRemoval", service.RetryRemovalParams{PortalID: p.ID}
		}
	case "make-public":
		if failed := s.confirm(ctx, p, publicNotice, "Make public"); failed != nil {
			return failed
		}
		method, params = "setPublicAccess", service.SetPublicAccessParams{PortalID: p.ID, PublicAccess: portal.PublicAccessModePublic, Confirmed: true}
	case "make-private":
		method, params = "setPublicAccess", service.SetPublicAccessParams{PortalID: p.ID, PublicAccess: portal.PublicAccessModePrivate}
	case "retry-public":
		method, params = "retryPublicAccess", service.RetryPublicAccessParams{PortalID: p.ID}
	}
	receipt, failed := s.send(ctx, method, &management.Mutation{RequestID: newRequestID(), IssuedAt: time.Now().UTC(), ExpectedRevision: revision}, params)
	if failed != nil {
		return failed
	}
	s.printAccepted(p.Name, receipt)
	if !s.o.wait {
		s.printReceipt(receipt, nil)
		return nil
	}
	outcome := s.await(ctx, p.ID, receipt)
	s.printReceipt(receipt, &outcome)
	s.finish(outcome)
	return nil
}

// finish sets the exit status of a wait that printed its own result.
func (s *session) finish(outcome waitResult) {
	switch {
	case outcome.Satisfied:
	case outcome.Reason == reasonDetached:
		s.exit = exitInterrupted
	default:
		s.exit = exitUnsatisfied
	}
}

// send makes one mutation and recovers an uncertain outcome under the same
// request ID, resending the identical request once if it was never accepted.
func (s *session) send(ctx context.Context, method string, m *management.Mutation, params any) (management.Receipt, *failure) {
	uncertain := &failure{
		exit:    exitUncertain,
		message: "outcome uncertain for request " + m.RequestID + "; check the Portal before running this again",
		wire:    wireError{Code: "uncertain", RequestID: m.RequestID},
	}
	for resent := false; ; resent = true {
		var receipt management.Receipt
		err := s.call(ctx, method, m, params, &receipt)
		if err == nil {
			return receipt, nil
		}
		if !errors.Is(err, management.ErrUncertain) {
			failed := callFailure(err)
			failed.wire.RequestID = m.RequestID
			return receipt, failed
		}
		if ctx.Err() != nil || s.connect(ctx) != nil {
			return receipt, uncertain
		}
		var result management.RequestResult
		query := management.RequestResultParams{RequestID: m.RequestID, IssuedAt: m.IssuedAt.Format(time.RFC3339Nano)}
		switch err := s.call(ctx, "getRequestResult", nil, query, &result); {
		case err == nil && result.Receipt != nil:
			return *result.Receipt, nil
		case err != nil || !result.NotAccepted || resent:
			return receipt, uncertain
		}
	}
}

type waitResult struct {
	Satisfied bool   `json:"satisfied"`
	Reason    string `json:"reason,omitempty"`
}

const (
	reasonDetached = "detached"
	reasonBlocked  = "blocked"
)

// lost is why a wait ends when the connection does.
func lost(ctx context.Context) waitResult {
	if ctx.Err() != nil {
		return waitResult{Reason: reasonDetached}
	}
	return waitResult{Reason: "disconnected"}
}

// await follows snapshots from the accepted revision until the runtime has
// done what receipt asked, or evidently will not. Detaching leaves the
// accepted intent in place.
func (s *session) await(ctx context.Context, portalID string, receipt management.Receipt) waitResult {
	if err := s.call(ctx, "subscribe", nil, nil, nil); err != nil {
		return lost(ctx)
	}
	for {
		select {
		case <-ctx.Done():
			return waitResult{Reason: reasonDetached}
		case snap, ok := <-s.c.Snapshots():
			if !ok {
				return lost(ctx)
			}
			if snap.Revision < receipt.AcceptedRevision {
				continue
			}
			if done, reason := s.settled(snap, portalID); done || reason != "" {
				return waitResult{Satisfied: done, Reason: reason}
			}
		}
	}
}

// settled reports whether snap shows the command done, or why it will not be.
// Neither means keep waiting.
func (s *session) settled(snap service.Snapshot, portalID string) (bool, string) {
	p := portalIn(snap, portalID)
	if p == nil {
		if s.o.command == "remove" {
			return true, ""
		}
		return false, "portalRemoved"
	}
	active := p.Lifecycle == installation.LifecycleActive
	// A snapshot taken before the runtime has followed the intent can still
	// carry an older problem, so each command watches only what it can cause.
	var failed bool
	switch s.o.command {
	case "start":
		if !active {
			return false, string(p.Lifecycle)
		}
		if p.DesiredState != portal.DesiredStateEnabled {
			return false, "superseded"
		}
		var current portal.State // of a connection the runtime still reports
		if p.Connection != nil && p.Connection.Freshness == "current" {
			current = p.Connection.State
		}
		switch {
		// An earlier stop can leave closeFailed until the runtime follows.
		case p.Problem == service.ProblemStartFailed:
			failed = true
		case current == portal.StateOnline:
			return true, ""
		case current == portal.StateError, current == portal.StateAwaitingApproval, current == portal.StateAuthenticating:
			return false, string(current)
		}
	case "stop":
		if !active {
			return false, string(p.Lifecycle)
		}
		if p.DesiredState != portal.DesiredStateStopped {
			return false, "superseded"
		}
		if p.Problem == "" && (p.Connection == nil || p.Connection.State == portal.StateStopped) {
			return true, ""
		}
		failed = p.Problem == service.ProblemCloseFailed
	case "make-public", "retry-public":
		switch {
		case !active:
			return false, string(p.Lifecycle)
		case p.PublicAccess != portal.PublicAccessModePublic:
			return false, "superseded"
		case p.DesiredState != portal.DesiredStateEnabled:
			return false, "stopped"
		case p.Problem == service.ProblemStartFailed:
			failed = true
		case p.Connection == nil || p.Connection.Freshness != "current":
		case p.Connection.PublicAccessStatus == portal.PublicAccessStatusEnabled:
			return true, ""
		case p.Connection.PublicAccessStatus == portal.PublicAccessStatusBlocked:
			return false, reasonBlocked
		case p.Connection.State == portal.StateError, p.Connection.State == portal.StateAwaitingApproval, p.Connection.State == portal.StateAuthenticating:
			return false, string(p.Connection.State)
		}
	case "make-private":
		switch {
		case !active:
			return false, string(p.Lifecycle)
		case p.PublicAccess != portal.PublicAccessModePrivate:
			return false, "superseded"
		case p.Problem == service.ProblemCloseFailed:
			failed = true
		case p.Connection == nil || p.Connection.PublicAccessStatus == portal.PublicAccessStatusOff:
			return true, ""
		}
	case "edit":
		if !active || p.Destination != s.o.destinationInput {
			return false, "superseded"
		}
		return true, ""
	case "remove":
		failed = p.Problem == service.ProblemRemovalFailed
	}
	switch {
	case failed:
		return false, string(p.Problem)
	// No runtime is started until a logging choice exists.
	case snap.Service.Runtime == "unavailable", snap.Service.Runtime == "loggingChoiceRequired":
		return false, snap.Service.Runtime
	}
	return false, ""
}

func portalIn(snap service.Snapshot, id string) *service.PortalSnapshot {
	for i := range snap.Portals {
		if snap.Portals[i].ID == id {
			return &snap.Portals[i]
		}
	}
	return nil
}

func newRequestID() string {
	var b [16]byte
	_, _ = io.ReadFull(rand.Reader, b[:])
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}
