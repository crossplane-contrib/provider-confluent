package drain

import (
	"context"
	"reflect"
	"testing"
	"time"

	"github.com/crossplane/crossplane-runtime/v2/pkg/logging"
	tjcontroller "github.com/crossplane/upjet/v2/pkg/controller"
	"k8s.io/apimachinery/pkg/types"
)

func trackerOf(s *tjcontroller.OperationTrackerStore, uid types.UID) *tjcontroller.AsyncTracker {
	// the real Tracker() needs a Terraformed object; the same private map is filled here the way Tracker() does
	t := tjcontroller.NewAsyncTracker()
	private(reflectField(s, "store")).SetMapIndex(reflectValue(uid), reflectValue(t))
	return t
}

func TestRunningAndWait(t *testing.T) {
	s := tjcontroller.NewOperationStore(logging.NewNopLogger())
	if Running(s) != 0 {
		t.Fatal("empty store must report 0")
	}
	tr := trackerOf(s, "a")
	if Running(s) != 0 {
		t.Fatal("tracker without an operation must report 0")
	}
	if !tr.LastOperation.MarkStart("create") {
		t.Fatal("MarkStart")
	}
	if got := Running(s); got != 1 {
		t.Fatalf("Running() = %d, want 1 (did an Upjet update change OperationTrackerStore?)", got)
	}
	go func() { time.Sleep(300 * time.Millisecond); tr.LastOperation.MarkEnd() }()
	start := time.Now()
	if !Wait(context.Background(), logging.NewNopLogger(), 5*time.Second, 50*time.Millisecond, s) {
		t.Fatal("Wait must report that everything finished")
	}
	if time.Since(start) < 250*time.Millisecond {
		t.Fatal("Wait returned before the operation ended")
	}
	tr.LastOperation.MarkStart("create")
	if Wait(context.Background(), logging.NewNopLogger(), 200*time.Millisecond, 50*time.Millisecond, s) {
		t.Fatal("Wait must report a timeout while an operation runs")
	}
}

func reflectField(s *tjcontroller.OperationTrackerStore, name string) reflect.Value {
	return reflect.ValueOf(s).Elem().FieldByName(name)
}

func reflectValue(v any) reflect.Value { return reflect.ValueOf(v) }
