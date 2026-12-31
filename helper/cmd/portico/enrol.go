package main

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"net/url"
	"text/tabwriter"
	"time"

	"github.com/chrisbanes/portico/helper/internal/discovery"
	"github.com/chrisbanes/portico/helper/internal/installation"
	"github.com/chrisbanes/portico/helper/internal/management"
	"github.com/chrisbanes/portico/helper/internal/portal"
	"github.com/chrisbanes/portico/helper/internal/service"
)

const loggingHint = "choose first with `portico logging enabled` or `portico logging disabled`"

// logging shows the installation's operational-support logging choice, or
// sets it. It is never chosen for the user.
func (s *session) logging(ctx context.Context, snap service.Snapshot) *failure {
	if len(s.o.args) == 0 {
		if s.o.json {
			s.emit(document{Logging: snap.Logging})
		} else {
			fmt.Fprintln(s.stdout, snap.Logging)
		}
		return nil
	}
	m := &management.Mutation{RequestID: service.NewUUID(), IssuedAt: time.Now().UTC(), ExpectedRevision: snap.Revision}
	receipt, failed := s.send(ctx, "setOperationalLogging", m, service.SetOperationalLoggingParams{Logging: installation.Logging(s.o.args[0])})
	if failed != nil {
		return failed
	}
	s.printAccepted(s.o.args[0], receipt)
	s.printReceipt(receipt, nil)
	return nil
}

func (s *session) discover(ctx context.Context) *failure {
	var result management.DiscoverResult
	if err := s.call(ctx, "discoverLocalApps", nil, nil, &result); err != nil {
		failed := callFailure(err)
		if failed.wire.Code == string(service.CodeCapabilityUnavailable) {
			failed.message = "automatic discovery is not available on this platform; `portico create <name> <port>` still works"
		}
		return failed
	}
	switch {
	case s.o.json:
		s.emit(document{Candidates: append([]discovery.Candidate{}, result.Candidates...)})
	case len(result.Candidates) == 0:
		fmt.Fprintln(s.stdout, "No Local Apps found.")
	default:
		w := tabwriter.NewWriter(s.stdout, 0, 0, 2, ' ', 0)
		fmt.Fprintln(w, "PORT\tPROCESS\tSUGGESTED NAME")
		for _, c := range result.Candidates {
			fmt.Fprintf(w, "%d\t%s\t%s\n", c.LocalAppPort, c.ProcessLabel, c.SuggestedPortalName)
		}
		w.Flush()
	}
	return nil
}

// create saves a new private Portal; the service validates every value.
func (s *session) create(ctx context.Context, revision uint64) *failure {
	name := s.o.args[0]
	m := &management.Mutation{RequestID: service.NewUUID(), IssuedAt: time.Now().UTC(), ExpectedRevision: revision}
	receipt, failed := s.send(ctx, "createPortal", m, service.CreatePortalParams{Name: name, Destination: s.o.destinationInput, PublicAccess: portal.PublicAccessModePrivate})
	if failed != nil {
		if failed.wire.Code == "uncertain" {
			failed.message = "outcome uncertain for request " + m.RequestID + "; check `portico list` before creating again, as a second create makes a second Portal"
		}
		return failed
	}
	s.printAccepted(name, receipt)
	if !s.o.json {
		fmt.Fprintln(s.stdout, "Portal ID: "+receipt.PortalID)
	}
	if !s.o.wait {
		if !s.o.json {
			fmt.Fprintf(s.stdout, "Run `portico login %s` to sign it in.\n", receipt.PortalID)
		}
		s.printReceipt(receipt, nil)
		return nil
	}
	e := s.enrol(ctx, receipt.PortalID, receipt.AcceptedRevision)
	s.printReceipt(receipt, e.wait)
	s.finish(*e.wait)
	return nil
}

func (s *session) login(ctx context.Context, portalID string) {
	e := s.enrol(ctx, portalID, 0)
	if s.o.json {
		d := document{Receipt: e.receipt, Wait: e.wait}
		if !s.o.wait {
			d.AuthenticationURL = e.url
		}
		s.emit(d)
	}
	// No wait result: the URL is delivered, which is all that was asked.
	if e.wait == nil {
		return
	}
	if !s.o.json {
		switch {
		case e.wait.Satisfied:
			fmt.Fprintln(s.stdout, "Online.")
		case e.wait.Reason == reasonDetached:
			fmt.Fprintln(s.stderr, "portico: stopped waiting")
		default:
			message := "portico: not done: " + e.wait.Reason
			if e.wait.Reason == string(service.CodeLoggingChoiceRequired) {
				message += ": " + loggingHint
			}
			fmt.Fprintln(s.stderr, message)
		}
	}
	s.finish(*e.wait)
}

type enrolled struct {
	receipt *management.Receipt // of resumeEnrolment, if one was accepted
	url     string
	wait    *waitResult // nil: URL delivered and --wait not asked for
}

// enrol follows a Portal from minRevision until it is online or evidently will
// not be, resuming its enrolment once it can. The URL arrives on this
// connection only, so nothing here reconnects. Detaching leaves every accepted
// intent in place.
func (s *session) enrol(ctx context.Context, portalID string, minRevision uint64) (e enrolled) {
	end := func(w waitResult) enrolled {
		e.wait = &w
		return e
	}
	if err := s.call(ctx, "subscribe", nil, nil, nil); err != nil {
		return end(lost(ctx))
	}
	var requestID string // of the accepted resumeEnrolment
	for {
		select {
		case <-ctx.Done():
			return end(waitResult{Reason: reasonDetached})
		case event, ok := <-s.c.Enrolment():
			switch {
			case !ok:
				return end(lost(ctx))
			case event.RequestID != requestID:
			case event.Kind == service.EnrolmentCancelled:
				// The same change that ended the attempt may not have been read
				// yet: ask for it, so it is named.
				var snap service.Snapshot
				if err := s.call(ctx, "getSnapshot", nil, nil, &snap); err != nil {
					return end(lost(ctx))
				}
				_, reason := enrolmentState(snap, portalIn(snap, portalID))
				return end(waitResult{Reason: cmp.Or(reason, "superseded")})
			case event.Kind == service.EnrolmentFailed:
				return end(waitResult{Reason: "loginFailed"})
			case event.Kind == service.EnrolmentAuthenticationURL:
				e.url = event.URL
				s.showURL(event.URL)
				if !s.o.wait {
					return e
				}
			}
		case snap, ok := <-s.c.Snapshots():
			if !ok {
				return end(lost(ctx))
			}
			if snap.Revision < minRevision {
				continue
			}
			p := portalIn(snap, portalID)
			if done, reason := enrolmentState(snap, p); done || reason != "" {
				return end(waitResult{Satisfied: done, Reason: reason})
			}
			if requestID != "" || !p.Availability[service.OpResumeEnrolment].Available {
				continue
			}
			m := &management.Mutation{RequestID: service.NewUUID(), IssuedAt: time.Now().UTC(), ExpectedRevision: snap.Revision}
			var receipt management.Receipt
			err := s.call(ctx, "resumeEnrolment", m, service.ResumeEnrolmentParams{PortalID: portalID}, &receipt)
			var refused *management.Error
			switch {
			case err == nil:
				requestID, e.receipt = m.RequestID, &receipt
			// Not a refusal: the call was cut off. A lost reply cannot be
			// recovered, as a new connection gets no URL.
			case !errors.As(err, &refused):
				return end(lost(ctx))
			default:
				switch service.Code(refused.Code) {
				// The state moved; the snapshot that says so is on its way.
				case service.CodeRevisionConflict, service.CodeNotAvailable:
				default:
					return end(waitResult{Reason: string(refused.Code)})
				}
			}
		}
	}
}

// enrolmentState reports whether p is online, or why it will not get there.
// Neither means keep waiting.
func enrolmentState(snap service.Snapshot, p *service.PortalSnapshot) (bool, string) {
	switch {
	case p == nil:
		return false, "portalRemoved"
	case p.Lifecycle != installation.LifecycleActive:
		return false, string(p.Lifecycle)
	case p.DesiredState != portal.DesiredStateEnabled:
		return false, "superseded"
	case p.Problem == service.ProblemStartFailed:
		return false, string(p.Problem)
	}
	if c := p.Connection; c != nil && c.Freshness == "current" {
		switch c.State {
		case portal.StateOnline:
			return true, ""
		case portal.StateError, portal.StateAwaitingApproval:
			return false, string(c.State)
		}
	}
	if snap.Service.Runtime == "unavailable" || snap.Service.Runtime == "loggingChoiceRequired" {
		return false, snap.Service.Runtime
	}
	return false, ""
}

// showURL gives the sign-in URL to this invocation's user. It is written
// nowhere else: not to stdout while waiting, and never into an error.
func (s *session) showURL(u string) {
	switch {
	case s.o.wait:
		fmt.Fprintln(s.stderr, "portico: sign in at "+u)
	case !s.o.json:
		fmt.Fprintln(s.stdout, u)
	}
	parsed, err := url.Parse(u)
	if s.o.noBrowser || err != nil || parsed.Scheme != "https" {
		return
	}
	if s.openURL(u) != nil {
		fmt.Fprintln(s.stderr, "portico: could not open a browser")
	}
}
