// Package drain lets the provider wait for asynchronous creates that are still running when it is told to stop.
//
// Upjet starts a create in a goroutine and returns at once, so crossplane-runtime marks the create as succeeded
// before the external resource exists. If the process ends while the goroutine runs, the external resource may exist
// without the managed resource knowing its ID, and the next reconcile creates it a second time. A SIGTERM (pod
// eviction, node drain, cluster upgrade) must therefore wait until these goroutines are done.
package drain

import (
	"context"
	"reflect"
	"sync"
	"time"
	"unsafe"

	"github.com/crossplane/crossplane-runtime/v2/pkg/logging"
	tjcontroller "github.com/crossplane/upjet/v2/pkg/controller"
)

// Running returns how many operations (create, update, delete) are running in the given stores.
//
// OperationTrackerStore offers no way to list its trackers, so this reads its private fields. The unit test fails if
// an Upjet update changes them.
func Running(stores ...*tjcontroller.OperationTrackerStore) int {
	n := 0
	for _, s := range stores {
		n += running(s)
	}
	return n
}

func running(s *tjcontroller.OperationTrackerStore) int {
	v := reflect.ValueOf(s).Elem()
	mu := private(v.FieldByName("mu")).Interface().(*sync.Mutex)
	mu.Lock()
	defer mu.Unlock()
	n := 0
	it := private(v.FieldByName("store")).MapRange()
	for it.Next() {
		if t, ok := it.Value().Interface().(*tjcontroller.AsyncTracker); ok && t.LastOperation.IsRunning() {
			n++
		}
	}
	return n
}

func private(f reflect.Value) reflect.Value {
	return reflect.NewAt(f.Type(), unsafe.Pointer(f.UnsafeAddr())).Elem()
}

// Wait returns once no operation has been running for two polls in a row, or after timeout, or when ctx ends.
// It reports whether everything finished.
func Wait(ctx context.Context, log logging.Logger, timeout, poll time.Duration, stores ...*tjcontroller.OperationTrackerStore) bool {
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	idle := 0
	for {
		n := Running(stores...)
		if n == 0 {
			if idle++; idle >= 2 {
				return true
			}
		} else {
			idle = 0
			log.Info("Waiting for running operations before the exit", "running", n)
		}
		select {
		case <-ctx.Done():
			if n = Running(stores...); n > 0 {
				log.Info("Drain timeout, operations still running; resources may be created twice after the restart", "running", n)
			}
			return n == 0
		case <-time.After(poll):
		}
	}
}
