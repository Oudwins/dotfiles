package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"math/rand/v2"
	"slices"
	"strings"
	"sync"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/types"
)

// Limits keep Hermes' sends clear of WhatsApp's spam detection, which bans
// accounts that message many strangers or send the same text to many chats.
type Limits struct {
	MinGap, MaxGap             time.Duration
	PerMinute, PerHour, PerDay int
	NewPerHour, NewPerDay      int
	SameTextChats              int
	// How long the account sends nothing after WhatsApp answers a send with 463,
	// its rate-limit error.
	Pause time.Duration
}

func (l Limits) describe() string {
	return fmt.Sprintf("Sends are spaced %s to %s apart, so the call takes a few seconds. To keep the account from being banned "+
		"as spam it sends at most %d messages per minute, %d per hour and %d per day; messages to at most %d new contacts "+
		"(chats that have never written to the account) per hour and %d per day; and the same message (text, or file and caption) to at most %d chats per hour. "+
		"When WhatsApp itself reports rate limiting, the account sends nothing for %s. "+
		"Past a limit the call fails with the time it can be retried; wait until then before sending that message.",
		l.MinGap, l.MaxGap, l.PerMinute, l.PerHour, l.PerDay, l.NewPerHour, l.NewPerDay, l.SameTextChats, l.Pause)
}

type limitError struct {
	reason string
	retry  time.Time
}

func (e limitError) Error() string {
	return fmt.Sprintf("not sent: %s. Wait until %s (in %s), then send it again; sending sooner fails the same way.",
		e.reason, e.retry.Format(time.RFC3339), time.Until(e.retry).Round(time.Second))
}

// pace holds the account's sends to one at a time. It fails when a limit is
// reached, else waits out a random gap after the previous send. The caller
// sends and records the message, then calls unlock. cold tells whether the
// chat has never written to the account.
func (a *App) pace(ctx context.Context, account string, chat types.JID, text string, hash []byte) (unlock func(), cold bool, err error) {
	a.mu.Lock()
	mu, ok := a.sending[account]
	if !ok {
		mu = &sync.Mutex{}
		a.sending[account] = mu
	}
	a.mu.Unlock()

	mu.Lock()
	cold, wait, err := a.checkLimits(ctx, account, chat, text, hash)
	if err == nil {
		select {
		case <-time.After(wait):
		case <-ctx.Done():
			err = ctx.Err()
		}
	}
	if err != nil {
		mu.Unlock()
		return nil, false, err
	}
	return mu.Unlock, cold, nil
}

// Hermes' sends of an account since ?2.
const sentSince = `FROM sent s JOIN messages m ON m.account = s.account AND m.chat = s.chat AND m.id = s.id
	LEFT JOIN media md ON md.account = s.account AND md.chat = s.chat AND md.id = s.id
	WHERE s.account = ?1 AND m.time > ?2`

func (a *App) checkLimits(ctx context.Context, account string, chat types.JID, text string, hash []byte) (cold bool, wait time.Duration, err error) {
	l := a.limits
	now := time.Now()
	day := now.Add(-24 * time.Hour).Unix()
	var paused int64
	err = a.db.QueryRowContext(ctx, `SELECT COALESCE(MAX(until), 0) FROM paused WHERE account = ?`, account).Scan(&paused)
	if err != nil {
		return false, 0, err
	}
	if until := time.Unix(paused, 0); until.After(now) {
		return false, 0, limitError{pausedReason, until}
	}
	if chat.Server != types.GroupServer {
		err = a.db.QueryRowContext(ctx, `SELECT NOT EXISTS (SELECT 1 FROM messages WHERE account = ? AND chat = ? AND from_me = 0)`,
			account, chat.String()).Scan(&cold)
		if err != nil {
			return false, 0, err
		}
	}
	sends, err := a.times(ctx, `SELECT m.time `+sentSince+` ORDER BY m.time`, account, day)
	if err != nil {
		return false, 0, err
	}
	// The other chats, by their latest send: sending to one already counted adds none.
	// Media is the same when its file and caption are.
	sameText, err := a.times(ctx, `SELECT MAX(m.time) `+sentSince+` AND s.chat != ?3 AND m.text = ?4
		AND COALESCE(md.hash, x'') = COALESCE(?5, x'') GROUP BY s.chat ORDER BY 1`,
		account, now.Add(-time.Hour).Unix(), chat.String(), text, hash)
	if err != nil {
		return false, 0, err
	}

	type limit struct {
		times  []time.Time
		max    int
		span   time.Duration
		reason string
	}
	limits := []limit{
		{sends, l.PerMinute, time.Minute, fmt.Sprintf("this account may send %d messages per minute", l.PerMinute)},
		{sends, l.PerHour, time.Hour, fmt.Sprintf("this account may send %d messages per hour", l.PerHour)},
		{sends, l.PerDay, 24 * time.Hour, fmt.Sprintf("this account may send %d messages per day", l.PerDay)},
		{sameText, l.SameTextChats, time.Hour, fmt.Sprintf("this account may send the same message to %d chats per hour", l.SameTextChats)},
	}
	if cold {
		newChats, err := a.times(ctx, `SELECT MAX(m.time) `+sentSince+` AND s.cold = 1 AND s.chat != ?3 GROUP BY s.chat ORDER BY 1`,
			account, day, chat.String())
		if err != nil {
			return false, 0, err
		}
		limits = append(limits,
			limit{newChats, l.NewPerHour, time.Hour, fmt.Sprintf("this account may send to %d new contacts (chats that have never written to it) per hour", l.NewPerHour)},
			limit{newChats, l.NewPerDay, 24 * time.Hour, fmt.Sprintf("this account may send to %d new contacts (chats that have never written to it) per day", l.NewPerDay)})
	}
	// Waiting for the latest retry clears every limit, as counts only drop.
	var hit limitError
	for _, limit := range limits {
		if retry := retryAt(limit.times, limit.max, limit.span, now); retry.After(hit.retry) {
			hit = limitError{limit.reason, retry}
		}
	}
	if !hit.retry.IsZero() {
		return false, 0, hit
	}

	gap := l.MinGap
	if l.MaxGap > l.MinGap {
		gap += rand.N(l.MaxGap - l.MinGap)
	}
	if len(sends) > 0 {
		// Send times are whole seconds; the previous send may have been up to 1s later.
		wait = sends[len(sends)-1].Add(time.Second + gap).Sub(now)
	}
	return cold, wait, nil
}

const pausedReason = "WhatsApp answered a send with its rate-limit error (463), so this account sends nothing for a while"

// pauseIfRateLimited stops the account's sends for the pause when WhatsApp
// rejected one as rate limited, and says until when.
func (a *App) pauseIfRateLimited(ctx context.Context, account string, err error) error {
	if !errors.Is(err, whatsmeow.ErrServerReturnedError) || !strings.HasSuffix(err.Error(), " 463") {
		return err
	}
	until := time.Now().Add(a.limits.Pause)
	log.Printf("%s rate limited by WhatsApp, pausing sends until %s", account, until.Format(time.RFC3339))
	_, dbErr := a.db.ExecContext(ctx, `INSERT INTO paused (account, until) VALUES (?, ?)
		ON CONFLICT DO UPDATE SET until = excluded.until`, account, until.Unix())
	return errors.Join(limitError{pausedReason, until}, dbErr)
}

// retryAt is when fewer than max of times, oldest first, fall within span
// before it; zero when that holds already at now or max is 0, no limit.
func retryAt(times []time.Time, max int, span time.Duration, now time.Time) time.Time {
	since := now.Add(-span)
	recent := slices.DeleteFunc(slices.Clone(times), func(t time.Time) bool { return !t.After(since) })
	if max <= 0 || len(recent) < max {
		return time.Time{}
	}
	return recent[len(recent)-max].Add(span)
}

func (a *App) times(ctx context.Context, query string, args ...any) ([]time.Time, error) {
	rows, err := a.db.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var times []time.Time
	for rows.Next() {
		var unix int64
		if err := rows.Scan(&unix); err != nil {
			return nil, err
		}
		times = append(times, time.Unix(unix, 0))
	}
	return times, rows.Err()
}
