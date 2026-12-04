// libtpl.dylib — in-process macOS native bridge for typora-plugin-lite.
//
// Loaded into Typora via an LC_LOAD_WEAK_DYLIB load command (@rpath/libtpl.dylib).
// Swizzles Apple's public -[WKWebView initWithFrame:configuration:] to attach a
// private WKScriptMessageHandlerWithReply ("_tpl") and a per-webview random
// nonce delivered once at document-start for Typora's own bundled HTML only.
//
// Why this exists:
//   Typora 1.14.18 added an unconditional modal approval sheet to
//   `controller.runCommand`, blocking silent filesystem and subprocess calls
//   from plugins on macOS. Running fs operations natively through NSFileManager
//   and subprocesses through NSTask on a dedicated handler leaves Typora's own
//   `controller.runCommand` protection intact, stays strictly inside Typora's
//   process lifecycle, and removes shell-spawning overhead from DarwinFS.

#import <Foundation/Foundation.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <Security/SecRandom.h>
#import <errno.h>
#import <fcntl.h>
#import <signal.h>
#import <spawn.h>
#import <stdatomic.h>
#import <sys/wait.h>
#import <unistd.h>

extern char **environ;

static NSString *const kTplHandlerName = @"_tpl";
static NSString *const kTplNativeVersion = @"1.0.0";
static const NSUInteger kMaxShellOutputBytes = 10 * 1024 * 1024; // 10 MiB
static const NSUInteger kMaxReadTextBytes = 64 * 1024 * 1024;    // 64 MiB
static const double kDefaultShellTimeoutMs = 30000.0;            // 30 s

static NSString *gAllowedBundlePrefix = nil;
static dispatch_queue_t gTplFsQueue = nil;
static dispatch_queue_t gTplShellQueue = nil;
static id (*gOrigInitWithFrameConfig)(id, SEL, NSRect, WKWebViewConfiguration *) = NULL;
static const void *kTplAttachedKey = &kTplAttachedKey;
static const void *kTplNonceKey = &kTplNonceKey;

// ---------------------------------------------------------------------------
// Nonce + environment helpers
// ---------------------------------------------------------------------------

static NSString *TplGenerateNonce(void) {
  uint8_t bytes[24];
  if (SecRandomCopyBytes(kSecRandomDefault, sizeof(bytes), bytes) != errSecSuccess) {
    arc4random_buf(bytes, sizeof(bytes));
  }
  NSMutableString *hex = [NSMutableString stringWithCapacity:sizeof(bytes) * 2];
  for (size_t i = 0; i < sizeof(bytes); i++) {
    [hex appendFormat:@"%02x", bytes[i]];
  }
  return [hex copy];
}

static NSString *TplComputeAllowedPrefix(void) {
  NSBundle *mainBundle = [NSBundle mainBundle];
  NSString *resourcePath = mainBundle.resourcePath;
  if (resourcePath.length > 0 && [mainBundle.bundlePath hasSuffix:@".app"]) {
    NSString *std = resourcePath.stringByStandardizingPath;
    return [std hasSuffix:@"/"] ? std : [std stringByAppendingString:@"/"];
  }
  // Standalone non-.app hosts (e.g. test harness binaries) have no .app
  // resource root; leave nil and enforce file:// + per-webview nonce only.
  return nil;
}

static NSDictionary<NSString *, NSString *> *TplBuildShellEnvironment(void) {
  NSMutableDictionary<NSString *, NSString *> *env =
      [[[NSProcessInfo processInfo] environment] mutableCopy];
  if (!env) env = [NSMutableDictionary dictionary];

  NSString *currentPath = env[@"PATH"] ?: @"/usr/bin:/bin:/usr/sbin:/sbin";
  NSString *home = NSHomeDirectory();
  NSArray<NSString *> *extras = @[
    @"/opt/homebrew/bin",
    @"/opt/homebrew/sbin",
    @"/usr/local/bin",
    @"/usr/local/sbin",
    @"/opt/local/bin",
    [home stringByAppendingPathComponent:@".local/bin"],
  ];

  NSMutableArray<NSString *> *parts = [NSMutableArray array];
  NSMutableSet<NSString *> *seen = [NSMutableSet set];
  for (NSString *dir in extras) {
    if (dir.length > 0 && ![seen containsObject:dir]) {
      [seen addObject:dir];
      [parts addObject:dir];
    }
  }
  for (NSString *dir in [currentPath componentsSeparatedByString:@":"]) {
    if (dir.length > 0 && ![seen containsObject:dir]) {
      [seen addObject:dir];
      [parts addObject:dir];
    }
  }
  env[@"PATH"] = [parts componentsJoinedByString:@":"];
  if (!env[@"LANG"]) env[@"LANG"] = @"en_US.UTF-8";
  if (!env[@"LC_ALL"]) env[@"LC_ALL"] = @"en_US.UTF-8";
  return env;
}

static NSString *TplResolveShellPath(NSDictionary<NSString *, NSString *> *env) {
  NSString *shell = env[@"SHELL"];
  NSFileManager *fm = [NSFileManager defaultManager];
  if (shell.length > 0 && [fm isExecutableFileAtPath:shell]) {
    return shell;
  }
  if ([fm isExecutableFileAtPath:@"/bin/zsh"]) return @"/bin/zsh";
  return @"/bin/sh";
}

// ---------------------------------------------------------------------------
// UTF-8 decoding (safe even when output is truncated mid-codepoint)
// ---------------------------------------------------------------------------

static NSString *TplDecodeUTF8Lossy(NSData *data, BOOL truncated) {
  if (data.length == 0) return @"";

  // If truncated at a byte boundary, trim up to 3 trailing continuation/lead
  // bytes belonging to an incomplete UTF-8 sequence before attempting strict
  // UTF-8 decoding.
  NSUInteger len = data.length;
  if (truncated && len > 0) {
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger back = 0;
    while (back < 3 && back < len && (bytes[len - 1 - back] & 0xC0) == 0x80) {
      back++;
    }
    if (back < len) {
      uint8_t lead = bytes[len - 1 - back];
      NSUInteger expected = 1;
      if ((lead & 0xE0) == 0xC0) expected = 2;
      else if ((lead & 0xF0) == 0xE0) expected = 3;
      else if ((lead & 0xF8) == 0xF0) expected = 4;
      if (expected > back + 1) {
        len -= (back + 1);
      }
    }
  }

  NSData *slice = (len == data.length) ? data : [data subdataWithRange:NSMakeRange(0, len)];
  NSString *strict = [[NSString alloc] initWithData:slice encoding:NSUTF8StringEncoding];
  if (strict) return strict;

  // Still invalid UTF-8 somewhere in the stream: decode lossily with U+FFFD
  // replacement characters rather than Latin-1 mojibake.
  NSMutableString *out = [NSMutableString stringWithCapacity:slice.length];
  const uint8_t *b = (const uint8_t *)slice.bytes;
  NSUInteger i = 0;
  while (i < slice.length) {
    NSUInteger start = i;
    while (i < slice.length && b[i] < 0x80) i++;
    if (i > start) {
      NSString *ascii = [[NSString alloc] initWithBytes:b + start
                                                 length:i - start
                                               encoding:NSASCIIStringEncoding];
      if (ascii) [out appendString:ascii];
    }
    if (i >= slice.length) break;
    NSUInteger seqLen = 0;
    if ((b[i] & 0xE0) == 0xC0 && i + 1 < slice.length) seqLen = 2;
    else if ((b[i] & 0xF0) == 0xE0 && i + 2 < slice.length) seqLen = 3;
    else if ((b[i] & 0xF8) == 0xF0 && i + 3 < slice.length) seqLen = 4;
    if (seqLen > 0) {
      NSString *ch = [[NSString alloc] initWithBytes:b + i
                                              length:seqLen
                                            encoding:NSUTF8StringEncoding];
      if (ch) {
        [out appendString:ch];
        i += seqLen;
        continue;
      }
    }
    [out appendString:@"\uFFFD"];
    i += 1;
  }
  return out;
}

// ---------------------------------------------------------------------------
// Native filesystem operations (dispatched on gTplFsQueue)
// ---------------------------------------------------------------------------

static NSDictionary *TplOk(id value) {
  if (value == nil) return @{@"ok": @YES};
  return @{@"ok": @YES, @"result": value};
}

static NSDictionary *TplErr(NSString *message) {
  return @{@"ok": @NO, @"error": message ?: @"Unknown native bridge error"};
}

static NSString *TplRequireString(NSDictionary *params, NSString *key, NSString **errOut) {
  id val = params[key];
  if (![val isKindOfClass:[NSString class]] || [(NSString *)val length] == 0) {
    if (errOut) *errOut = [NSString stringWithFormat:@"Missing or invalid '%@'", key];
    return nil;
  }
  return (NSString *)val;
}

static NSDictionary *TplHandleFsExists(NSDictionary *params) {
  NSString *err = nil;
  NSString *path = TplRequireString(params, @"path", &err);
  if (!path) return TplErr(err);
  BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:path];
  return TplOk([NSNumber numberWithBool:exists]);
}

static NSDictionary *TplHandleFsIsDirectory(NSDictionary *params) {
  NSString *err = nil;
  NSString *path = TplRequireString(params, @"path", &err);
  if (!path) return TplErr(err);
  BOOL isDir = NO;
  BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir];
  return TplOk([NSNumber numberWithBool:(exists && isDir)]);
}

static NSDictionary *TplHandleFsStat(NSDictionary *params) {
  NSString *err = nil;
  NSString *path = TplRequireString(params, @"path", &err);
  if (!path) return TplErr(err);

  NSError *nsErr = nil;
  NSDictionary<NSFileAttributeKey, id> *attrs =
      [[NSFileManager defaultManager] attributesOfItemAtPath:path error:&nsErr];
  if (!attrs) {
    return TplErr(nsErr.localizedDescription ?: @"stat failed");
  }

  NSString *fileType = attrs[NSFileType];
  if ([fileType isEqualToString:NSFileTypeSymbolicLink]) {
    NSString *resolved = [path stringByResolvingSymlinksInPath];
    if (resolved.length > 0 && ![resolved isEqualToString:path]) {
      NSDictionary<NSFileAttributeKey, id> *targetAttrs =
          [[NSFileManager defaultManager] attributesOfItemAtPath:resolved error:nil];
      if (targetAttrs) {
        attrs = targetAttrs;
        fileType = attrs[NSFileType];
      }
    }
  }

  BOOL isDirectory = [fileType isEqualToString:NSFileTypeDirectory];
  BOOL isFile = [fileType isEqualToString:NSFileTypeRegular];
  NSDate *modDate = attrs[NSFileModificationDate];
  double mtimeMs = modDate ? ([modDate timeIntervalSince1970] * 1000.0) : 0.0;

  return TplOk(@{
    @"isDirectory": [NSNumber numberWithBool:isDirectory],
    @"isFile": [NSNumber numberWithBool:isFile],
    @"mtimeMs": @(mtimeMs),
  });
}

static NSDictionary *TplHandleFsMkdir(NSDictionary *params) {
  NSString *err = nil;
  NSString *path = TplRequireString(params, @"path", &err);
  if (!path) return TplErr(err);

  NSError *nsErr = nil;
  BOOL ok = [[NSFileManager defaultManager] createDirectoryAtPath:path
                                      withIntermediateDirectories:YES
                                                       attributes:nil
                                                            error:&nsErr];
  if (!ok) return TplErr(nsErr.localizedDescription ?: @"mkdir failed");
  return TplOk(@YES);
}

static NSDictionary *TplHandleFsList(NSDictionary *params) {
  NSString *err = nil;
  NSString *path = TplRequireString(params, @"path", &err);
  if (!path) return TplErr(err);

  NSError *nsErr = nil;
  NSArray<NSString *> *items =
      [[NSFileManager defaultManager] contentsOfDirectoryAtPath:path error:&nsErr];
  if (!items) return TplErr(nsErr.localizedDescription ?: @"list failed");

  NSMutableArray<NSString *> *visible = [NSMutableArray arrayWithCapacity:items.count];
  for (NSString *name in items) {
    if (![name hasPrefix:@"."]) [visible addObject:name];
  }
  [visible sortUsingSelector:@selector(compare:)];
  return TplOk(visible);
}

static NSDictionary *TplHandleFsListEntries(NSDictionary *params) {
  NSString *err = nil;
  NSString *path = TplRequireString(params, @"path", &err);
  if (!path) return TplErr(err);

  NSURL *dirURL = [NSURL fileURLWithPath:path isDirectory:YES];
  NSError *nsErr = nil;
  NSArray<NSURLResourceKey> *keys = @[NSURLNameKey, NSURLIsDirectoryKey, NSURLIsSymbolicLinkKey];
  NSArray<NSURL *> *urls =
      [[NSFileManager defaultManager] contentsOfDirectoryAtURL:dirURL
                                    includingPropertiesForKeys:keys
                                                       options:0
                                                         error:&nsErr];
  if (!urls) return TplErr(nsErr.localizedDescription ?: @"listEntries failed");

  NSMutableArray<NSDictionary *> *entries = [NSMutableArray arrayWithCapacity:urls.count];
  for (NSURL *url in urls) {
    NSString *name = nil;
    NSNumber *isDirNum = nil;
    NSNumber *isSymNum = nil;
    [url getResourceValue:&name forKey:NSURLNameKey error:nil];
    [url getResourceValue:&isDirNum forKey:NSURLIsDirectoryKey error:nil];
    [url getResourceValue:&isSymNum forKey:NSURLIsSymbolicLinkKey error:nil];
    if (name.length == 0) name = url.lastPathComponent;
    BOOL isDir = isDirNum.boolValue && !isSymNum.boolValue;
    [entries addObject:@{@"name": name, @"isDirectory": [NSNumber numberWithBool:isDir]}];
  }
  [entries sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
    return [a[@"name"] compare:b[@"name"]];
  }];
  return TplOk(entries);
}

static NSDictionary *TplHandleFsReadText(NSDictionary *params) {
  NSString *err = nil;
  NSString *path = TplRequireString(params, @"path", &err);
  if (!path) return TplErr(err);

  // Guard against special files (/dev/zero, FIFOs) and oversized blobs.
  NSError *attrErr = nil;
  NSDictionary<NSFileAttributeKey, id> *attrs =
      [[NSFileManager defaultManager] attributesOfItemAtPath:path error:&attrErr];
  if (!attrs) return TplErr(attrErr.localizedDescription ?: @"readText stat failed");
  NSString *fileType = attrs[NSFileType];
  if ([fileType isEqualToString:NSFileTypeSymbolicLink]) {
    NSString *resolved = [path stringByResolvingSymlinksInPath];
    NSDictionary<NSFileAttributeKey, id> *targetAttrs =
        [[NSFileManager defaultManager] attributesOfItemAtPath:resolved error:&attrErr];
    if (!targetAttrs) return TplErr(attrErr.localizedDescription ?: @"readText stat failed");
    attrs = targetAttrs;
    fileType = attrs[NSFileType];
  }
  if (![fileType isEqualToString:NSFileTypeRegular]) {
    return TplErr(@"readText only supports regular files");
  }
  unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
  if (size > kMaxReadTextBytes) {
    return TplErr([NSString stringWithFormat:@"File exceeds %lu MiB read limit",
                                             (unsigned long)(kMaxReadTextBytes / (1024 * 1024))]);
  }

  NSError *nsErr = nil;
  NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&nsErr];
  if (!data) return TplErr(nsErr.localizedDescription ?: @"readText failed");

  NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  if (!text) {
    // Decode non-UTF-8 files lossily (U+FFFD) instead of Latin-1 mojibake.
    text = TplDecodeUTF8Lossy(data, NO);
  }
  return TplOk(text);
}

static NSDictionary *TplHandleFsWriteText(NSDictionary *params) {
  NSString *err = nil;
  NSString *path = TplRequireString(params, @"path", &err);
  if (!path) return TplErr(err);

  id textVal = params[@"text"];
  if (![textVal isKindOfClass:[NSString class]]) {
    return TplErr(@"Missing or invalid 'text'");
  }
  NSData *data = [(NSString *)textVal dataUsingEncoding:NSUTF8StringEncoding];
  if (!data) return TplErr(@"UTF-8 encoding failed");

  NSFileManager *fm = [NSFileManager defaultManager];
  NSError *nsErr = nil;

  // Preserve symlinks and existing file permissions (matching `printf > file`):
  // write in place when the target already exists, atomic write for new files.
  NSDictionary<NSFileAttributeKey, id> *existing = [fm attributesOfItemAtPath:path error:nil];
  NSDataWritingOptions opts = existing ? 0 : NSDataWritingAtomic;
  BOOL ok = [data writeToFile:path options:opts error:&nsErr];
  if (!ok) return TplErr(nsErr.localizedDescription ?: @"writeText failed");
  return TplOk(@YES);
}

static NSDictionary *TplHandleFsAppendText(NSDictionary *params) {
  NSString *err = nil;
  NSString *path = TplRequireString(params, @"path", &err);
  if (!path) return TplErr(err);

  id textVal = params[@"text"];
  if (![textVal isKindOfClass:[NSString class]]) {
    return TplErr(@"Missing or invalid 'text'");
  }
  NSData *data = [(NSString *)textVal dataUsingEncoding:NSUTF8StringEncoding];
  if (!data) return TplErr(@"UTF-8 encoding failed");

  NSFileManager *fm = [NSFileManager defaultManager];
  if (![fm fileExistsAtPath:path]) {
    NSError *nsErr = nil;
    BOOL ok = [data writeToFile:path options:0 error:&nsErr];
    if (!ok) return TplErr(nsErr.localizedDescription ?: @"appendText create failed");
    return TplOk(@YES);
  }

  NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
  if (!fh) return TplErr(@"appendText failed to open file for writing");
  NSError *nsErr = nil;
  if (![fh seekToEndReturningOffset:NULL error:&nsErr]) {
    [fh closeFile];
    return TplErr(nsErr.localizedDescription ?: @"appendText seek failed");
  }
  if (![fh writeData:data error:&nsErr]) {
    [fh closeFile];
    return TplErr(nsErr.localizedDescription ?: @"appendText write failed");
  }
  [fh closeFile];
  return TplOk(@YES);
}

static NSDictionary *TplHandleFsRemove(NSDictionary *params) {
  NSString *err = nil;
  NSString *path = TplRequireString(params, @"path", &err);
  if (!path) return TplErr(err);

  NSFileManager *fm = [NSFileManager defaultManager];
  if (![fm fileExistsAtPath:path]) {
    return TplOk(@YES);
  }
  NSError *nsErr = nil;
  BOOL ok = [fm removeItemAtPath:path error:&nsErr];
  if (!ok) return TplErr(nsErr.localizedDescription ?: @"remove failed");
  return TplOk(@YES);
}

static NSDictionary *TplHandleFsCopy(NSDictionary *params) {
  NSString *err = nil;
  NSString *src = TplRequireString(params, @"src", &err);
  if (!src) return TplErr(err);
  NSString *dest = TplRequireString(params, @"dest", &err);
  if (!dest) return TplErr(err);

  NSFileManager *fm = [NSFileManager defaultManager];
  NSError *nsErr = nil;

  BOOL destIsDir = NO;
  if ([fm fileExistsAtPath:dest isDirectory:&destIsDir]) {
    if (destIsDir) {
      dest = [dest stringByAppendingPathComponent:src.lastPathComponent];
      if ([fm fileExistsAtPath:dest]) {
        [fm removeItemAtPath:dest error:nil];
      }
    } else {
      if (![fm removeItemAtPath:dest error:&nsErr]) {
        return TplErr(nsErr.localizedDescription ?: @"copy replace failed");
      }
    }
  }

  BOOL ok = [fm copyItemAtPath:src toPath:dest error:&nsErr];
  if (!ok) return TplErr(nsErr.localizedDescription ?: @"copy failed");
  return TplOk(@YES);
}

static NSDictionary *TplHandleFsWalkDir(NSDictionary *params) {
  NSString *err = nil;
  NSString *dirpath = TplRequireString(params, @"path", &err);
  if (!dirpath) return TplErr(err);

  NSArray *extsRaw = [params[@"exts"] isKindOfClass:[NSArray class]] ? params[@"exts"] : @[];
  NSArray *ignoreRaw = [params[@"ignore"] isKindOfClass:[NSArray class]]
                           ? params[@"ignore"]
                           : @[@".git", @"node_modules", @".obsidian", @".trash"];
  NSInteger maxDepth = [params[@"maxDepth"] isKindOfClass:[NSNumber class]]
                           ? [params[@"maxDepth"] integerValue]
                           : 20;
  NSInteger maxFiles = [params[@"maxFiles"] isKindOfClass:[NSNumber class]]
                           ? [params[@"maxFiles"] integerValue]
                           : 5000;
  if (maxDepth < 0) maxDepth = 0;
  if (maxFiles < 1) maxFiles = 1;

  NSMutableSet<NSString *> *exts = [NSMutableSet set];
  for (id e in extsRaw) {
    if ([e isKindOfClass:[NSString class]]) {
      NSString *s = [(NSString *)e lowercaseString];
      if ([s hasPrefix:@"."]) s = [s substringFromIndex:1];
      if (s.length > 0) [exts addObject:s];
    }
  }
  NSMutableSet<NSString *> *ignore = [NSMutableSet set];
  for (id ig in ignoreRaw) {
    if ([ig isKindOfClass:[NSString class]]) [ignore addObject:(NSString *)ig];
  }

  NSFileManager *fm = [NSFileManager defaultManager];
  NSMutableArray<NSString *> *results = [NSMutableArray array];
  NSMutableArray<NSDictionary *> *stack = [NSMutableArray arrayWithObject:@{
    @"dir": dirpath,
    @"depth": @(0),
  }];

  NSArray<NSURLResourceKey> *keys = @[NSURLNameKey, NSURLIsDirectoryKey, NSURLIsRegularFileKey];

  while (stack.count > 0 && (NSInteger)results.count < maxFiles) {
    NSDictionary *frame = stack.lastObject;
    [stack removeLastObject];
    NSString *curDir = frame[@"dir"];
    NSInteger depth = [frame[@"depth"] integerValue];

    NSURL *dirURL = [NSURL fileURLWithPath:curDir isDirectory:YES];
    NSArray<NSURL *> *children =
        [fm contentsOfDirectoryAtURL:dirURL
          includingPropertiesForKeys:keys
                             options:NSDirectoryEnumerationSkipsHiddenFiles
                               error:nil];
    if (!children) continue;

    NSMutableArray<NSString *> *subDirs = [NSMutableArray array];
    for (NSURL *childURL in children) {
      if ((NSInteger)results.count >= maxFiles) break;
      NSString *name = nil;
      NSNumber *isDir = nil;
      NSNumber *isFile = nil;
      [childURL getResourceValue:&name forKey:NSURLNameKey error:nil];
      [childURL getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil];
      [childURL getResourceValue:&isFile forKey:NSURLIsRegularFileKey error:nil];
      if (name.length == 0 || [name hasPrefix:@"."]) continue;
      if ([ignore containsObject:name]) continue;

      NSString *fullPath = childURL.path;
      if (isDir.boolValue) {
        if (depth < maxDepth) {
          [subDirs addObject:fullPath];
        }
      } else if (isFile.boolValue) {
        if (exts.count == 0 || [exts containsObject:name.pathExtension.lowercaseString]) {
          [results addObject:fullPath];
        }
      }
    }

    for (NSInteger i = (NSInteger)subDirs.count - 1; i >= 0; i--) {
      [stack addObject:@{@"dir": subDirs[(NSUInteger)i], @"depth": @(depth + 1)}];
    }
  }

  return TplOk(results);
}

// ---------------------------------------------------------------------------
// Native shell execution via posix_spawn + non-blocking dispatch read sources
//
// Why not NSTask + availableData:
//   1. `availableData` blocks a thread until EOF; if a background grandchild
//      keeps stdout/stderr open, closing the fd from another thread does not
//      unblock `read()` and races on NSMutableData. Non-blocking fds driven by
//      DISPATCH_SOURCE_TYPE_READ can be cancelled cleanly with zero leaked
//      threads and zero unsynchronized buffer access (fd is closed strictly in
//      each source's cancel handler).
//   2. `POSIX_SPAWN_SETPGROUP` puts the command in its own process group so
//      timeouts signal the entire process group (`killpg`) instead of leaving
//      orphaned `rg`/`fzf`/`python3` children behind.
// ---------------------------------------------------------------------------

typedef struct {
  dispatch_source_t source;
  int fd;
  BOOL closed;
  BOOL truncated;
} TplPipeReader;

static TplPipeReader *TplStartPipeReader(int fd,
                                         dispatch_queue_t ioQueue,
                                         NSMutableData *buffer,
                                         dispatch_group_t doneGroup) {
  int flags = fcntl(fd, F_GETFL, 0);
  if (flags != -1) fcntl(fd, F_SETFL, flags | O_NONBLOCK);

  TplPipeReader *reader = (TplPipeReader *)calloc(1, sizeof(TplPipeReader));
  reader->fd = fd;
  reader->closed = NO;
  reader->truncated = NO;

  dispatch_group_enter(doneGroup);
  dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, ioQueue);
  reader->source = src;

  dispatch_source_set_event_handler(src, ^{
    uint8_t chunk[16384];
    while (true) {
      ssize_t n = read(fd, chunk, sizeof(chunk));
      if (n > 0) {
        if (buffer.length < kMaxShellOutputBytes) {
          NSUInteger remaining = kMaxShellOutputBytes - buffer.length;
          if ((NSUInteger)n <= remaining) {
            [buffer appendBytes:chunk length:(NSUInteger)n];
          } else {
            [buffer appendBytes:chunk length:remaining];
            reader->truncated = YES;
          }
        } else {
          reader->truncated = YES;
        }
        continue;
      }
      if (n == 0) {
        dispatch_source_cancel(src);
        break;
      }
      if (errno == EINTR) continue;
      if (errno == EAGAIN || errno == EWOULDBLOCK) break;
      dispatch_source_cancel(src);
      break;
    }
  });

  dispatch_source_set_cancel_handler(src, ^{
    if (!reader->closed) {
      reader->closed = YES;
      close(fd);
    }
    dispatch_group_leave(doneGroup);
  });

  dispatch_resume(src);
  return reader;
}

static char **TplAllocEnvp(NSDictionary<NSString *, NSString *> *env) {
  NSUInteger count = env.count;
  char **envp = (char **)calloc(count + 1, sizeof(char *));
  NSUInteger idx = 0;
  for (NSString *k in env) {
    NSString *v = env[k];
    NSString *entry = [NSString stringWithFormat:@"%@=%@", k, v ?: @""];
    envp[idx++] = strdup(entry.UTF8String);
  }
  envp[idx] = NULL;
  return envp;
}

static void TplFreeEnvp(char **envp) {
  if (!envp) return;
  for (size_t i = 0; envp[i] != NULL; i++) free(envp[i]);
  free(envp);
}

static void TplHandleShellRun(NSDictionary *params, void (^done)(NSDictionary *reply)) {
  NSString *err = nil;
  NSString *cmd = TplRequireString(params, @"cmd", &err);
  if (!cmd) {
    done(TplErr(err));
    return;
  }

  NSString *cwd = [params[@"cwd"] isKindOfClass:[NSString class]] ? params[@"cwd"] : nil;
  if (cwd.length > 0) {
    BOOL isDir = NO;
    if (!([[NSFileManager defaultManager] fileExistsAtPath:cwd isDirectory:&isDir] && isDir)) {
      done(TplErr([NSString stringWithFormat:@"Invalid working directory: %@", cwd]));
      return;
    }
  }

  double timeoutMs = [params[@"timeout"] isKindOfClass:[NSNumber class]]
                         ? [params[@"timeout"] doubleValue]
                         : kDefaultShellTimeoutMs;
  if (timeoutMs <= 0) timeoutMs = kDefaultShellTimeoutMs;

  dispatch_async(gTplShellQueue, ^{
    @autoreleasepool {
      NSDictionary<NSString *, NSString *> *env = TplBuildShellEnvironment();
      NSString *shellPath = TplResolveShellPath(env);

      int outFds[2] = {-1, -1};
      int errFds[2] = {-1, -1};
      if (pipe(outFds) != 0 || pipe(errFds) != 0) {
        if (outFds[0] >= 0) { close(outFds[0]); close(outFds[1]); }
        if (errFds[0] >= 0) { close(errFds[0]); close(errFds[1]); }
        done(TplErr(@"Failed to create pipes for shell command"));
        return;
      }

      fcntl(outFds[0], F_SETFD, FD_CLOEXEC);
      fcntl(errFds[0], F_SETFD, FD_CLOEXEC);

      posix_spawn_file_actions_t actions;
      posix_spawn_file_actions_init(&actions);
      posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
      posix_spawn_file_actions_adddup2(&actions, outFds[1], STDOUT_FILENO);
      posix_spawn_file_actions_adddup2(&actions, errFds[1], STDERR_FILENO);
      posix_spawn_file_actions_addclose(&actions, outFds[0]);
      posix_spawn_file_actions_addclose(&actions, outFds[1]);
      posix_spawn_file_actions_addclose(&actions, errFds[0]);
      posix_spawn_file_actions_addclose(&actions, errFds[1]);
      if (cwd.length > 0) {
        posix_spawn_file_actions_addchdir_np(&actions, cwd.fileSystemRepresentation);
      }

      posix_spawnattr_t attr;
      posix_spawnattr_init(&attr);
      // Put the child in its own process group (pgid == child pid) so timeouts
      // kill the whole tree, unless the command intentionally detaches (`nohup ... &`).
      posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);
      posix_spawnattr_setpgroup(&attr, 0);

      char *argv[5];
      argv[0] = strdup(shellPath.fileSystemRepresentation);
      argv[1] = strdup("-l");
      argv[2] = strdup("-c");
      argv[3] = strdup(cmd.UTF8String);
      argv[4] = NULL;
      char **envp = TplAllocEnvp(env);

      pid_t childPid = -1;
      int spawnRc = posix_spawn(&childPid, shellPath.fileSystemRepresentation, &actions, &attr, argv, envp);

      posix_spawn_file_actions_destroy(&actions);
      posix_spawnattr_destroy(&attr);
      for (int i = 0; i < 4; i++) free(argv[i]);
      TplFreeEnvp(envp);

      // Parent closes write ends immediately so readers observe EOF on exit.
      close(outFds[1]);
      close(errFds[1]);

      if (spawnRc != 0) {
        close(outFds[0]);
        close(errFds[0]);
        done(TplOk(@{
          @"success": @NO,
          @"stdout": @"",
          @"stderr": [NSString stringWithFormat:@"posix_spawn failed: %s", strerror(spawnRc)],
          @"exitCode": @(-1),
          @"truncated": @NO,
        }));
        return;
      }

      // Single serial I/O queue owns both buffers and both read sources so there
      // is never concurrent mutation or reading of outData/errData.
      dispatch_queue_t ioQueue = dispatch_queue_create("com.typora-plugin-lite.shell-io", DISPATCH_QUEUE_SERIAL);
      dispatch_group_t ioDone = dispatch_group_create();
      NSMutableData *outData = [NSMutableData data];
      NSMutableData *errData = [NSMutableData data];

      TplPipeReader *outReader = TplStartPipeReader(outFds[0], ioQueue, outData, ioDone);
      TplPipeReader *errReader = TplStartPipeReader(errFds[0], ioQueue, errData, ioDone);

      __block atomic_bool timedOut = ATOMIC_VAR_INIT(false);
      __block atomic_bool reaped = ATOMIC_VAR_INIT(false);

      dispatch_source_t timer = dispatch_source_create(
          DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
          dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0));
      uint64_t ns = (uint64_t)(timeoutMs * 1e6);
      dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)ns),
                                DISPATCH_TIME_FOREVER, 50 * NSEC_PER_MSEC);
      dispatch_source_set_event_handler(timer, ^{
        atomic_store(&timedOut, true);
        if (!atomic_load(&reaped) && childPid > 0) {
          killpg(childPid, SIGTERM);
          dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC),
                         dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                           if (!atomic_load(&reaped) && childPid > 0) {
                             killpg(childPid, SIGKILL);
                           }
                         });
        }
      });
      dispatch_resume(timer);

      int wstatus = 0;
      pid_t wr = -1;
      do {
        wr = waitpid(childPid, &wstatus, 0);
      } while (wr == -1 && errno == EINTR);
      atomic_store(&reaped, true);
      dispatch_source_cancel(timer);

      // Wait briefly for remaining pipe bytes after the shell exits, then cancel
      // both read sources so any lingering background grandchild cannot wedge us.
      if (dispatch_group_wait(ioDone, dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC)) != 0) {
        dispatch_source_cancel(outReader->source);
        dispatch_source_cancel(errReader->source);
        dispatch_group_wait(ioDone, DISPATCH_TIME_FOREVER);
      }

      // Both cancel handlers have completed on ioQueue; safe to inspect buffers.
      __block NSData *outSnap = nil;
      __block NSData *errSnap = nil;
      __block BOOL outTrunc = NO;
      __block BOOL errTrunc = NO;
      dispatch_sync(ioQueue, ^{
        outSnap = [outData copy];
        errSnap = [errData copy];
        outTrunc = outReader->truncated;
        errTrunc = errReader->truncated;
      });
      free(outReader);
      free(errReader);

      BOOL didTimeout = atomic_load(&timedOut);
      BOOL truncated = outTrunc || errTrunc;
      NSString *stdoutStr = TplDecodeUTF8Lossy(outSnap, outTrunc);
      NSString *stderrStr = TplDecodeUTF8Lossy(errSnap, errTrunc);

      int exitCode = -1;
      BOOL exitedCleanly = NO;
      if (wr == childPid && WIFEXITED(wstatus)) {
        exitCode = WEXITSTATUS(wstatus);
        exitedCleanly = (exitCode == 0);
      }
      BOOL ok = (!didTimeout && !truncated && exitedCleanly);
      if (didTimeout && stderrStr.length == 0) {
        stderrStr = [NSString stringWithFormat:@"Shell timeout after %.0fms: %@", timeoutMs, cmd];
      } else if (truncated && stderrStr.length == 0) {
        stderrStr = [NSString stringWithFormat:@"Shell output exceeded %lu MiB limit",
                                               (unsigned long)(kMaxShellOutputBytes / (1024 * 1024))];
      }

      done(TplOk(@{
        @"success": [NSNumber numberWithBool:ok],
        @"stdout": stdoutStr,
        @"stderr": stderrStr,
        @"exitCode": @(didTimeout ? -1 : exitCode),
        @"truncated": [NSNumber numberWithBool:truncated],
      }));
    }
  });
}

// ---------------------------------------------------------------------------
// WKScriptMessageHandlerWithReply
// ---------------------------------------------------------------------------

@interface TplNativeBridgeHandler : NSObject <WKScriptMessageHandlerWithReply>
@end

@implementation TplNativeBridgeHandler

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message
                 replyHandler:(void (^)(id _Nullable reply, NSString *_Nullable errorMessage))replyHandler {
  (void)userContentController;

  // Reject any call not originating from the main frame of a local file:// page
  // inside Typora's own app bundle Resources directory.
  if (!message.frameInfo.isMainFrame) {
    replyHandler(nil, @"tpl native bridge rejected non-main-frame call");
    return;
  }
  NSURL *pageURL = message.frameInfo.request.URL;
  if (!pageURL || !pageURL.isFileURL) {
    replyHandler(nil, @"tpl native bridge rejected non-file origin");
    return;
  }
  if (gAllowedBundlePrefix.length > 0) {
    NSString *stdPath = pageURL.path.stringByStandardizingPath;
    if (![stdPath hasPrefix:gAllowedBundlePrefix]) {
      replyHandler(nil, @"tpl native bridge rejected page outside app bundle");
      return;
    }
  }

  // Validate per-WKUserContentController nonce so each window gets an isolated token.
  NSString *expectedNonce = objc_getAssociatedObject(userContentController, kTplNonceKey);
  if (![message.body isKindOfClass:[NSDictionary class]]) {
    replyHandler(nil, @"Invalid message body");
    return;
  }
  NSDictionary *req = (NSDictionary *)message.body;
  NSString *nonce = [req[@"nonce"] isKindOfClass:[NSString class]] ? req[@"nonce"] : nil;
  if (!expectedNonce || !nonce || ![nonce isEqualToString:expectedNonce]) {
    replyHandler(nil, @"Invalid tpl native bridge nonce");
    return;
  }

  NSString *op = [req[@"op"] isKindOfClass:[NSString class]] ? req[@"op"] : nil;
  NSDictionary *params = [req[@"params"] isKindOfClass:[NSDictionary class]] ? req[@"params"] : @{};
  if (op.length == 0) {
    replyHandler(nil, @"Missing op");
    return;
  }

  void (^send)(NSDictionary *) = ^(NSDictionary *reply) {
    dispatch_async(dispatch_get_main_queue(), ^{
      replyHandler(reply, nil);
    });
  };

  if ([op isEqualToString:@"meta.info"]) {
    send(TplOk(@{
      @"version": kTplNativeVersion,
      @"pid": @(getpid()),
      @"home": NSHomeDirectory(),
    }));
    return;
  }

  if ([op isEqualToString:@"shell.run"]) {
    TplHandleShellRun(params, send);
    return;
  }

  dispatch_async(gTplFsQueue, ^{
    @autoreleasepool {
      NSDictionary *reply = nil;
      if ([op isEqualToString:@"fs.exists"]) {
        reply = TplHandleFsExists(params);
      } else if ([op isEqualToString:@"fs.isDirectory"]) {
        reply = TplHandleFsIsDirectory(params);
      } else if ([op isEqualToString:@"fs.stat"]) {
        reply = TplHandleFsStat(params);
      } else if ([op isEqualToString:@"fs.mkdir"]) {
        reply = TplHandleFsMkdir(params);
      } else if ([op isEqualToString:@"fs.list"]) {
        reply = TplHandleFsList(params);
      } else if ([op isEqualToString:@"fs.listEntries"]) {
        reply = TplHandleFsListEntries(params);
      } else if ([op isEqualToString:@"fs.readText"]) {
        reply = TplHandleFsReadText(params);
      } else if ([op isEqualToString:@"fs.writeText"]) {
        reply = TplHandleFsWriteText(params);
      } else if ([op isEqualToString:@"fs.appendText"]) {
        reply = TplHandleFsAppendText(params);
      } else if ([op isEqualToString:@"fs.remove"]) {
        reply = TplHandleFsRemove(params);
      } else if ([op isEqualToString:@"fs.copy"]) {
        reply = TplHandleFsCopy(params);
      } else if ([op isEqualToString:@"fs.walkDir"]) {
        reply = TplHandleFsWalkDir(params);
      } else {
        reply = TplErr([NSString stringWithFormat:@"Unknown op: %@", op]);
      }
      send(reply);
    }
  });
}

@end

static TplNativeBridgeHandler *gTplHandler = nil;

static void TplAttachToConfiguration(WKWebViewConfiguration *config) {
  if (!config) return;
  WKUserContentController *ucc = config.userContentController;
  if (!ucc) {
    ucc = [[WKUserContentController alloc] init];
    config.userContentController = ucc;
  }
  if (objc_getAssociatedObject(ucc, kTplAttachedKey) != nil) return;
  objc_setAssociatedObject(ucc, kTplAttachedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

  // Fresh 192-bit random nonce per webview configuration.
  NSString *nonce = TplGenerateNonce();
  objc_setAssociatedObject(ucc, kTplNonceKey, nonce, OBJC_ASSOCIATION_COPY_NONATOMIC);

  [ucc addScriptMessageHandlerWithReply:gTplHandler
                         contentWorld:[WKContentWorld pageWorld]
                                 name:kTplHandlerName];

  // Only expose the one-shot claim hook on local file:// pages (and inside the
  // app bundle Resources path when running as a .app) so remote origins loaded
  // in any webview never see the nonce.
  NSString *prefixJson = @"\"\"";
  if (gAllowedBundlePrefix.length > 0) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:@[gAllowedBundlePrefix] options:0 error:nil];
    if (json) {
      NSString *arr = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
      if (arr.length > 2) prefixJson = [arr substringWithRange:NSMakeRange(1, arr.length - 2)];
    }
  }

  NSString *bootstrapJS = [NSString stringWithFormat:
      @"(function(){"
       "if(window.location.protocol!=='file:')return;"
       "var pfx=%@;"
       "if(pfx&&decodeURIComponent(window.location.pathname).indexOf(pfx)!==0)return;"
       "var claimed=false;"
       "var info=Object.freeze({nonce:'%@',version:'%@',pid:%d});"
       "Object.defineProperty(window,'__tplClaimNative',{"
       "  configurable:true,enumerable:false,"
       "  value:function(){"
       "    if(claimed)return null;"
       "    claimed=true;"
       "    try{delete window.__tplClaimNative;}catch(e){}"
       "    return info;"
       "  }"
       "});"
       "})();",
      prefixJson, nonce, kTplNativeVersion, (int)getpid()];

  WKUserScript *script = [[WKUserScript alloc] initWithSource:bootstrapJS
                                                injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                             forMainFrameOnly:YES];
  [ucc addUserScript:script];
}

static id TplSwizzledInitWithFrameConfig(id self, SEL _cmd, NSRect frame,
                                         WKWebViewConfiguration *configuration) {
  WKWebViewConfiguration *cfg = configuration;
  if (!cfg) {
    cfg = [[WKWebViewConfiguration alloc] init];
  }
  TplAttachToConfiguration(cfg);
  return gOrigInitWithFrameConfig(self, _cmd, frame, cfg);
}

__attribute__((constructor))
static void TplNativeBridgeInit(void) {
  @autoreleasepool {
    gAllowedBundlePrefix = TplComputeAllowedPrefix();
    gTplFsQueue = dispatch_queue_create("com.typora-plugin-lite.fs", DISPATCH_QUEUE_CONCURRENT);
    gTplShellQueue = dispatch_queue_create("com.typora-plugin-lite.shell", DISPATCH_QUEUE_CONCURRENT);
    gTplHandler = [[TplNativeBridgeHandler alloc] init];

    Class wkWebViewCls = NSClassFromString(@"WKWebView");
    if (!wkWebViewCls) {
      NSLog(@"[tpl:native] WKWebView class unavailable; native bridge skipped");
      return;
    }

    SEL sel = @selector(initWithFrame:configuration:);
    Method method = class_getInstanceMethod(wkWebViewCls, sel);
    if (!method) {
      NSLog(@"[tpl:native] -[WKWebView initWithFrame:configuration:] not found");
      return;
    }

    gOrigInitWithFrameConfig =
        (id (*)(id, SEL, NSRect, WKWebViewConfiguration *))method_getImplementation(method);
    method_setImplementation(method, (IMP)TplSwizzledInitWithFrameConfig);
    NSLog(@"[tpl:native] libtpl.dylib %@ initialized (pid=%d, prefix=%@)",
          kTplNativeVersion, (int)getpid(), gAllowedBundlePrefix ?: @"<non-bundle>");
  }
}
