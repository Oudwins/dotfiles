package main

import (
	"cmp"
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"math"
	"net/http"
	"path"
	"slices"
	"strings"
	"time"

	"github.com/emersion/go-ical"
	"github.com/emersion/go-webdav"
	"github.com/emersion/go-webdav/caldav"
	"github.com/modelcontextprotocol/go-sdk/mcp"
	"github.com/teambition/rrule-go"
)

const dateFormat = "2006-01-02"

var httpClient = &http.Client{Timeout: 30 * time.Second}

type Calendar struct {
	Path        string `json:"path"`
	Name        string `json:"name"`
	Description string `json:"description,omitempty"`
	ReadOnly    bool   `json:"read_only"`
}

// Event is one event, or one occurrence of a repeating event. Path and ETag
// always name the whole event, so changing an occurrence changes the series.
type Event struct {
	Calendar    string `json:"calendar"`
	Path        string `json:"path"`
	ETag        string `json:"etag"`
	UID         string `json:"uid"`
	Summary     string `json:"summary"`
	Start       string `json:"start"`
	End         string `json:"end"`
	AllDay      bool   `json:"all_day"`
	Location    string `json:"location,omitempty"`
	Description string `json:"description,omitempty"`
	RRule       string `json:"rrule,omitempty"`
}

type ListCalendarsOut struct {
	Calendars []Calendar `json:"calendars"`
}

type ListEventsIn struct {
	Calendar string `json:"calendar,omitempty" jsonschema:"path of a calendar from list_calendars; every calendar when empty"`
	Start    string `json:"start" jsonschema:"start of the range: RFC 3339, local time without offset, or YYYY-MM-DD"`
	End      string `json:"end" jsonschema:"end of the range, exclusive, in the same forms as start"`
}

type ListEventsOut struct {
	Events []Event `json:"events"`
}

type GetEventIn struct {
	Path string `json:"path" jsonschema:"path of the event from list_events"`
}

type GetEventOut struct {
	Event Event `json:"event"`
	// Attendees, alarms and every other property live only here.
	ICal string `json:"ical"`
}

type CreateEventIn struct {
	Calendar    string `json:"calendar" jsonschema:"path of the calendar from list_calendars"`
	Summary     string `json:"summary"`
	Start       string `json:"start" jsonschema:"RFC 3339 or local time without offset; YYYY-MM-DD makes an all-day event"`
	End         string `json:"end" jsonschema:"exclusive end in the same form as start; the day after the last day for all-day events"`
	Location    string `json:"location,omitempty"`
	Description string `json:"description,omitempty"`
	RRule       string `json:"rrule,omitempty" jsonschema:"RFC 5545 recurrence rule without the RRULE: prefix, e.g. FREQ=WEEKLY;BYDAY=MO"`
}

type UpdateEventIn struct {
	Path        string  `json:"path" jsonschema:"path of the event from list_events"`
	ETag        string  `json:"etag" jsonschema:"etag from list_events or get_event; the update fails if the event changed since"`
	Summary     *string `json:"summary,omitempty"`
	Start       *string `json:"start,omitempty" jsonschema:"new start, as in create_event; give end too"`
	End         *string `json:"end,omitempty" jsonschema:"new end, as in create_event; give start too"`
	Location    *string `json:"location,omitempty" jsonschema:"an empty string removes it"`
	Description *string `json:"description,omitempty" jsonschema:"an empty string removes it"`
	RRule       *string `json:"rrule,omitempty" jsonschema:"an empty string stops the event repeating"`
}

type DeleteEventIn struct {
	Path string `json:"path" jsonschema:"path of the event from list_events"`
	ETag string `json:"etag" jsonschema:"etag from list_events or get_event; the delete fails if the event changed since"`
}

type DeleteEventOut struct {
	Deleted string `json:"deleted"`
}

type tools struct {
	zone *time.Location
}

func newServer(zone *time.Location) *mcp.Server {
	t := tools{zone: zone}
	server := mcp.NewServer(&mcp.Implementation{Name: "caldav", Version: "0.1.0"}, nil)

	mcp.AddTool(server, &mcp.Tool{Name: "list_calendars", Description: "Calendars of the account that hold events."},
		func(ctx context.Context, req *mcp.CallToolRequest, _ struct{}) (*mcp.CallToolResult, ListCalendarsOut, error) {
			c, err := client(req)
			if err != nil {
				return nil, ListCalendarsOut{}, err
			}
			cals, err := eventCalendars(ctx, c)
			out := ListCalendarsOut{Calendars: []Calendar{}}
			for _, cal := range cals {
				out.Calendars = append(out.Calendars, Calendar{Path: cal.Path, Name: cal.Name, Description: cal.Description, ReadOnly: cal.ReadOnly})
			}
			return nil, out, err
		})

	mcp.AddTool(server, &mcp.Tool{
		Name:        "list_events",
		Description: "Events in a time range, earliest first. Repeating events appear once per occurrence.",
	}, func(ctx context.Context, req *mcp.CallToolRequest, in ListEventsIn) (*mcp.CallToolResult, ListEventsOut, error) {
		out := ListEventsOut{Events: []Event{}}
		c, err := client(req)
		if err != nil {
			return nil, out, err
		}
		start, _, err := t.parseTime(in.Start)
		if err != nil {
			return nil, out, err
		}
		end, _, err := t.parseTime(in.End)
		if err != nil {
			return nil, out, err
		}
		paths := []string{in.Calendar}
		if in.Calendar == "" {
			cals, err := eventCalendars(ctx, c)
			if err != nil {
				return nil, out, err
			}
			paths = nil
			for _, cal := range cals {
				paths = append(paths, cal.Path)
			}
		}
		query := &caldav.CalendarQuery{
			CompRequest: caldav.CalendarCompRequest{Name: ical.CompCalendar, AllProps: true, AllComps: true},
			CompFilter: caldav.CompFilter{
				Name:  ical.CompCalendar,
				Comps: []caldav.CompFilter{{Name: ical.CompEvent, Start: start.UTC(), End: end.UTC()}},
			},
		}
		for _, p := range paths {
			objects, err := c.QueryCalendar(ctx, p, query)
			if err != nil {
				return nil, out, err
			}
			for _, obj := range objects {
				events, err := t.occurrences(obj, start, end)
				if err != nil {
					return nil, out, fmt.Errorf("%s: %w", obj.Path, err)
				}
				out.Events = append(out.Events, events...)
			}
		}
		slices.SortStableFunc(out.Events, func(a, b Event) int {
			return cmp.Compare(t.sortKey(a.Start), t.sortKey(b.Start))
		})
		return nil, out, nil
	})

	mcp.AddTool(server, &mcp.Tool{Name: "get_event", Description: "One event, with its full iCalendar data."},
		func(ctx context.Context, req *mcp.CallToolRequest, in GetEventIn) (*mcp.CallToolResult, GetEventOut, error) {
			c, err := client(req)
			if err != nil {
				return nil, GetEventOut{}, err
			}
			out, err := t.getEvent(ctx, c, in.Path)
			return nil, out, err
		})

	mcp.AddTool(server, &mcp.Tool{Name: "create_event", Description: "Create an event."},
		func(ctx context.Context, req *mcp.CallToolRequest, in CreateEventIn) (*mcp.CallToolResult, Event, error) {
			c, err := client(req)
			if err != nil {
				return nil, Event{}, err
			}
			ev := ical.NewEvent()
			uid := rand.Text()
			ev.Props.SetText(ical.PropUID, uid)
			if err := t.setTimes(ev, in.Start, in.End); err != nil {
				return nil, Event{}, err
			}
			for name, value := range map[string]string{
				ical.PropSummary:     in.Summary,
				ical.PropLocation:    in.Location,
				ical.PropDescription: in.Description,
			} {
				setText(ev, name, value)
			}
			if err := setRRule(ev, in.RRule); err != nil {
				return nil, Event{}, err
			}
			ev.Props.SetDateTime(ical.PropDateTimeStamp, time.Now().UTC())
			cal := ical.NewCalendar()
			cal.Props.SetText(ical.PropVersion, "2.0")
			cal.Props.SetText(ical.PropProductID, "-//caldav-mcp//EN")
			cal.Children = append(cal.Children, ev.Component)

			p := strings.TrimSuffix(in.Calendar, "/") + "/" + uid + ".ics"
			if _, err := c.PutCalendarObject(ctx, p, cal, &caldav.PutCalendarObjectOptions{IfNoneMatch: "*"}); err != nil {
				return nil, Event{}, err
			}
			out, err := t.getEvent(ctx, c, p)
			return nil, out.Event, err
		})

	mcp.AddTool(server, &mcp.Tool{
		Name:        "update_event",
		Description: "Change an event. Fields left out stay as they are. A repeating event changes as a whole series.",
	}, func(ctx context.Context, req *mcp.CallToolRequest, in UpdateEventIn) (*mcp.CallToolResult, Event, error) {
		c, err := client(req)
		if err != nil {
			return nil, Event{}, err
		}
		obj, err := c.GetCalendarObject(ctx, in.Path)
		if err != nil {
			return nil, Event{}, err
		}
		ev := master(obj.Data)
		if ev == nil {
			return nil, Event{}, fmt.Errorf("%s holds no event", in.Path)
		}
		if (in.Start == nil) != (in.End == nil) {
			return nil, Event{}, errors.New("give start and end together")
		}
		if in.Start != nil {
			if err := t.setTimes(ev, *in.Start, *in.End); err != nil {
				return nil, Event{}, err
			}
		}
		for name, value := range map[string]*string{
			ical.PropSummary:     in.Summary,
			ical.PropLocation:    in.Location,
			ical.PropDescription: in.Description,
		} {
			if value != nil {
				setText(ev, name, *value)
			}
		}
		if in.RRule != nil {
			if err := setRRule(ev, *in.RRule); err != nil {
				return nil, Event{}, err
			}
		}
		ev.Props.SetDateTime(ical.PropDateTimeStamp, time.Now().UTC())
		if _, err := c.PutCalendarObject(ctx, in.Path, obj.Data, &caldav.PutCalendarObjectOptions{IfMatch: quote(in.ETag)}); err != nil {
			return nil, Event{}, err
		}
		out, err := t.getEvent(ctx, c, in.Path)
		return nil, out.Event, err
	})

	mcp.AddTool(server, &mcp.Tool{Name: "delete_event", Description: "Delete an event, with every occurrence of a repeating one."},
		func(ctx context.Context, req *mcp.CallToolRequest, in DeleteEventIn) (*mcp.CallToolResult, DeleteEventOut, error) {
			c, err := client(req)
			if err != nil {
				return nil, DeleteEventOut{}, err
			}
			err = c.RemoveAll(ctx, in.Path, &webdav.RemoveAllOptions{IfMatch: quote(in.ETag)})
			return nil, DeleteEventOut{Deleted: in.Path}, err
		})

	return server
}

// client connects to the account the request's headers name.
func client(req *mcp.CallToolRequest) (*caldav.Client, error) {
	if req.Extra == nil || req.Extra.Header.Get("X-CalDAV-URL") == "" {
		return nil, errors.New("the request has no X-CalDAV-URL header")
	}
	h := req.Extra.Header
	return caldav.NewClient(webdav.HTTPClientWithBasicAuth(httpClient, h.Get("X-CalDAV-Username"), h.Get("X-CalDAV-Password")), h.Get("X-CalDAV-URL"))
}

// eventCalendars lists the account's calendars that can hold events, leaving
// out task lists.
func eventCalendars(ctx context.Context, c *caldav.Client) ([]caldav.Calendar, error) {
	principal, err := c.FindCurrentUserPrincipal(ctx)
	if err != nil {
		return nil, err
	}
	home, err := c.FindCalendarHomeSet(ctx, principal)
	if err != nil {
		return nil, err
	}
	cals, err := c.FindCalendars(ctx, home)
	return slices.DeleteFunc(cals, func(cal caldav.Calendar) bool {
		return len(cal.SupportedComponentSet) > 0 && !slices.Contains(cal.SupportedComponentSet, ical.CompEvent)
	}), err
}

func (t tools) getEvent(ctx context.Context, c *caldav.Client, p string) (GetEventOut, error) {
	obj, err := c.GetCalendarObject(ctx, p)
	if err != nil {
		return GetEventOut{}, err
	}
	ev := master(obj.Data)
	if ev == nil {
		return GetEventOut{}, fmt.Errorf("%s holds no event", p)
	}
	start, end, err := t.times(*ev)
	if err != nil {
		return GetEventOut{}, err
	}
	var data strings.Builder
	if err := ical.NewEncoder(&data).Encode(obj.Data); err != nil {
		return GetEventOut{}, err
	}
	return GetEventOut{Event: t.event(*obj, *ev, start, end), ICal: data.String()}, nil
}

// occurrences returns the event in obj, or each occurrence of a repeating one,
// that overlaps [start, end).
func (t tools) occurrences(obj caldav.CalendarObject, start, end time.Time) ([]Event, error) {
	events := []Event{}
	add := func(ev ical.Event, from, to time.Time) {
		if from.Before(end) && (to.After(start) || from.Equal(start)) {
			events = append(events, t.event(obj, ev, from, to))
		}
	}
	// Occurrences changed on their own, by the time they replace.
	replaced := map[int64]bool{}
	for _, ev := range obj.Data.Events() {
		id := ev.Props.Get(ical.PropRecurrenceID)
		if id == nil {
			continue
		}
		at, err := id.DateTime(t.zone)
		if err != nil {
			return nil, err
		}
		replaced[at.Unix()] = true
		if status, _ := ev.Status(); status == ical.EventCancelled {
			continue
		}
		from, to, err := t.times(ev)
		if err != nil {
			return nil, err
		}
		add(ev, from, to)
	}
	ev := master(obj.Data)
	if ev == nil {
		return events, nil
	}
	from, to, err := t.times(*ev)
	if err != nil {
		return nil, err
	}
	// go-ical reads one date per EXDATE or RDATE line, but RFC 5545 allows a
	// comma-separated list.
	for _, name := range []string{ical.PropExceptionDates, ical.PropRecurrenceDates} {
		var split []ical.Prop
		for _, prop := range ev.Props[name] {
			for value := range strings.SplitSeq(prop.Value, ",") {
				prop.Value = value
				split = append(split, prop)
			}
		}
		ev.Props[name] = split
	}
	set, err := ev.RecurrenceSet(t.zone)
	if err != nil {
		return nil, err
	}
	if set == nil {
		add(*ev, from, to)
		return events, nil
	}
	length := to.Sub(from)
	endOf := func(at time.Time) time.Time { return at.Add(length) }
	after := start.Add(-length)
	// All-day events last whole days, which are not all 24 hours long.
	if isDate(ev.Props.Get(ical.PropDateTimeStart)) {
		days := int(math.Round(length.Hours() / 24))
		endOf = func(at time.Time) time.Time { return at.AddDate(0, 0, days) }
		after = start.In(t.zone).AddDate(0, 0, -days)
	}
	for _, at := range set.Between(after, end, true) {
		if !replaced[at.Unix()] {
			add(*ev, at, endOf(at))
		}
	}
	return events, nil
}

// master is the event itself, not one of its separately changed occurrences.
func master(cal *ical.Calendar) *ical.Event {
	for _, ev := range cal.Events() {
		if ev.Props.Get(ical.PropRecurrenceID) == nil {
			return &ev
		}
	}
	return nil
}

func (t tools) times(ev ical.Event) (time.Time, time.Time, error) {
	start, err := ev.DateTimeStart(t.zone)
	if err != nil {
		return start, start, err
	}
	end, err := ev.DateTimeEnd(t.zone)
	return start, end, err
}

func (t tools) event(obj caldav.CalendarObject, ev ical.Event, start, end time.Time) Event {
	text := func(name string) string {
		value, _ := ev.Props.Text(name)
		return value
	}
	allDay := isDate(ev.Props.Get(ical.PropDateTimeStart))
	format := func(at time.Time) string {
		if allDay {
			return at.Format(dateFormat)
		}
		return at.In(t.zone).Format(time.RFC3339)
	}
	rule := ""
	if prop := ev.Props.Get(ical.PropRecurrenceRule); prop != nil {
		rule = prop.Value
	}
	return Event{
		Calendar:    path.Dir(obj.Path) + "/",
		Path:        obj.Path,
		ETag:        obj.ETag,
		UID:         text(ical.PropUID),
		Summary:     text(ical.PropSummary),
		Start:       format(start),
		End:         format(end),
		AllDay:      allDay,
		Location:    text(ical.PropLocation),
		Description: text(ical.PropDescription),
		RRule:       rule,
	}
}

func isDate(prop *ical.Prop) bool {
	return prop != nil && (prop.ValueType() == ical.ValueDate || (prop.ValueType() == ical.ValueDefault && len(prop.Value) == len("20060102")))
}

// parseTime reads an RFC 3339 time, a local time without offset, or a date,
// reporting whether it was a date.
func (t tools) parseTime(value string) (time.Time, bool, error) {
	if at, err := time.ParseInLocation(dateFormat, value, t.zone); err == nil {
		return at, true, nil
	}
	if at, err := time.Parse(time.RFC3339, value); err == nil {
		return at, false, nil
	}
	if at, err := time.ParseInLocation("2006-01-02T15:04:05", value, t.zone); err == nil {
		return at, false, nil
	}
	return time.Time{}, false, fmt.Errorf("%q is not an RFC 3339 time or a YYYY-MM-DD date", value)
}

// sortKey orders the start of timed and all-day events together.
func (t tools) sortKey(value string) int64 {
	at, _, _ := t.parseTime(value)
	return at.Unix()
}

func (t tools) setTimes(ev *ical.Event, startValue, endValue string) error {
	start, startDate, err := t.parseTime(startValue)
	if err != nil {
		return err
	}
	end, endDate, err := t.parseTime(endValue)
	if err != nil {
		return err
	}
	if startDate != endDate {
		return errors.New("start and end must both be dates or both be times")
	}
	if !end.After(start) {
		return errors.New("end must be after start")
	}
	ev.Props.Del(ical.PropDuration)
	if startDate {
		ev.Props.SetDate(ical.PropDateTimeStart, start)
		ev.Props.SetDate(ical.PropDateTimeEnd, end)
		return nil
	}
	// Written in the server's zone, so repeating events keep their local time
	// across daylight saving changes.
	ev.Props.SetDateTime(ical.PropDateTimeStart, start.In(t.zone))
	ev.Props.SetDateTime(ical.PropDateTimeEnd, end.In(t.zone))
	return nil
}

func setText(ev *ical.Event, name, value string) {
	if value == "" {
		ev.Props.Del(name)
		return
	}
	ev.Props.SetText(name, value)
}

func setRRule(ev *ical.Event, rule string) error {
	if rule == "" {
		ev.Props.Del(ical.PropRecurrenceRule)
		return nil
	}
	if _, err := rrule.StrToROption(rule); err != nil {
		return err
	}
	prop := ical.NewProp(ical.PropRecurrenceRule)
	prop.Value = rule
	ev.Props.Set(prop)
	return nil
}

// quote turns an ETag as listed back into the quoted form servers compare.
func quote(etag string) webdav.ConditionalMatch {
	return webdav.ConditionalMatch(`"` + etag + `"`)
}
