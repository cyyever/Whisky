#import <Foundation/Foundation.h>
#include <sys/event.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdatomic.h>
#include <sched.h>

/* Test the real OnMainThread function. Only its Cocoa request dispatcher and
 * event-queue shell are substituted; the pipe/kqueue wakeup is real. This is
 * a native unit test, not a Wine/game integration test. */
typedef unsigned long macdrv_event_mask;
enum { QUERY_EVENT };
static macdrv_event_mask event_mask_for_type(int type) { return 1ul << type; }
static NSString *const WineEventQueueThreadDictionaryKey = @"WineEventQueueThreadDictionaryKey";
@interface MacDrvEvent : NSObject { @public void *event; }
@end
@implementation MacDrvEvent
@end
@interface WineEventQueue : NSObject
{
@public
    int kq, fds[2];
    void (*event_handler)(void *);
    NSLock *query_lock;
    MacDrvEvent *pending;
}
- (void)signalEventAvailable;
- (MacDrvEvent *)getEventMatchingMask:(macdrv_event_mask)mask;
- (void)postQuery:(void *)query;
@end
@implementation WineEventQueue
- (id)init
{
    self = [super init];
    if (self) {
        assert(pipe(fds) == 0);
        assert(fcntl(fds[0], F_SETFL, O_NONBLOCK) == 0);
        assert(fcntl(fds[1], F_SETFL, O_NONBLOCK) == 0);
        query_lock = [[NSLock alloc] init];
        kq = kqueue();
        assert(kq >= 0);
        struct kevent ev;
        EV_SET(&ev, fds[0], EVFILT_READ, EV_ADD | EV_ENABLE, 0, 0, NULL);
        assert(kevent(kq, &ev, 1, NULL, 0, NULL) == 0);
    }
    return self;
}
- (void)signalEventAvailable
{
    assert(write(fds[1], "x", 1) == 1);
}
- (MacDrvEvent *)getEventMatchingMask:(macdrv_event_mask)mask
{
    char buf[64];
    while (read(fds[0], buf, sizeof(buf)) > 0) {}
    [query_lock lock];
    MacDrvEvent *result = [pending autorelease];
    pending = nil;
    [query_lock unlock];
    sched_yield();
    return result;
}
- (void)postQuery:(void *)query
{
    MacDrvEvent *request = [[MacDrvEvent alloc] init];
    request->event = query;
    [query_lock lock];
    assert(!pending);
    pending = request;
    [query_lock unlock];
    [self signalEventAvailable];
}
- (void)dealloc
{
    close(kq);
    close(fds[0]);
    close(fds[1]);
    [query_lock release];
    [pending release];
    [super dealloc];
}
@end
static void OnMainThreadAsync(dispatch_block_t block)
{
    dispatch_async(dispatch_get_main_queue(), block);
}
#include "on-main-thread.inc"

struct query { dispatch_semaphore_t done; int answer; };
static void answer_query(void *ptr)
{
    struct query *query = ptr;
    query->answer = 42;
    dispatch_semaphore_signal(query->done);
}

static void run(void)
{
    @autoreleasepool {
        NSMutableDictionary *dict = [[NSThread currentThread] threadDictionary];
        WineEventQueue *queue = [[WineEventQueue alloc] init];
        queue->event_handler = answer_query;
        dict[WineEventQueueThreadDictionaryKey] = queue;
        [queue release];
        for (int i = 0; i < 1000; ++i) {
            __block int result = 0;
            OnMainThread(^{ result = 42; });
            assert(result == 42);
        }
        struct query query = { dispatch_semaphore_create(0), 0 };
        struct query *query_ptr = &query;
        // Cocoa must be able to query the waiting GUI thread before completing
        // its block. Replacing the pump with an unconditional wait deadlocks.
        OnMainThread(^{
            [queue postQuery:query_ptr];
            dispatch_semaphore_wait(query_ptr->done, DISPATCH_TIME_FOREVER);
            assert(query_ptr->answer == 42);
        });
        assert(query.answer == 42);
        dispatch_release(query.done);
        [dict removeObjectForKey:WineEventQueueThreadDictionaryKey];
        for (int i = 0; i < 100; ++i) {
            __block int result = 0;
            OnMainThread(^{ result = 42; });
            assert(result == 42);
        }
        puts("PASS: OnMainThread result publication, query pumping, and semaphore path");
        exit(0);
    }
}
int main(void)
{
    alarm(60);
    [NSThread detachNewThreadWithBlock:^{ run(); }];
    dispatch_main();
}
