#pragma once
#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#include <atomic>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>

// Asynchronous bounded JSONL for low-rate, already available bridge samples.
// A full queue is observable in the next record; never block a game thread.
// Each file retains its previous 2 MiB generation. No fsync on the sample path.
static inline void RBLiveDiagnosticAppend(NSString *directory, NSString *filename,
                                         NSString *engine, NSString *stage,
                                         NSDictionary *details) {
  if (!directory.length || !filename.length) return;
  static dispatch_queue_t queue;
  static dispatch_semaphore_t slots;
  static std::atomic<unsigned long> lost{0};
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    queue = dispatch_queue_create("rewindbox.native.live-diagnostics",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    slots = dispatch_semaphore_create(64);
  });
  if (dispatch_semaphore_wait(slots, DISPATCH_TIME_NOW) != 0) {
    lost.fetch_add(1, std::memory_order_relaxed);
    return;
  }
  NSDictionary *payload = [details copy] ?: @{};
  engine = engine ?: @"unknown";
  stage = stage ?: @"unknown";
  NSString *path = [[directory stringByAppendingPathComponent:filename] copy];
  NSTimeInterval timestamp = NSDate.date.timeIntervalSince1970;
  dispatch_async(queue, ^{
    @autoreleasepool {
      unsigned long dropped = lost.exchange(0, std::memory_order_relaxed);
      NSMutableDictionary *row = [@{@"timestamp":@(timestamp), @"engine":engine,
          @"stage":stage, @"pid":@(getpid()), @"details":payload, @"dropped_before":@(dropped)} mutableCopy];
      NSData *json = [NSJSONSerialization isValidJSONObject:row]
          ? [NSJSONSerialization dataWithJSONObject:row options:0 error:nil] : nil;
      BOOL ok = NO;
      if (json.length && json.length <= 64 * 1024) {
        NSMutableData *record = [json mutableCopy];
        [record appendBytes:"\n" length:1];
        NSString *parent = path.stringByDeletingLastPathComponent;
        [NSFileManager.defaultManager createDirectoryAtPath:parent
            withIntermediateDirectories:YES attributes:nil error:nil];
        struct stat st;
        const char *target = path.fileSystemRepresentation;
        BOOL canAppend = YES;
        if (stat(target, &st) == 0 && st.st_size + (off_t)record.length > 2 * 1024 * 1024) {
          NSString *previous = [path stringByAppendingString:@".previous"];
          canAppend = rename(target, previous.fileSystemRepresentation) == 0;
        }
        int fd = canAppend ? open(target, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0600) : -1;
        if (fd >= 0) {
          const uint8_t *bytes = (const uint8_t *)record.bytes;
          size_t remaining = record.length;
          while (remaining) {
            ssize_t n = write(fd, bytes, remaining);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) break;
            bytes += n; remaining -= (size_t)n;
          }
          ok = remaining == 0;
          close(fd);
        }
      }
      if (!ok) lost.fetch_add(dropped + 1, std::memory_order_relaxed);
    }
    dispatch_semaphore_signal(slots);
  });
}

static inline NSString *RBLiveDiagnosticDirectory(NSString *console) {
  NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
  return documents.length ? [[documents stringByAppendingPathComponent:@"Diagnostics"]
      stringByAppendingPathComponent:console] : nil;
}
