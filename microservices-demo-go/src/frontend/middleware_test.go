package main

import (
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/sirupsen/logrus"
	"github.com/sirupsen/logrus/hooks/test"
	"go.opentelemetry.io/otel/trace"
)

func newLogHandlerForTest() (*logHandler, *test.Hook) {
	logger, hook := test.NewNullLogger()
	logger.Level = logrus.DebugLevel
	return &logHandler{log: logger, next: http.HandlerFunc(func(http.ResponseWriter, *http.Request) {})}, hook
}

func TestLogHandlerAddsTraceAndSpanIDs(t *testing.T) {
	h, hook := newLogHandlerForTest()
	sc := trace.NewSpanContext(trace.SpanContextConfig{
		TraceID:    trace.TraceID{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16},
		SpanID:     trace.SpanID{1, 2, 3, 4, 5, 6, 7, 8},
		TraceFlags: trace.FlagsSampled,
	})
	req := httptest.NewRequest(http.MethodGet, "/product/OLJCESPC7Z", nil)
	req = req.WithContext(trace.ContextWithSpanContext(req.Context(), sc))

	h.ServeHTTP(httptest.NewRecorder(), req)

	entry := hook.LastEntry()
	if entry == nil {
		t.Fatal("no log entry recorded")
	}
	if got := entry.Data["trace_id"]; got != "0102030405060708090a0b0c0d0e0f10" {
		t.Errorf("trace_id = %v, want 0102030405060708090a0b0c0d0e0f10", got)
	}
	if got := entry.Data["span_id"]; got != "0102030405060708" {
		t.Errorf("span_id = %v, want 0102030405060708", got)
	}
}

func TestLogHandlerOmitsTraceFieldsWithoutSpan(t *testing.T) {
	h, hook := newLogHandlerForTest()

	h.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, "/", nil))

	entry := hook.LastEntry()
	if entry == nil {
		t.Fatal("no log entry recorded")
	}
	if v, ok := entry.Data["trace_id"]; ok {
		t.Errorf("trace_id present without a span context: %v", v)
	}
}
