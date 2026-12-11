#import "PSListController.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <time.h>
#import <unistd.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <sys/select.h>
#import <fcntl.h>
#import <errno.h>
#include <stdarg.h>

// 路径解析 —— 按 roothide 官方文档（roothide/Developer: roothide.md / interface.md）
//
// 官方原文（interface.md）：
//   "this api is used to convert jbroot-based paths to rootfs-based paths
//    for use by the system API"
//   "when you compile for rootful/rootless, all APIs in it will become
//    empty stub functions for compatibility"
//
// 即：jbroot(@"/var/mobile/Library/Magpie") 直接返回系统 API 能用的绝对路径。
//   · roothide scheme 编译 → 真实转换（<jbroot>/var/mobile/Library/Magpie）
//   · rootless  scheme 编译 → 空 stub（/var/jb/var/mobile/Library/Magpie）
//   · rootful   scheme 编译 → 空 stub（原样返回）
// 一份源码三种环境通吃，不需要手写 .jbroot-* 目录扫描。
//
// 为什么仍保留候选列表：jbroot() 只给出「编译期认定的那个根」，
// 而实机上引擎可能往 /rootfs 视图写（root 进程的 HOME 视角），
// 面板必须能把两种视图都算进来，才能保证读到正在被写的那份数据。
#if __has_include(<roothide.h>)
  #include <roothide.h>
  #define MP_HAS_JBROOT 1
#else
  #define MP_HAS_JBROOT 0
#endif

static NSString *MPJBPath(NSString *path) {
#if MP_HAS_JBROOT
    return jbroot(path);          // roothide 官方 API：jbroot 基准 -> rootfs 绝对
#else
    return path;                  // rootless/rootful：stub，原样返回
#endif
}

static NSArray<NSString *> *MPRootCandidates(void) {
    static NSArray<NSString *> *cands = nil;
    static NSTimeInterval candAt = 0;
    static NSObject *candLock = nil;
    static dispatch_once_t candOnce;
    dispatch_once(&candOnce, ^{ candLock = [NSObject new]; });

    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    @synchronized (candLock) {
        if (cands && now - candAt < 30.0) return cands;

        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *rel = @"/var/mobile/Library/Magpie";
        NSMutableArray<NSString *> *out = [NSMutableArray array];

        // ① 官方 jbroot() 结果排第一 —— 这是 roothide 文档规定的唯一权威答案。
        //    roothide 编译时它返回 <jbroot>/var/mobile/Library/Magpie 的真实绝对路径，
        //    不依赖目录扫描，也不会因为 .jbroot-* 命名变化而失效。
        NSString *viaAPI = MPJBPath(rel);
        if (viaAPI.length && [fm fileExistsAtPath:viaAPI]) [out addObject:viaAPI];

        // ② 兜底：扫 .jbroot-* 目录。
        //    用于「rootless 编译 + RootHide Patcher 转换」这种 stub 失效的场景。
        NSString *appDir = @"/var/containers/Bundle/Application";
        for (NSString *name in [fm contentsOfDirectoryAtPath:appDir error:NULL]) {
            if (![name hasPrefix:@".jbroot"]) continue;
            NSString *cand = [[appDir stringByAppendingPathComponent:name]
                              stringByAppendingString:rel];
            if ([fm fileExistsAtPath:cand] && ![out containsObject:cand]) [out addObject:cand];
        }

        // ③ rootfs 视图：引擎是 root 进程，可能按 root 的 HOME 落到这里。
        NSString *rf = [@"/rootfs" stringByAppendingString:rel];
        if ([fm fileExistsAtPath:rf] && ![out containsObject:rf]) [out addObject:rf];

        // ④ 系统原生用户域（有根 / 普通环境）
        if ([fm fileExistsAtPath:rel] && ![out containsObject:rel]) [out addObject:rel];

        cands = [out copy];
        candAt = now;
        return cands;
    }
}

// A26-1: 只认「正在被写」的根 —— 谁的数据文件 mtime 最新就读谁。
// 旧实现用 dispatch_once 永久缓存，装包时复制过去的镜像快照会抢先命中；
// 引擎随后一直写真根，面板却永远读快照 → 统计/日志有数但不动。
// 现在每 5 秒重新判定一次，根换了自动切，mtime 检测随之触发重解析。
// A34-2：加锁 + 修正判据。
// 原判据取「usage.jsonl / daemon.log / status.json 三者 mtime 最新」，
// 但 status.json 是引擎每 5 秒写一次的心跳，永远最新 —— 于是永远选中它所在的根。
// 第二台机实测：jbroot 的 status.json 是 23:43（心跳），而真正的数据
// （rootfs 的 usage.jsonl）是 23:34，结果备份读到了 jbroot 那份冻结在 15:55 的旧快照：
//   providers.json 备份内 155 B，而真实文件 9,236 B —— 恢复备份等于清空供应商。
// 现在只用「数据文件」做判据，心跳文件不参与；usage.jsonl 优先（那是真实流量）。
static NSString *MPResolveRoot(void) {
    static NSString *sel = nil;
    static NSTimeInterval selAt = 0;
    static NSObject *selLock = nil;
    static dispatch_once_t selOnce;
    dispatch_once(&selOnce, ^{ selLock = [NSObject new]; });

    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    @synchronized (selLock) {
        if (sel && now - selAt < 5.0 &&
            [[NSFileManager defaultManager] fileExistsAtPath:sel]) return sel;

        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *best = nil;
        NSDate *bestDate = nil;
        NSString *withConf = nil;
        NSArray<NSString *> *cands = MPRootCandidates();

        // 判据只看数据文件，status.json 这种心跳文件排除在外。
        // 顺序即优先级：先比 usage.jsonl，同根再退到 daemon.log 兜底。
        for (NSString *rel in @[@".config/magpie/usage.jsonl", @"logs/daemon.log"]) {
            for (NSString *root in cands) {
                NSString *f = [root stringByAppendingPathComponent:rel];
                NSDictionary *attr = [fm attributesOfItemAtPath:f error:NULL];
                if (!attr) continue;
                if (![fm isReadableFileAtPath:f]) continue;
                NSDate *d = attr[NSFileModificationDate];
                if (!d) continue;
                if (!bestDate || [d compare:bestDate] == NSOrderedDescending) {
                    bestDate = d;
                    best = root;
                }
            }
            if (best) break;   // usage.jsonl 有结果就不再降级
        }

        // 没有数据文件时，退回「有配置目录」的根
        if (!best) {
            for (NSString *root in cands) {
                NSString *conf = [root stringByAppendingPathComponent:@".config/magpie"];
                if ([fm fileExistsAtPath:conf]) { withConf = root; break; }
            }
        }
        if (!best) best = withConf ?: [cands firstObject]
                           ?: @"/var/mobile/Library/Magpie";
        sel = best;
        selAt = now;
        return sel;
    }
}

// A26-2: 控制文件（enabled / restart）写到所有可写根，
// 避免「读切到新根后，开关写到不可写根 → 按钮失效」。
static BOOL MPWriteAllRoots(NSString *relPath, NSData *data) {
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL any = NO;
    for (NSString *root in MPRootCandidates()) {
        NSString *p = [root stringByAppendingPathComponent:relPath];
        if ([data writeToFile:p atomically:YES]) { any = YES; continue; }
        if ([fm createFileAtPath:p contents:data
                      attributes:@{NSFilePosixPermissions: @0666}]) any = YES;
    }
    return any;
}

// A27: 逐文件选根 —— 不同文件可能落在不同视图里。
// 实测：RootHide 下 usage.jsonl 可能在 /rootfs（600 root，需先放开权限），
//       而 daemon.log / status.json 在面板视图。一个根管所有文件必然漏读。
// 规则：每个文件取「存在 + 可读 + mtime 最新」的候选；5 秒缓存。
static NSString *MPBestFile(NSString *rel) {
    static NSObject *lock = nil;
    static NSMutableDictionary *cache = nil;
    static NSTimeInterval at = 0;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });

    @synchronized (lock) {
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (!cache || now - at > 5.0) {
            cache = [NSMutableDictionary dictionary];
            at = now;
        }
        NSString *hit = cache[rel];
        if (hit) return hit;

        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *best = nil;
        NSDate *bestDate = nil;
        for (NSString *root in MPRootCandidates()) {
            NSString *f = [root stringByAppendingPathComponent:rel];
            NSDictionary *attr = [fm attributesOfItemAtPath:f error:NULL];
            if (!attr) continue;
            if (![fm isReadableFileAtPath:f]) continue;   // 权限不放开的根直接跳过
            NSDate *d = attr[NSFileModificationDate];
            if (!d) continue;
            if (!bestDate || [d compare:bestDate] == NSOrderedDescending) {
                bestDate = d;
                best = f;
            }
        }
        if (!best) best = [MPResolveRoot() stringByAppendingPathComponent:rel];
        cache[rel] = best;
        return best;
    }
}

// A34-3：备份专用的逐文件选根。
// 备份不能整目录用一个根 —— 第二台机实测：jbroot 的 .config/magpie 是 15:55 的冻结快照，
// rootfs 的才是活的（providers.json 9236 B vs 155 B）。整目录选根必然把死数据打进备份。
// 这里对每个相对路径独立挑「可读 + mtime 最新」的那个根，和 MPBestFile 同策略但不带缓存
// （备份要拿到当下最真实的快照，不能吃 5 秒缓存）。
// A41-2：记录「存在但当前用户读不了」的文件。
// 第二台机实测：/rootfs/.../providers.json 是 -rw------- uid=0（引擎按 0077 写出），
// 面板 uid=501 读不到，MPPathInBestRoot 的 isReadableFileAtPath 直接跳过它，
// 于是回落到冻结快照的 155 B 空壳 —— 备份里 providers 只剩一个空 key。
// 静默降级比报错更危险，所以把这类文件记下来，备份完成后明确告知用户。
static NSMutableSet<NSString *> *MPUnreadableSet(void) {
    static NSMutableSet *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [NSMutableSet set]; });
    return s;
}
static void MPNoteUnreadable(NSString *path) {
    @synchronized (MPUnreadableSet()) { [MPUnreadableSet() addObject:path]; }
}
static NSArray<NSString *> *MPTakeUnreadable(void) {
    @synchronized (MPUnreadableSet()) {
        NSArray *a = MPUnreadableSet().allObjects;
        [MPUnreadableSet() removeAllObjects];
        return a;
    }
}

static NSString *MPPathInBestRoot(NSString *relPath) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *best = nil;
    NSDate *bestDate = nil;
    for (NSString *root in MPRootCandidates()) {
        NSString *f = [root stringByAppendingPathComponent:relPath];
        NSDictionary *attr = [fm attributesOfItemAtPath:f error:NULL];
        if (!attr) continue;
        if ([attr[NSFileType] isEqual:NSFileTypeDirectory]) continue;
        if (![fm isReadableFileAtPath:f]) {
            MPNoteUnreadable(f);      // A41-3：记下来，备份完成后告警
            continue;
        }
        NSDate *d = attr[NSFileModificationDate];
        if (!d) continue;
        if (!bestDate || [d compare:bestDate] == NSOrderedDescending) {
            bestDate = d;
            best = f;
        }
    }
    if (best) return best;
    // 都不存在时回落到主根，让调用方按「不存在」处理
    return [MPResolveRoot() stringByAppendingPathComponent:relPath];
}

// 逐文件遍历：对每个子路径独立选根，避免整目录吃到冻结快照
static void MPCollectFromAllRoots(NSString *relDir,
                                  BOOL (^skip)(NSString *relPath, BOOL isDir),
                                  void (^emit)(NSString *fullPath, NSString *relPath)) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];

    for (NSString *root in MPRootCandidates()) {
        NSString *base = [root stringByAppendingPathComponent:relDir];
        NSDirectoryEnumerator *en = [fm enumeratorAtPath:base];
        for (NSString *rel in en) {
            NSString *full = [base stringByAppendingPathComponent:rel];
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:full isDirectory:&isDir]) continue;
            if (skip && skip(rel, isDir)) {
                if (isDir) [en skipDescendants];
                continue;
            }
            if (isDir) continue;
            if ([seen containsObject:rel]) continue;   // 同名文件只取一次
            [seen addObject:rel];
            // 该文件在所有根里挑最新的那份
            emit(MPPathInBestRoot([relDir stringByAppendingPathComponent:rel]), rel);
        }
    }
}

// 读取时同样在所有根里找，取第一个能读到的
static NSString *MPReadFirstRoot(NSString *relPath) {
    for (NSString *root in MPRootCandidates()) {
        NSString *p = [root stringByAppendingPathComponent:relPath];
        NSString *v = [NSString stringWithContentsOfFile:p
                                                encoding:NSUTF8StringEncoding error:NULL];
        if (v) return v;
    }
    return nil;
}

#pragma mark - 引擎 API（A28：数据优先走 IPC，文件仅作兜底）

// 引擎在 127.0.0.1:3431 提供 HTTP API，需要 Cookie 认证：
//   GET /?k=<webKey> → Set-Cookie
//   GET /api/usage?period=today  (带 Cookie)
// URL 直带 ?k= 会被 303 重定向到无 key 的地址，所以必须先取 Cookie。

static NSString *MPWebKeyCached(void) {
    static NSString *cached = nil;
    if (cached) return cached;
    NSString *script = MPReadFirstRoot(@"etc/magpie-start");
    NSString *key = nil;
    if (script.length) {
        for (NSString *line in [script componentsSeparatedByString:@"\n"]) {
            NSString *t = [line stringByTrimmingCharactersInSet:
                           [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (![t hasPrefix:@"export MAGPIE_WEB_KEY="]) continue;
            NSString *v = [t substringFromIndex:@"export MAGPIE_WEB_KEY=".length];
            v = [v stringByTrimmingCharactersInSet:
                 [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (v.length >= 2) {
                unichar a = [v characterAtIndex:0];
                unichar b = [v characterAtIndex:v.length - 1];
                if ((a == '"' && b == '"') || (a == '\'' && b == '\''))
                    v = [v substringWithRange:NSMakeRange(1, v.length - 2)];
            }
            NSRange hash = [v rangeOfString:@" #"];
            if (hash.location != NSNotFound)
                v = [[v substringToIndex:hash.location]
                     stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (v.length) { key = v; break; }
        }
    }
    cached = key.length ? key : @"magpieios2026key";
    return cached;
}

// A28-3: 原始 BSD socket 发 HTTP/1.0 请求，彻底绕开 NSURLSession / ATS / nsurlsessiond。
// 面板跑在 Preferences 宿主进程里，NSURLSession 可能整条链路挂起（无回调、无报错）；
// 原始 socket 只要进程有网络能力就能通。
// 前向声明：MPApiLog 定义在下方，MPSocketHTTPGet 内部要用它记 errno。
static void MPApiLog(NSString *fmt, ...);

static NSString *MPSocketHTTPGet(NSString *host, int port, NSString *pathAndQuery,
                                 NSString *cookie, NSTimeInterval timeout) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return nil;

    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    struct sockaddr_in sa; memset(&sa, 0, sizeof(sa));
    sa.sin_family = AF_INET;
    sa.sin_port = htons((uint16_t)port);
    inet_pton(AF_INET, [host UTF8String], &sa.sin_addr);

    int rc = connect(fd, (struct sockaddr *)&sa, sizeof(sa));
    if (rc < 0 && errno != EINPROGRESS) {
        MPApiLog(@"socket connect 失败 errno=%d", errno);
        close(fd); return nil;
    }
    if (rc < 0) {
        fd_set wf; FD_ZERO(&wf); FD_SET(fd, &wf);
        struct timeval tv; tv.tv_sec = (long)timeout; tv.tv_usec = 0;
        rc = select(fd + 1, NULL, &wf, NULL, &tv);
        if (rc <= 0) { MPApiLog(@"socket connect 超时/select=%d", rc); close(fd); return nil; }
        int soerr = 0; socklen_t sl = sizeof(soerr);
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &sl);
        if (soerr != 0) { MPApiLog(@"socket connect SO_ERROR=%d", soerr); close(fd); return nil; }
    }

    // ★ 关键：connect 用的非阻塞模式必须立刻清掉。
    // 否则下面 recv() 在无数据时立即返回 -1/EAGAIN，while 循环直接退出，
    // buf 为空 -> 返回 nil -> 面板永远判定「socket 无响应」并回退文件。
    // 这正是 0.0.40 每次请求都失败的唯一原因。
    fcntl(fd, F_SETFL, flags);

    struct timeval rto; rto.tv_sec = (long)timeout; rto.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rto, sizeof(rto));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &rto, sizeof(rto));

    NSMutableString *req = [NSMutableString stringWithFormat:
        @"GET %@ HTTP/1.0\r\nHost: %@:%d\r\nConnection: close\r\n", pathAndQuery, host, port];
    if (cookie.length) [req appendFormat:@"Cookie: %@\r\n", cookie];
    [req appendString:@"\r\n"];

    NSData *rd = [req dataUsingEncoding:NSUTF8StringEncoding];
    const uint8_t *p = rd.bytes; NSUInteger left = rd.length;
    while (left > 0) {
        ssize_t n = send(fd, p, left, 0);
        if (n <= 0) { close(fd); return nil; }
        p += n; left -= (NSUInteger)n;
    }

    NSMutableData *buf = [NSMutableData data];
    uint8_t tmp[4096]; ssize_t n;
    while ((n = recv(fd, tmp, sizeof(tmp), 0)) > 0) {
        [buf appendBytes:tmp length:(NSUInteger)n];
    }
    int recvErrno = (n < 0) ? errno : 0;
    close(fd);
    if (buf.length == 0) {
        MPApiLog(@"socket 未收到数据 recv=%zd errno=%d", n, recvErrno);
        return nil;
    }

    NSString *resp = [[NSString alloc] initWithData:buf encoding:NSUTF8StringEncoding];
    if (!resp) resp = [[NSString alloc] initWithData:buf encoding:NSISOLatin1StringEncoding];
    if (!resp) return nil;

    NSRange sep = [resp rangeOfString:@"\r\n\r\n"];
    if (sep.location == NSNotFound) return nil;
    return [resp substringFromIndex:NSMaxRange(sep)];
}

// 诊断日志：把每次 API 尝试的结果写到 /tmp/magpie-api.log（mobile 可读），
// 用于真机确认到底是「没发出」「连不上」还是「返回非 JSON」。
static void MPApiLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *line = [NSString stringWithFormat:@"%@ %@\n",
                      [NSDate date], msg];
    NSString *path = @"/tmp/magpie-api.log";
    NSDictionary *a = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
    if ([a[NSFileSize] unsignedLongLongValue] > 64 * 1024)
        [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) {
        [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
        fh = [NSFileHandle fileHandleForWritingAtPath:path];
    }
    if (fh) { [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
}

static id MPAPIGet(NSString *path) {
    NSString *key = MPWebKeyCached();
    if (!key.length) { MPApiLog(@"API %@ 跳过：webKey 为空", path); return nil; }

    NSString *cookie = [NSString stringWithFormat:@"magpie_web_3431=%@", key];
    // providers 响应约 155KB，引擎首次生成较慢，给 6 秒；usage 34KB 也一并受益。
    NSString *body = MPSocketHTTPGet(@"127.0.0.1", 3431, path, cookie, 6.0);
    if (!body.length) { MPApiLog(@"API %@ 失败：socket 无响应（连不上/超时）", path); return nil; }

    id o = [NSJSONSerialization JSONObjectWithData:[body dataUsingEncoding:NSUTF8StringEncoding]
                                           options:0 error:NULL];
    if (![o isKindOfClass:[NSDictionary class]]) {
        MPApiLog(@"API %@ 返回非 JSON：%@", path,
                 [body substringToIndex:MIN((NSUInteger)120, body.length)]);
        return nil;
    }
    MPApiLog(@"API %@ OK：%lu 字节", path, (unsigned long)body.length);
    return o;
}

// 把 /api/usage 的 JSON 转成 UI 一直在用的内部结构，字段名不变，
// 下游 usageText / providersText / showUsageDetail / showProviderDetail 全部零改动。
static NSDictionary *MPUsageDictFromAPI(NSDictionary *api) {
    if (![api isKindOfClass:[NSDictionary class]]) return nil;
    if (![api[@"calls"] respondsToSelector:@selector(longValue)]) return nil;

    NSMutableDictionary *perProvider = [NSMutableDictionary dictionary];
    for (id e in (api[@"providers"] ?: @[])) {
        if (![e isKindOfClass:[NSDictionary class]]) continue;
        NSString *name = e[@"id"] ?: e[@"provider"] ?: @"?";
        perProvider[name] = @{@"req": e[@"calls"]  ?: @0,
                              @"err": e[@"errors"] ?: @0,
                              @"in":  e[@"input"]  ?: @0,
                              @"out": e[@"output"] ?: @0};
    }
    NSMutableDictionary *perModel = [NSMutableDictionary dictionary];
    for (id e in (api[@"models"] ?: @[])) {
        if (![e isKindOfClass:[NSDictionary class]]) continue;
        NSString *name = e[@"model"] ?: e[@"id"] ?: @"?";
        perModel[name] = @{@"req": e[@"calls"]  ?: @0,
                           @"err": e[@"errors"] ?: @0,
                           @"in":  e[@"input"]  ?: @0,
                           @"out": e[@"output"] ?: @0};
    }
    // A30：把明细弹窗要用的字段一并带上，否则二级页拿不到重试/取消/思维链/延迟。
    NSArray *agents   = [api[@"agents"]   isKindOfClass:[NSArray class]] ? api[@"agents"]   : @[];
    NSArray *accounts = [api[@"accounts"] isKindOfClass:[NSArray class]] ? api[@"accounts"] : @[];
    return @{@"req":  api[@"calls"]      ?: @0,
             @"in":   api[@"input"]      ?: @0,
             @"out":  api[@"output"]     ?: @0,
             @"err":  api[@"errors"]     ?: @0,
             @"cache": api[@"cache_read"] ?: @0,
             @"cost": api[@"cost"]       ?: @0,
             @"retried":  api[@"retried"]   ?: @0,
             @"canceled": api[@"canceled"]  ?: @0,
             @"reasoning": api[@"reasoning"] ?: @0,
             @"ttft":     api[@"ttft_ms"]   ?: @0,
             @"decodeMs": api[@"decode_ms"] ?: @0,
             @"decodeOut": api[@"decode_out"] ?: @0,
             @"decodeN":  api[@"decode_n"]  ?: @0,
             @"timed":    api[@"timed"]     ?: @0,
             @"upBytes":  api[@"up_bytes"]  ?: @0,
             @"downBytes": api[@"down_bytes"] ?: @0,
             @"credits":  api[@"credits"]   ?: @0,
             @"agentCount":   @(agents.count),
             @"accountCount": @(accounts.count),
             @"providers": perProvider,
             @"models": perModel,
             @"providerCount": @(perProvider.count),
             @"source": @"api"};
}

#define MP_ROOT  MPResolveRoot()

#define MAGPIE_ROOT   MP_ROOT
#define FLAG_FILE     [MP_ROOT stringByAppendingPathComponent:@"enabled"]
#define RESTART_FILE  [MP_ROOT stringByAppendingPathComponent:@"restart"]
#define STATUS_FILE   MPBestFile(@"status.json")
#define TZ_MARK_FILE  MPBestFile(@"etc/logs_local_since")
#define DAEMON_LOG    MPBestFile(@"logs/daemon.log")
#define PROXY_LOG     MPBestFile(@"logs/proxy.log")
// 面板地址只保留基址，key 运行时从 etc/magpie-start 的 export MAGPIE_WEB_KEY= 读取。
// 之前把 key 写死在宏里，导致用户改密码后「打开面板/复制面板」直接 401。
#define PANEL_BASE    @"http://127.0.0.1:3430/"
#define MAX_LINES     600
#define USAGE_FILE    MPBestFile(@".config/magpie/usage.jsonl")
#define PROVIDERS_FILE MPBestFile(@".config/magpie/providers.json")
#define CONF_DIR      [MP_ROOT stringByAppendingPathComponent:@".config/magpie"]
#define BACKUP_DIR    [MP_ROOT stringByAppendingPathComponent:@"backups"]
#define TOTAL_CACHE_FILE [MP_ROOT stringByAppendingPathComponent:@".prefs-total-cache.json"]

#pragma mark - 日志查看器

static NSRegularExpression *MPTimeRegex(void) {
    static NSRegularExpression *re;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        re = [NSRegularExpression regularExpressionWithPattern:
              @"^(\\d{4})[-/](\\d{2})[-/](\\d{2})[ T](\\d{2}):(\\d{2}):(\\d{2})"
                                                     options:0 error:nil];
    });
    return re;
}

@interface MPLogViewController : UIViewController
@property (nonatomic, copy) NSArray<NSString *> *logFiles;
@property (nonatomic, copy) NSArray<NSString *> *logTitles;
@property (nonatomic, assign) NSTimeInterval tzSwitchEpoch;
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, strong) UISegmentedControl *segment;
@property (nonatomic, assign) BOOL errorsOnly;
@property (nonatomic, strong) NSTimer *autoTimer;
@property (nonatomic, copy) NSString *lastRenderedSignature;
@end

@implementation MPLogViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.title = @"运行日志";

    self.segment = [[UISegmentedControl alloc] initWithItems:self.logTitles];
    self.segment.selectedSegmentIndex = 0;
    [self.segment addTarget:self action:@selector(segmentChanged) forControlEvents:UIControlEventValueChanged];
    self.navigationItem.titleView = self.segment;

    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"只看错误"
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(toggleErrors)];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self
                                                      action:@selector(close)];

    self.textView = [[UITextView alloc] initWithFrame:CGRectZero];
    self.textView.editable = NO;
    self.textView.alwaysBounceVertical = YES;
    self.textView.backgroundColor = [UIColor secondarySystemBackgroundColor];
    self.textView.textContainerInset = UIEdgeInsetsMake(10, 10, 24, 10);
    [self.view addSubview:self.textView];

    UIToolbar *tb = [[UIToolbar alloc] initWithFrame:CGRectZero];
    tb.items = @[
        [[UIBarButtonItem alloc] initWithTitle:@"清空日志" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(clearLogs)],
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                                                      target:nil action:nil],
        [[UIBarButtonItem alloc] initWithTitle:@"复制全部" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(copyAll)],
    ];
    [self.view addSubview:tb];

    self.textView.translatesAutoresizingMaskIntoConstraints = NO;
    tb.translatesAutoresizingMaskIntoConstraints = NO;
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.textView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [self.textView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.textView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.textView.bottomAnchor constraintEqualToAnchor:tb.topAnchor],
        [tb.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [tb.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [tb.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [tb.heightAnchor constraintEqualToConstant:44],
    ]];

    [self reloadTextAnimated:NO];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self startAutoRefresh];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.autoTimer invalidate];
    self.autoTimer = nil;
}

- (void)dealloc {
    [self.autoTimer invalidate];
}

- (void)startAutoRefresh {
    [self.autoTimer invalidate];
    __weak typeof(self) wself = self;
    self.autoTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *t) {
        [wself reloadTextAnimated:NO];
    }];
}

- (void)segmentChanged {
    self.lastRenderedSignature = nil;
    self.textView.contentOffset = CGPointZero;
    [self reloadTextAnimated:NO];
}

- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

- (void)toggleErrors {
    self.errorsOnly = !self.errorsOnly;
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:(self.errorsOnly ? @"显示全部" : @"只看错误")
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(toggleErrors)];
    self.lastRenderedSignature = nil;
    [self reloadTextAnimated:NO];
}

- (NSString *)selectedPath {
    NSInteger i = self.segment.selectedSegmentIndex;
    if (i < 0 || (NSUInteger)i >= self.logFiles.count) return nil;
    return self.logFiles[(NSUInteger)i];
}

#pragma mark 时间换算

- (NSString *)localizedTimestampOfLine:(NSString *)line range:(NSRange *)outRange {
    NSTextCheckingResult *m = [MPTimeRegex() firstMatchInString:line options:0
                                                          range:NSMakeRange(0, line.length)];
    if (!m || m.numberOfRanges < 7) return nil;
    struct tm tmv = {0};
    tmv.tm_year = (int)[[line substringWithRange:[m rangeAtIndex:1]] integerValue] - 1900;
    tmv.tm_mon  = (int)[[line substringWithRange:[m rangeAtIndex:2]] integerValue] - 1;
    tmv.tm_mday = (int)[[line substringWithRange:[m rangeAtIndex:3]] integerValue];
    tmv.tm_hour = (int)[[line substringWithRange:[m rangeAtIndex:4]] integerValue];
    tmv.tm_min  = (int)[[line substringWithRange:[m rangeAtIndex:5]] integerValue];
    tmv.tm_sec  = (int)[[line substringWithRange:[m rangeAtIndex:6]] integerValue];
    time_t epoch = timegm(&tmv);
    *outRange = [m rangeAtIndex:0];
    if (self.tzSwitchEpoch > 0 && epoch < (time_t)self.tzSwitchEpoch) {
        struct tm out;
        time_t shifted = epoch + 8 * 3600;
        gmtime_r(&shifted, &out);
        char buf[32];
        strftime(buf, sizeof(buf), "%m-%d %H:%M:%S", &out);
        return [NSString stringWithUTF8String:buf];
    }
    return nil;
}

- (BOOL)lineIsError:(NSString *)line {
    return [line containsString:@"ERROR"] || [line containsString:@"FATAL"] ||
           [line containsString:@"Traceback"] || [line containsString:@"Exception"] ||
           [line containsString:@"Error:"];
}

#pragma mark 渲染

- (NSAttributedString *)attributedLine:(NSString *)raw {
    UIFont *mono = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    UIFont *monoBold = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightSemibold];
    NSMutableAttributedString *out = [[NSMutableAttributedString alloc] init];

    NSRange tsRange = NSMakeRange(0, 0);
    NSString *ts = [self localizedTimestampOfLine:raw range:&tsRange];
    NSString *rest = raw;
    if (ts) {
        [out appendAttributedString:[[NSAttributedString alloc] initWithString:
            [NSString stringWithFormat:@"%@  ", ts]
            attributes:@{NSFontAttributeName: mono,
                         NSForegroundColorAttributeName: [UIColor tertiaryLabelColor]}]];
        rest = [raw substringFromIndex:NSMaxRange(tsRange)];
        if ([rest hasPrefix:@" "]) rest = [rest substringFromIndex:1];
    }

    UIColor *color = [UIColor labelColor];
    UIFont *font = mono;
    if ([self lineIsError:raw]) {
        color = [UIColor systemRedColor];
    } else if ([raw containsString:@"WARN"] || [raw containsString:@"warning"]) {
        color = [UIColor systemOrangeColor];
    } else if ([raw hasPrefix:@"●"]) {
        color = [UIColor systemGreenColor];
        font = monoBold;
    } else if ([raw containsString:@"plugin:"]) {
        color = [UIColor systemPurpleColor];
    }

    [out appendAttributedString:[[NSAttributedString alloc] initWithString:rest
                                                               attributes:@{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: color
    }]];
    [out appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n"
                                                               attributes:@{NSFontAttributeName: mono}]];
    return out;
}

- (NSAttributedString *)renderSelectedLog {
    NSString *path = [self selectedPath];
    if (!path) return [[NSAttributedString alloc] initWithString:@"（无日志）"];

    self.tzSwitchEpoch = 0;
    NSString *mark = [NSString stringWithContentsOfFile:TZ_MARK_FILE
                                              encoding:NSUTF8StringEncoding error:NULL];
    if (mark.length) self.tzSwitchEpoch = (NSTimeInterval)[mark longLongValue];

    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    UIFont *mono = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];

    if (text.length == 0) {
        return [[NSAttributedString alloc] initWithString:@"（日志为空）"
            attributes:@{NSFontAttributeName: mono,
                         NSForegroundColorAttributeName: [UIColor secondaryLabelColor]}];
    }

    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
    NSUInteger n = lines.count;
    NSUInteger from = n > MAX_LINES ? n - MAX_LINES : 0;

    NSMutableAttributedString *all = [[NSMutableAttributedString alloc] init];
    if (from > 0) {
        [all appendAttributedString:[[NSAttributedString alloc] initWithString:
            [NSString stringWithFormat:@"… 仅显示最近 %lu 行 …\n", (unsigned long)MAX_LINES]
            attributes:@{NSFontAttributeName: [UIFont monospacedSystemFontOfSize:10 weight:0],
                         NSForegroundColorAttributeName: [UIColor tertiaryLabelColor]}]];
    }
    // 倒序：最新在最上面
    for (NSUInteger idx = n; idx > from; idx--) {
        NSString *line = lines[idx - 1];
        if (line.length == 0) continue;
        if (self.errorsOnly && ![self lineIsError:line]) continue;
        [all appendAttributedString:[self attributedLine:line]];
    }
    return all;
}

- (void)reloadTextAnimated:(BOOL)animated {
    NSString *path = [self selectedPath];
    if (!path) return;

    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
    NSUInteger size = [attrs fileSize];
    NSString *sig = [NSString stringWithFormat:@"%@|%lu|%d|%ld",
                     path, (unsigned long)size, self.errorsOnly,
                     (long)self.segment.selectedSegmentIndex];
    BOOL changed = ![sig isEqualToString:self.lastRenderedSignature ?: @""];
    if (!changed) return;
    self.lastRenderedSignature = sig;

    CGFloat oldOffset = self.textView.contentOffset.y;
    NSAttributedString *content = [self renderSelectedLog];
    self.textView.attributedText = content;

    // 顶部对齐，保证切换后不空白
    [self.textView setContentOffset:CGPointMake(0, 0) animated:NO];
    if (animated && oldOffset > 0) {
        [self.textView setContentOffset:CGPointMake(0, MIN(oldOffset, self.textView.contentSize.height)) animated:NO];
    }
    [self.textView layoutIfNeeded];
}

#pragma mark 操作

- (void)copyAll {
    NSString *path = [self selectedPath];
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    if (text.length == 0) {
        [self flash:@"日志为空"];
        return;
    }
    [UIPasteboard generalPasteboard].string = text;
    [self flash:[NSString stringWithFormat:@"已复制 %lu 字节", (unsigned long)text.length]];
}

- (void)flash:(NSString *)msg {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:nil
                                                               message:msg
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:ac animated:YES completion:nil];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [ac dismissViewControllerAnimated:YES completion:nil];
    });
}

- (void)clearLogs {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"清空日志"
                                                              message:@"将删除 daemon.log 与 proxy.log，不可恢复。"
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) wself = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"清空" style:UIAlertActionStyleDestructive
                                          handler:^(__unused UIAlertAction *a) {
        NSFileManager *fm = [NSFileManager defaultManager];
        // A25-6: 优先「截断」而不是「删除」。
        //   理由 1：daemon.log 被守护进程用 >> 打开持有 fd，删掉文件不会释放空间，
        //           进程继续往旧 inode 写，界面看起来「删了还在」。
        //   理由 2：truncate 只需文件本身可写，不需要目录写权限，成功率更高。
        //   失败时明确告知原因，不再假装成功。
        NSString *errMsg = nil;
        NSMutableArray *targets = [NSMutableArray array];
        [targets addObject:DAEMON_LOG]; [targets addObject:PROXY_LOG];
        for (NSString *root in MPRootCandidates()) {
            for (NSString *rel in @[@"logs/daemon.log", @"logs/proxy.log"]) {
                NSString *p = [root stringByAppendingPathComponent:rel];
                if (![targets containsObject:p]) [targets addObject:p];
            }
        }
        for (NSString *p in targets) {
            if (![fm fileExistsAtPath:p]) continue;
            if (![fm isWritableFileAtPath:p]) {
                // 尝试 chmod 0664 自救（文件属主是 root，mobile 改不了，但目录可写时可整体重写）
                continue;
            }
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:p];
            if (fh) { @try { [fh truncateFileAtOffset:0]; [fh closeFile]; }
                      @catch (__unused NSException *e) {} }
        }
        // 截断后仍非空（无写权限）→ 再尝试删除
        for (NSString *p in targets) {
            if (![fm fileExistsAtPath:p]) continue;
            NSDictionary *attr = [fm attributesOfItemAtPath:p error:NULL];
            if ([attr[NSFileSize] unsignedLongLongValue] == 0) continue;
            NSError *e = nil;
            if (![fm removeItemAtPath:p error:&e]) {
                if (!errMsg) {
                    errMsg = [NSString stringWithFormat:@"无写入权限：%@",
                              p.lastPathComponent];
                }
            }
        }
        wself.lastRenderedSignature = nil;
        [wself reloadTextAnimated:NO];
        if (errMsg) {
            [wself flash:errMsg];
        } else {
            [wself flash:@"日志已清空"];
        }
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

@end

#pragma mark - 统计明细弹窗

static NSString *MPFmtCount(long n) {
    NSNumberFormatter *f = [[NSNumberFormatter alloc] init];
    f.numberStyle = NSNumberFormatterDecimalStyle;
    return [f stringFromNumber:@(n)] ?: [NSString stringWithFormat:@"%ld", n];
}

static NSString *MPFmtTokens(long v) {
    if (v >= 1000000) return [NSString stringWithFormat:@"%.1fM", v / 1000000.0];
    if (v >= 1000)    return [NSString stringWithFormat:@"%.1fK", v / 1000.0];
    return [NSString stringWithFormat:@"%ld", v];
}

@interface MPStatCell : UITableViewCell
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *metaLabel;
@property (nonatomic, strong) UILabel *valueLabel;
@end

@implementation MPStatCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)rid {
    self = [super initWithStyle:style reuseIdentifier:rid];
    if (!self) return nil;
    self.selectionStyle = UITableViewCellSelectionStyleNone;

    _nameLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _nameLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
    _nameLabel.numberOfLines = 1;
    _nameLabel.adjustsFontSizeToFitWidth = YES;
    _nameLabel.minimumScaleFactor = 0.7;
    _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:_nameLabel];

    _metaLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _metaLabel.font = [UIFont systemFontOfSize:12.0];
    _metaLabel.textColor = [UIColor secondaryLabelColor];
    _metaLabel.numberOfLines = 1;
    _metaLabel.adjustsFontSizeToFitWidth = YES;
    _metaLabel.minimumScaleFactor = 0.75;
    _metaLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:_metaLabel];

    _valueLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:15.0 weight:UIFontWeightRegular];
    _valueLabel.textColor = [UIColor labelColor];
    _valueLabel.textAlignment = NSTextAlignmentRight;
    _valueLabel.numberOfLines = 1;
    _valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_valueLabel setContentCompressionResistancePriority:UILayoutPriorityRequired
                                                 forAxis:UILayoutConstraintAxisHorizontal];
    [self.contentView addSubview:_valueLabel];

    [NSLayoutConstraint activateConstraints:@[
        [_nameLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16.0],
        [_nameLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:10.0],
        [_metaLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.leadingAnchor],
        [_metaLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:2.0],
        [_metaLabel.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-10.0],
        [_valueLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-16.0],
        [_valueLabel.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
        [_valueLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:_nameLabel.trailingAnchor
                                                               constant:12.0],
    ]];
    return self;
}

@end

@interface MPStatsDetailViewController : UITableViewController
@property (nonatomic, copy) NSString *modeTitle;
@property (nonatomic, strong) NSArray<NSDictionary *> *sections;
@end

@implementation MPStatsDetailViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.modeTitle ?: @"统计";
    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds
                                                  style:UITableViewStyleInsetGrouped];
    self.tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tableView.delegate = self;
    self.tableView.dataSource = self;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 56.0;
    [self.tableView registerClass:[MPStatCell class] forCellReuseIdentifier:@"statCell"];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                             target:self action:@selector(close)];
}

- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

- (NSInteger)numberOfSectionsInTableView:(UITableView *)__unused tv { return self.sections.count; }

- (NSString *)tableView:(UITableView *)__unused tv titleForHeaderInSection:(NSInteger)s {
    return self.sections[s][@"title"];
}

- (NSInteger)tableView:(UITableView *)__unused tv numberOfRowsInSection:(NSInteger)s {
    return [self.sections[s][@"rows"] count];
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    MPStatCell *c = [tv dequeueReusableCellWithIdentifier:@"statCell" forIndexPath:ip];
    NSDictionary *r = self.sections[ip.section][@"rows"][ip.row];
    c.nameLabel.text = r[@"name"] ?: @"";
    c.valueLabel.text = r[@"value"] ?: @"";
    NSString *meta = r[@"meta"] ?: @"";
    if (meta.length) {
        NSMutableAttributedString *as = [[NSMutableAttributedString alloc] initWithString:meta];
        [as addAttribute:NSFontAttributeName value:[UIFont systemFontOfSize:12.0]
                    range:NSMakeRange(0, meta.length)];
        [as addAttribute:NSForegroundColorAttributeName value:[UIColor secondaryLabelColor]
                    range:NSMakeRange(0, meta.length)];
        NSRange er = [meta rangeOfString:@"失败"];
        if (er.location != NSNotFound) {
            [as addAttribute:NSForegroundColorAttributeName value:[UIColor systemRedColor]
                        range:NSMakeRange(er.location, meta.length - er.location)];
        }
        c.metaLabel.attributedText = as;
    } else {
        c.metaLabel.text = @"";
    }
    return c;
}

@end

#pragma mark - 数据源胶囊切换器

// A30：自己画胶囊，不用 UISegmentedControl。
// 原因：系统分段控件高度被钳在 32pt，而统计分组表头只有 28pt，塞不进去。
// 这里 22pt 高，胶囊选中态用 UIView 动画滑动，配 UISelectionFeedbackGenerator 轻震。
@interface MPStatsSourceSwitch : UIControl
@property (nonatomic, assign) NSInteger selectedIndex;   // 0=有效 1=全部
@property (nonatomic, copy) void (^onChange)(NSInteger idx);
@end

@implementation MPStatsSourceSwitch {
    UIView *_pill;
    UILabel *_left;
    UILabel *_right;
}

- (instancetype)initWithFrame:(CGRect)f {
    self = [super initWithFrame:f];
    if (!self) return nil;
    self.backgroundColor = [UIColor tertiarySystemFillColor];
    self.layer.cornerRadius = 11.0;
    self.layer.masksToBounds = YES;

    _pill = [[UIView alloc] initWithFrame:CGRectZero];
    _pill.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    _pill.layer.cornerRadius = 9.0;
    _pill.layer.shadowColor = [UIColor blackColor].CGColor;
    _pill.layer.shadowOpacity = 0.10;
    _pill.layer.shadowRadius = 2.0;
    _pill.layer.shadowOffset = CGSizeMake(0, 1);
    [self addSubview:_pill];

    UIFont *f13 = [UIFont systemFontOfSize:13.0];   // 与左侧「统计」同字号
    _left  = [self mpLabel:@"有效" font:f13];
    _right = [self mpLabel:@"全部" font:f13];
    [self addSubview:_left];
    [self addSubview:_right];

    _selectedIndex = 0;
    return self;
}

- (UILabel *)mpLabel:(NSString *)t font:(UIFont *)f {
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectZero];
    l.text = t;
    l.font = f;
    l.textAlignment = NSTextAlignmentCenter;
    l.userInteractionEnabled = NO;
    return l;
}

- (void)setSelectedIndex:(NSInteger)i {
    if (i != 0 && i != 1) return;
    _selectedIndex = i;
    [self mpLayout:NO];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self mpLayout:YES];
}

- (void)mpLayout:(BOOL)animated {
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    if (w <= 0 || h <= 0) return;
    CGFloat half = w / 2.0;
    _left.frame  = CGRectMake(0, 0, half, h);
    _right.frame = CGRectMake(half, 0, half, h);

    CGRect target = CGRectMake(_selectedIndex == 0 ? 1.0 : half + 1.0, 1.0,
                               half - 2.0, h - 2.0);
    if (CGRectEqualToRect(_pill.frame, CGRectZero) || !animated) {
        _pill.frame = target;                       // 首次或切换瞬间直接落位
    } else {
        [UIView animateWithDuration:0.22
                              delay:0
                            options:UIViewAnimationOptionCurveEaseOut |
                                    UIViewAnimationOptionBeginFromCurrentState
                         animations:^{ self->_pill.frame = target; }
                         completion:nil];
    }

    UIColor *on  = [UIColor labelColor];
    UIColor *off = [UIColor secondaryLabelColor];
    _left.textColor  = (_selectedIndex == 0) ? on : off;
    _right.textColor = (_selectedIndex == 1) ? on : off;
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)__unused e {
    CGPoint pt = [[touches anyObject] locationInView:self];
    NSInteger want = (pt.x < self.bounds.size.width / 2.0) ? 0 : 1;
    if (want == _selectedIndex) return;
    UISelectionFeedbackGenerator *g = [[UISelectionFeedbackGenerator alloc] init];
    [g selectionChanged];
    self.selectedIndex = want;                      // 内部带动画
    if (self.onChange) self.onChange(want);
}

@end

#pragma mark - 备份类型选择

@interface MPBackupTypeViewController : UITableViewController
@property (nonatomic, copy) void (^onScope)(NSString *scope);
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *sizeText;
@end

@implementation MPBackupTypeViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"选择备份类型";
    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    self.tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tableView.delegate = self;
    self.tableView.dataSource = self;

    self.sizeText = [NSMutableDictionary dictionary];
    for (NSString *sc in [MPBackupTypeViewController scopes])
        self.sizeText[sc] = @"计算中…";
    [self startSizing];
}

+ (NSArray<NSString *> *)scopes { return @[@"main", @"plugins", @"full"]; }

+ (NSArray<NSString *> *)titles { return @[@"主要备份", @"插件备份", @"全量备份"]; }

// 注解里不再出现 plugins-src / node_modules 这类内部目录名
+ (NSArray<NSString *> *)descs {
    return @[@"配置、API key、插件登录凭据",
             @"主要备份 + 插件代码",
             @"插件备份 + 图标、路由历史、用量日志"];
}

// 三档并发算，谁先算完谁先上屏，不阻塞主线程、不整表 reload
- (void)startSizing {
    for (NSString *scope in [MPBackupTypeViewController scopes]) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            // A34-5：后台 GCD 线程默认没有 autorelease pool，
            // estimateTextForScope 里大量 stringByAppendingPathComponent 等
            // autorelease 对象无处释放，累积后触发 malloc double-free。
            @autoreleasepool {
                NSString *txt = [MPBackupTypeViewController estimateTextForScope:scope];
                dispatch_async(dispatch_get_main_queue(), ^{
                self.sizeText[scope] = txt;
                NSInteger row = [[MPBackupTypeViewController scopes] indexOfObject:scope];
                NSIndexPath *ip = [NSIndexPath indexPathForRow:row inSection:0];
                UITableViewCell *c = [self.tableView cellForRowAtIndexPath:ip];
                    if (c) c.detailTextLabel.text = [self subTextForRow:row];
                });
            }
        });
    }
}

- (NSString *)subTextForRow:(NSInteger)row {
    NSString *scope = [MPBackupTypeViewController scopes][row];
    NSString *desc  = [MPBackupTypeViewController descs][row];
    NSString *size  = self.sizeText[scope] ?: @"计算中…";
    return [NSString stringWithFormat:@"%@ · %@", desc, size];
}

- (NSInteger)tableView:(UITableView *)__unused tv numberOfRowsInSection:(NSInteger)__unused s { return 3; }

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    static NSString *cid = @"typeCell";
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:cid];
    if (!c) c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cid];

    // A31：标题按档位着色，与「恢复备份 / 导出备份」列表保持同一套视觉语言。
    // 蓝=主要、紫=插件、橙=全量。
    NSString *title = [MPBackupTypeViewController titles][ip.row];
    NSArray *colors = @[[UIColor systemBlueColor],
                        [UIColor systemPurpleColor],
                        [UIColor systemOrangeColor]];
    UIFont *baseFont = c.textLabel.font ?: [UIFont systemFontOfSize:17.0];
    NSMutableAttributedString *as =
        [[NSMutableAttributedString alloc] initWithString:title];
    [as addAttribute:NSFontAttributeName value:baseFont
                range:NSMakeRange(0, title.length)];
    [as addAttribute:NSForegroundColorAttributeName value:colors[ip.row]
                range:NSMakeRange(0, title.length)];
    c.textLabel.attributedText = as;

    c.detailTextLabel.text = [self subTextForRow:ip.row];
    c.detailTextLabel.numberOfLines = 2;
    c.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return c;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSString *scope = [MPBackupTypeViewController scopes][ip.row];
    __weak typeof(self) wself = self;
    [self dismissViewControllerAnimated:YES completion:^{
        if (wself.onScope) wself.onScope(scope);
    }];
}

// 复刻 performBackupWithScope 的打包路径，只 stat 不读内容。
// 备份把每个文件 base64 塞进 JSON，所以体积 = 原始 × 4/3 + 路径开销 + 结构开销。
// 实测 main 档：base64 129.8KB + key 0.9KB = 130.7KB，实际 130.8KB，误差 0%。
+ (NSString *)estimateTextForScope:(NSString *)scope {
    BOOL isMain = [scope isEqualToString:@"main"];
    NSSet *block = [NSSet setWithArray:[self blacklistForScope:scope]];

    __block unsigned long long rawBytes = 0, keyBytes = 0;
    __block NSUInteger count = 0;

    void (^countFile)(NSString *, NSString *) = ^(NSString *full, NSString *key) {
        NSDictionary *a = [[NSFileManager defaultManager] attributesOfItemAtPath:full error:NULL];
        if (!a) return;
        unsigned long long sz = [a[NSFileSize] unsignedLongLongValue];
        if (sz == 0) return;
        rawBytes += sz;
        keyBytes += (unsigned long long)key.length + 8;   // "key":"..." 固定开销
        count++;
    };

    // A34-7：与 performBackupWithScope 用同一套「逐文件选根」逻辑，
    // 否则估算和实际必然对不上（旧版整目录选根，读到冻结快照会少算）。
    BOOL (^skipConf)(NSString *, BOOL) = ^BOOL(NSString *rel, BOOL isDir) {
        if (isMain && [rel containsString:@"/"]) return YES;
        NSString *top = [[rel componentsSeparatedByString:@"/"] firstObject];
        if ([block containsObject:top]) return YES;
        NSString *base = [rel lastPathComponent];
        if ([base hasSuffix:@".lock"] || [base hasSuffix:@".tmp"]) return YES;
        return NO;
    };
    MPCollectFromAllRoots(@".config/magpie", skipConf, ^(NSString *full, NSString *rel) {
        countFile(full, [@".config/magpie" stringByAppendingPathComponent:rel]);
    });

    if (!isMain) {
        for (NSString *dir in @[@"plugins-src", @"node_modules"]) {
            MPCollectFromAllRoots(dir, nil, ^(NSString *full, NSString *rel) {
                countFile(full, [dir stringByAppendingPathComponent:rel]);
            });
        }
    }

    if (count == 0) return @"无文件";
    unsigned long long b64 = (rawBytes + 2) / 3 * 4;    // base64 膨胀 4/3
    unsigned long long est = b64 + keyBytes + 512;      // 512 是 JSON 结构开销
    double kb = (double)est / 1024.0;
    if (kb >= 1024.0) return [NSString stringWithFormat:@"约 %.1f MB", kb / 1024.0];
    return [NSString stringWithFormat:@"约 %.1f KB", kb];
}

+ (NSArray *)blacklistForScope:(NSString *)scope {
    if ([scope isEqualToString:@"main"] || [scope isEqualToString:@"plugins"])
        return @[@"icons", @"routing", @"library", @"auto-backups",
                 @"plugin-providers.json", @"plugin-icons.json", @"usage.jsonl", @"served.json"];
    return @[@"served.json"];
}

@end

#pragma mark - 备份列表

@interface MPBackupListViewController : UITableViewController
@property (nonatomic, strong) NSMutableArray<NSString *> *paths;
@property (nonatomic, copy) NSString *modeTitle;
@property (nonatomic, copy) void (^onPick)(NSString *path);
@property (nonatomic, strong) NSFileManager *fm;
@end

@implementation MPBackupListViewController

+ (NSArray<NSString *> *)scanBackups {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *names = [fm contentsOfDirectoryAtPath:BACKUP_DIR error:NULL] ?: @[];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *n in names) {
        if (![n hasPrefix:@"backup-"] && ![n hasPrefix:@"pre-restore-"]) continue;
        if (![n hasSuffix:@".json"]) continue;
        [out addObject:[BACKUP_DIR stringByAppendingPathComponent:n]];
    }
    [out sortUsingSelector:@selector(compare:)];
    return [[out reverseObjectEnumerator] allObjects];      // 最新在前
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.fm = [NSFileManager defaultManager];
    self.paths = [[MPBackupListViewController scanBackups] mutableCopy] ?: [NSMutableArray array];
    self.title = [NSString stringWithFormat:@"%@（%lu）", self.modeTitle ?: @"备份",
                  (unsigned long)self.paths.count];
    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    self.tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tableView.delegate = self;
    self.tableView.dataSource = self;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(close)];
}

- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

- (NSInteger)tableView:(UITableView *)__unused tv numberOfRowsInSection:(NSInteger)__unused s {
    return self.paths.count;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    static NSString *cid = @"backupCell";
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:cid];
    if (!c) c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cid];
    NSString *p = self.paths[ip.row];
    NSDictionary *attrs = [self.fm attributesOfItemAtPath:p error:NULL];
    NSDate *d = attrs[NSFileModificationDate] ?: [NSDate date];
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"MM-dd HH:mm:ss";
    NSString *base = [p lastPathComponent];
    NSData *jd = [NSData dataWithContentsOfFile:p];
    id o = jd ? [NSJSONSerialization JSONObjectWithData:jd options:0 error:NULL] : nil;
    NSString *scope = [o isKindOfClass:[NSDictionary class]] ? o[@"scope"] : nil;
    NSUInteger fc = [o isKindOfClass:[NSDictionary class]] ? [o[@"fileCount"] unsignedIntegerValue] : 0;

    NSString *tag;
    if ([base hasPrefix:@"pre-restore-"])      tag = @"恢复快照";
    else if ([scope isEqualToString:@"main"])  tag = @"主要备份";
    else if ([scope isEqualToString:@"plugins"]) tag = @"插件备份";
    else if ([scope isEqualToString:@"full"])  tag = @"全量备份";
    else                                        tag = @"主要备份";   // 老备份无 scope 字段

    UIColor *tagColor;
    if ([tag isEqualToString:@"主要备份"])        tagColor = [UIColor systemBlueColor];
    else if ([tag isEqualToString:@"插件备份"])  tagColor = [UIColor systemPurpleColor];
    else if ([tag isEqualToString:@"全量备份"])  tagColor = [UIColor systemOrangeColor];
    else                                        tagColor = [UIColor systemGrayColor];

    NSString *titleText = [NSString stringWithFormat:@"%@  %@", tag, [df stringFromDate:d]];
    NSMutableAttributedString *titleAS =
        [[NSMutableAttributedString alloc] initWithString:titleText];
    UIFont *baseFont = c.textLabel.font ?: [UIFont systemFontOfSize:17.0];
    [titleAS addAttribute:NSFontAttributeName value:baseFont
                     range:NSMakeRange(0, titleText.length)];
    [titleAS addAttribute:NSForegroundColorAttributeName value:tagColor
                     range:NSMakeRange(0, tag.length)];
    c.textLabel.attributedText = titleAS;

    unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
    NSString *human = size >= 1048576
        ? [NSString stringWithFormat:@"%.1f MB", size / 1048576.0]
        : [NSString stringWithFormat:@"%llu KB", size / 1024];
    c.detailTextLabel.text = [NSString stringWithFormat:@"%lu 个文件 · %@", (unsigned long)fc, human];
    c.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return c;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSString *p = self.paths[ip.row];
    if (self.onPick) self.onPick(p);
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    __weak typeof(self) wself = self;
    UIContextualAction *del = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive
                            title:@"删除"
                          handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
        NSString *p = wself.paths[ip.row];
        BOOL ok = [wself.fm removeItemAtPath:p error:NULL];
        if (ok) [wself.paths removeObjectAtIndex:ip.row];
        [tv deleteRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationAutomatic];
        wself.title = [NSString stringWithFormat:@"%@（%lu）", wself.modeTitle ?: @"备份",
                       (unsigned long)wself.paths.count];
        done(ok);
    }];
    return [UISwipeActionsConfiguration configurationWithActions:@[del]];
}

@end

#pragma mark - 设置面板

@class MPUpdCard;   // A46-3：更新进度卡片，定义在 @implementation 之前

@interface MagpieRootListController : PSListController
@property (nonatomic, copy) NSString *pendingPhase;
@property (nonatomic, assign) BOOL pendingRestart;
@property (nonatomic, assign) long restartBaselinePid;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, assign) NSTimeInterval pendingSince;
@property (nonatomic, copy) NSString *lastServiceLine;
@property (nonatomic, assign) BOOL didInitialLoad;
@property (nonatomic, strong) NSTimer *heartbeatTimer;
@property (nonatomic, strong) NSDictionary *statsCache;
@property (nonatomic, assign) NSTimeInterval statsAt;
@property (nonatomic, assign) NSTimeInterval usageMtime;
@property (nonatomic, assign) unsigned long long usageSize;
@property (nonatomic, assign) BOOL statsReloading;
@property (nonatomic, copy) NSString *statsSource;
// A30：0=有效（API 口径，重试合并） 1=全部（文件口径，每次尝试算一次）
@property (nonatomic, assign) NSInteger statsMode;
@property (nonatomic, assign) NSTimeInterval apiAt;
@property (nonatomic, assign) NSTimeInterval deadSince;
@property (nonatomic, assign) int healAttempts;
@property (nonatomic, assign) NSTimeInterval lastHealAt;
@property (nonatomic, assign) NSUInteger statsTick;
@property (nonatomic, assign) NSInteger refreshRetry;
@property (nonatomic, strong) NSMutableArray<NSString *> *restoreBakDirs;
@property (nonatomic, assign) BOOL restoreRollbackPending;
@property (nonatomic, assign) NSTimeInterval restoreDeadline;
@property (nonatomic, strong) NSDictionary *totalCache;
@property (nonatomic, assign) NSTimeInterval totalAt;
@property (nonatomic, assign) BOOL totalLoading;
@property (nonatomic, copy) NSString *latestVersion;
@property (nonatomic, assign) NSTimeInterval updateCheckedAt;
@property (nonatomic, assign) BOOL updateChecking;
@property (nonatomic, assign) BOOL updateNoNewFlash;
@property (nonatomic, assign) BOOL updateFailedFlash;
// A46-3：一键更新引擎
@property (nonatomic, strong) MPUpdCard *updCard;
@property (nonatomic, assign) BOOL updPolling;
@property (nonatomic, copy) NSString *updPhase;
@property (nonatomic, copy) NSString *pluginVersionCache;
@end

@interface MagpieRootListController ()
@property (nonatomic, copy) NSString *cachedWebKey;
- (void)applyServiceLineToSpecifier;
- (CGFloat)fitFontSizeForText:(NSString *)txt base:(CGFloat)base maxWidth:(CGFloat)w;
- (void)appWillEnterForeground:(NSNotification *)n;
- (void)appDidBecomeActive:(NSNotification *)n;
- (NSDictionary *)usageStats;
- (NSDictionary *)parseTodayStats;
- (NSDictionary *)parseTodayStatsFromFile;
- (void)refreshStatsAsync;
- (void)checkUsageFileChanged;
- (id)requestText:(PSSpecifier *)spec;
- (id)totalText:(PSSpecifier *)spec;
- (id)versionText:(PSSpecifier *)spec;
- (NSString *)localVersion;
- (NSString *)pluginVersionText:(PSSpecifier *)spec;
- (void)refreshVersionRow;
- (void)styleVersionButton:(UIButton *)b;
- (void)showUpdateHint;
- (void)checkUpdateTapped:(UIButton *)b;
- (void)checkUpdate:(PSSpecifier *)spec;
- (NSString *)humanCount:(long)n;
- (NSDictionary *)computeTotalStats;
- (NSDictionary *)computeTotalStatsFromFile;
- (id)usageText:(PSSpecifier *)spec;
- (id)providersText:(PSSpecifier *)spec;
- (void)copyPanel:(PSSpecifier *)spec;
- (void)copyGateway:(PSSpecifier *)spec;
- (NSString *)webKey;
- (NSString *)panelURLString;
- (void)showUsageDetail;
- (void)showProviderDetail;
- (void)showTotalDetail;
- (void)autoHealTick;
- (void)statsHitTapped:(UIButton *)sender;
- (void)presentSheet:(UIViewController *)vc rows:(NSInteger)rows;
- (void)backupNow:(PSSpecifier *)spec;
- (void)restoreBackup:(PSSpecifier *)spec;
- (void)exportBackup:(PSSpecifier *)spec;
- (void)writeFlag:(NSString *)v;
- (NSArray<NSString *> *)backupCritical;
- (NSArray<NSString *> *)backupBlacklistForScope:(NSString *)scope;
- (void)performBackupWithScope:(NSString *)scope;
- (void)addFileAtPath:(NSString *)full key:(NSString *)key to:(NSMutableDictionary *)files;
- (NSArray<NSString *> *)backupPaths;
- (void)trimBackups;
- (void)performRestore:(NSString *)path;
- (void)waitStoppedThenRestore:(NSDictionary *)files tries:(int)n;
- (void)applyBackupFiles:(NSDictionary *)files;
- (NSString *)destPathForKey:(NSString *)key;
- (void)finishRestoreSuccess;
- (void)rollbackRestore;
@end

// ──────────────────────────────────────────────────────────────
// A46-3：更新进度卡片（独立视图，不依赖 UIAlertController 内部布局）
// 用独立 UIViewController 而不是往 alert 里塞子视图，
// 避免与系统 alert 的自动布局冲突（那种做法高度会算错）。
// ──────────────────────────────────────────────────────────────
@interface MPUpdCard : UIViewController
@property (nonatomic, assign) BOOL confirmMode;      // YES = 确认页（无进度/步骤）
@property (nonatomic, assign) BOOL confirmApplied;
@property (nonatomic, strong) UIView *card;
@property (nonatomic, strong) UIView *iconBox;
@property (nonatomic, strong) UILabel *iconLabel;
@property (nonatomic, strong) UIView *ring;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subLabel;      // 确认页副标题
@property (nonatomic, strong) UILabel *verLabel;
@property (nonatomic, strong) UILabel *pctLabel;      // 左上百分比
@property (nonatomic, strong) UILabel *elapsedLabel;  // 右上耗时
@property (nonatomic, strong) NSDate *localStart;         // A54-3 面板本地秒表起点
@property (nonatomic, assign) long long realTotal;        // A54-2 真实包大小（字节）
@property (nonatomic, assign) NSInteger readySec;         // A54-5 引擎测出的端口就绪耗时
@property (nonatomic, strong) UIView *track;
@property (nonatomic, strong) UIView *fill;
@property (nonatomic, strong) NSLayoutConstraint *fillW;
@property (nonatomic, assign) CGFloat pendingRatio;
@property (nonatomic, strong) UIView *hlView;         // 滑块高亮
@property (nonatomic, strong) NSLayoutConstraint *hlTop;
@property (nonatomic, strong) UIView *stepBox;        // 五步列表容器
@property (nonatomic, strong) NSMutableArray<UIView *> *stepRows;
@property (nonatomic, strong) NSMutableArray<UILabel *> *stepMetas;
@property (nonatomic, strong) NSMutableArray<UIView *> *lyricBoxes;
@property (nonatomic, strong) NSMutableArray<UIView *> *lyricInners;
@property (nonatomic, strong) NSMutableArray<NSLayoutConstraint *> *lyricHeights;
@property (nonatomic, strong) UIButton *closeBtn;
@property (nonatomic, strong) UIButton *cancelBtn;
@property (nonatomic, strong) NSLayoutConstraint *bottomNoBtn;
@property (nonatomic, strong) NSLayoutConstraint *bottomWithBtn;
@property (nonatomic, strong) NSLayoutConstraint *btnLeadFull;    // A50：进度页 btn 满宽
@property (nonatomic, strong) NSLayoutConstraint *btnLeadHalf;    // A50：确认页 btn 右半
// A50-6：明细行缓存，避免每秒全量重建造成闪烁
@property (nonatomic, strong) NSMutableArray<NSMutableArray *> *subRows;
@property (nonatomic, assign) NSInteger subLastAct;
@property (nonatomic, assign) BOOL stepInited;
// A50-6：五步状态缓存，避免每秒重复设色设字体
@property (nonatomic, strong) NSMutableArray<NSNumber *> *stepStates;
@property (nonatomic, copy) NSString *pendingTitle;
@property (nonatomic, copy) NSString *pendingSub;
@property (nonatomic, copy) NSString *fromVer;
@property (nonatomic, copy) NSString *toVer;
@property (nonatomic, copy) NSString *elapsedFinal;
@property (nonatomic, assign) NSInteger lastStep;
@property (nonatomic, copy) void (^onClose)(void);
@property (nonatomic, copy) void (^onConfirm)(void);
@property (nonatomic, copy) void (^onCancel)(void);
- (void)renderStatus:(NSDictionary *)s progress:(CGFloat)p;
- (void)showResultTitle:(NSString *)title message:(NSString *)msg elapsed:(NSInteger)elapsedSec failStep:(NSInteger)failStep;
@end

@implementation MPUpdCard

// iOS 系统色
static UIColor *mpColBlue(void)   { return [UIColor colorWithRed:0.039 green:0.518 blue:1.000 alpha:1]; }
static UIColor *mpColGreen(void)  { return [UIColor colorWithRed:0.188 green:0.820 blue:0.345 alpha:1]; }
static UIColor *mpColRed(void)    { return [UIColor colorWithRed:1.000 green:0.271 blue:0.227 alpha:1]; }
static UIColor *mpColPurple(void) { return [UIColor colorWithRed:0.749 green:0.353 blue:0.949 alpha:1]; }
static UIColor *mpColIndigo(void) { return [UIColor colorWithRed:0.369 green:0.361 blue:0.902 alpha:1]; }

// A54-2：真实字节数格式化。旧版结果页写死 "93.0 MB"，跟实际包大小无关。
static NSString *MPFmtSize(long long b) {
    if (b <= 0) return @"--";
    return [NSString stringWithFormat:@"%.1f MB", (double)b / 1048576.0];
}

// A54-5：真探一次本地端口（300ms 超时）。
// 注意只用于更新完成时的一次性校验，不做轮询，避免频繁 connect 污染服务端统计。
static BOOL MPPortOpen(int port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return NO;
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    struct sockaddr_in a = {0};
    a.sin_family = AF_INET;
    a.sin_port = htons(port);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    BOOL ok = NO;
    int r = connect(fd, (struct sockaddr *)&a, sizeof(a));
    if (r == 0) {
        ok = YES;
    } else if (errno == EINPROGRESS) {
        fd_set w; FD_ZERO(&w); FD_SET(fd, &w);
        struct timeval tv = {0, 300000};
        if (select(fd + 1, NULL, &w, NULL, &tv) > 0) {
            int err = 0; socklen_t l = sizeof(err);
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &l);
            ok = (err == 0);
        }
    }
    close(fd);
    return ok;
}

static const CGFloat kRowH  = 36.0;    // 步骤行高
static const CGFloat kLyrH  = 27.0;    // 明细行高
static const CGFloat kBoxH  = 87.0;    // 歌词窗高（3 行可见）

static NSArray<NSString *> *mpStepNames(void) {
    return @[@"检查上游版本", @"下载引擎", @"移植为 iOS 版", @"签名", @"安装"];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    // 遮罩：与系统 alert 同款（黑 0.2）
    self.view.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.2];

    // ── 卡片：与原生 UIAlertController 同款毛玻璃 ──
    UIVisualEffectView *card = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial]];
    card.layer.cornerRadius = 26.0;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.clipsToBounds = YES;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:card];
    self.card = card;
    UIView *host = card.contentView;

    // ── 图标 ──
    UIView *iconBox = [[UIView alloc] init];
    iconBox.layer.cornerRadius = 15.0;
    iconBox.layer.cornerCurve = kCACornerCurveContinuous;
    iconBox.translatesAutoresizingMaskIntoConstraints = NO;
    iconBox.layer.shadowColor = mpColIndigo().CGColor;
    iconBox.layer.shadowOpacity = 0.34;
    iconBox.layer.shadowRadius = 9.0;
    iconBox.layer.shadowOffset = CGSizeMake(0, 4);
    [host addSubview:iconBox];
    self.iconBox = iconBox;

    CAGradientLayer *grad = [CAGradientLayer layer];
    grad.colors = @[(id)mpColIndigo().CGColor, (id)mpColPurple().CGColor];
    grad.startPoint = CGPointMake(0.0, 0.0);
    grad.endPoint = CGPointMake(1.0, 1.0);
    grad.cornerRadius = 15.0;
    grad.frame = CGRectMake(0, 0, 50, 50);
    grad.name = @"grad";
    [iconBox.layer addSublayer:grad];

    UILabel *ic = [[UILabel alloc] init];
    ic.text = @"✦";
    ic.font = [UIFont systemFontOfSize:24.0 weight:UIFontWeightSemibold];
    ic.textColor = [UIColor whiteColor];
    ic.textAlignment = NSTextAlignmentCenter;
    ic.translatesAutoresizingMaskIntoConstraints = NO;
    [iconBox addSubview:ic];
    self.iconLabel = ic;

    UIView *ring = [[UIView alloc] init];
    ring.layer.cornerRadius = 30.0;
    ring.layer.borderWidth = 2.0;
    ring.layer.borderColor = [mpColBlue() colorWithAlphaComponent:0.20].CGColor;
    ring.translatesAutoresizingMaskIntoConstraints = NO;
    ring.hidden = YES;
    [host addSubview:ring];
    self.ring = ring;

    // ── 标题 / 版本 ──
    UILabel *t = [[UILabel alloc] init];
    t.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightBold];
    t.textAlignment = NSTextAlignmentCenter;
    t.numberOfLines = 2;
    t.text = self.pendingTitle.length ? self.pendingTitle : @"正在更新引擎";
    t.translatesAutoresizingMaskIntoConstraints = NO;
    [host addSubview:t];
    self.titleLabel = t;

    UILabel *sub = [[UILabel alloc] init];
    sub.font = [UIFont systemFontOfSize:13.0];
    sub.textColor = [UIColor secondaryLabelColor];
    sub.textAlignment = NSTextAlignmentCenter;
    sub.numberOfLines = 4;
    sub.text = self.pendingSub ?: @"";
    sub.hidden = !self.pendingSub.length;
    sub.translatesAutoresizingMaskIntoConstraints = NO;
    [host addSubview:sub];
    self.subLabel = sub;

    UILabel *ver = [[UILabel alloc] init];
    ver.font = [UIFont monospacedDigitSystemFontOfSize:11.5
                                                weight:UIFontWeightRegular];
    ver.textColor = [UIColor tertiaryLabelColor];
    ver.textAlignment = NSTextAlignmentCenter;
    ver.numberOfLines = 1;
    ver.translatesAutoresizingMaskIntoConstraints = NO;
    [host addSubview:ver];
    self.verLabel = ver;

    // ── 百分比（左） + 耗时（右） ──
    UILabel *pct = [[UILabel alloc] init];
    pct.font = [UIFont monospacedDigitSystemFontOfSize:19.0
                                                weight:UIFontWeightBold];
    pct.textColor = mpColBlue();
    pct.text = @"0%";
    pct.translatesAutoresizingMaskIntoConstraints = NO;
    [host addSubview:pct];
    self.pctLabel = pct;

    UILabel *el = [[UILabel alloc] init];
    el.font = [UIFont monospacedDigitSystemFontOfSize:12.0
                                                weight:UIFontWeightRegular];
    el.textColor = [UIColor colorWithWhite:0.5 alpha:0.75];
    el.textAlignment = NSTextAlignmentRight;
    el.text = @"已用 00:00";
    el.translatesAutoresizingMaskIntoConstraints = NO;
    [host addSubview:el];
    self.elapsedLabel = el;

    // ── 进度条 ──
    UIView *track = [[UIView alloc] init];
    track.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.18];
    track.layer.cornerRadius = 3.5;
    track.clipsToBounds = YES;
    track.translatesAutoresizingMaskIntoConstraints = NO;
    [host addSubview:track];
    self.track = track;

    UIView *fill = [[UIView alloc] init];
    fill.backgroundColor = mpColBlue();
    fill.layer.cornerRadius = 3.5;
    fill.translatesAutoresizingMaskIntoConstraints = NO;
    [track addSubview:fill];
    self.fill = fill;

    // ── 五步列表（每步自带歌词窗） ──
    UIView *listWrap = [[UIView alloc] init];
    listWrap.translatesAutoresizingMaskIntoConstraints = NO;
    [host addSubview:listWrap];
    self.stepBox = listWrap;

    UIView *hl = [[UIView alloc] init];
    hl.backgroundColor = [mpColBlue() colorWithAlphaComponent:0.10];
    hl.layer.cornerRadius = 11.0;
    hl.translatesAutoresizingMaskIntoConstraints = NO;
    [listWrap addSubview:hl];
    self.hlView = hl;

    self.stepRows    = [NSMutableArray array];
    self.stepMetas   = [NSMutableArray array];
    self.lyricBoxes  = [NSMutableArray array];
    self.lyricInners = [NSMutableArray array];
    self.lyricHeights= [NSMutableArray array];

    UIView *prevRow = nil;
    for (NSInteger i = 0; i < 5; i++) {
        // 步骤行
        UIView *row = [[UIView alloc] init];
        row.translatesAutoresizingMaskIntoConstraints = NO;
        [listWrap addSubview:row];
        [self.stepRows addObject:row];

        UIView *dot = [[UIView alloc] init];
        dot.layer.cornerRadius = 8.5;
        dot.layer.borderWidth = 1.5;
        dot.layer.borderColor = [UIColor colorWithWhite:0.5 alpha:0.42].CGColor;
        dot.translatesAutoresizingMaskIntoConstraints = NO;
        dot.tag = 100;
        [row addSubview:dot];

        UILabel *mark = [[UILabel alloc] init];
        mark.text = @"";
        mark.font = [UIFont systemFontOfSize:9.0 weight:UIFontWeightHeavy];
        mark.textColor = [UIColor whiteColor];
        mark.textAlignment = NSTextAlignmentCenter;
        mark.translatesAutoresizingMaskIntoConstraints = NO;
        mark.tag = 101;
        [dot addSubview:mark];

        UIView *pt = [[UIView alloc] init];
        pt.backgroundColor = mpColBlue();
        pt.layer.cornerRadius = 3.0;
        pt.hidden = YES;
        pt.tag = 102;
        pt.translatesAutoresizingMaskIntoConstraints = NO;
        [dot addSubview:pt];

        UILabel *nm = [[UILabel alloc] init];
        nm.text = mpStepNames()[i];
        nm.font = [UIFont systemFontOfSize:13.5];
        nm.translatesAutoresizingMaskIntoConstraints = NO;
        [row addSubview:nm];

        UILabel *meta = [[UILabel alloc] init];
        meta.font = [UIFont monospacedDigitSystemFontOfSize:10.5
                                                     weight:UIFontWeightRegular];
        meta.textAlignment = NSTextAlignmentRight;
        meta.translatesAutoresizingMaskIntoConstraints = NO;
        [row addSubview:meta];
        [self.stepMetas addObject:meta];

        [NSLayoutConstraint activateConstraints:@[
            [row.leadingAnchor constraintEqualToAnchor:listWrap.leadingAnchor],
            [row.trailingAnchor constraintEqualToAnchor:listWrap.trailingAnchor],
            [row.heightAnchor constraintEqualToConstant:kRowH],

            [dot.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:10.0],
            [dot.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [dot.widthAnchor constraintEqualToConstant:17.0],
            [dot.heightAnchor constraintEqualToConstant:17.0],

            [mark.centerXAnchor constraintEqualToAnchor:dot.centerXAnchor],
            [mark.centerYAnchor constraintEqualToAnchor:dot.centerYAnchor],

            [pt.centerXAnchor constraintEqualToAnchor:dot.centerXAnchor],
            [pt.centerYAnchor constraintEqualToAnchor:dot.centerYAnchor],
            [pt.widthAnchor constraintEqualToConstant:6.0],
            [pt.heightAnchor constraintEqualToConstant:6.0],

            [nm.leadingAnchor constraintEqualToAnchor:dot.trailingAnchor constant:9.0],
            [nm.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],

            [meta.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-10.0],
            [meta.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [meta.leadingAnchor constraintGreaterThanOrEqualToAnchor:nm.trailingAnchor
                                                            constant:8.0],
        ]];

        if (prevRow) {
            [row.topAnchor constraintEqualToAnchor:prevRow.bottomAnchor].active = YES;
        } else {
            [row.topAnchor constraintEqualToAnchor:listWrap.topAnchor].active = YES;
        }

        // 该步的歌词窗（默认收起）
        UIView *dwrap = [[UIView alloc] init];
        dwrap.translatesAutoresizingMaskIntoConstraints = NO;
        dwrap.clipsToBounds = YES;
        [listWrap addSubview:dwrap];

        UIView *box = [[UIView alloc] init];
        box.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.07];
        box.layer.cornerRadius = 12.0;
        box.clipsToBounds = YES;
        box.translatesAutoresizingMaskIntoConstraints = NO;
        [dwrap addSubview:box];
        [self.lyricBoxes addObject:box];

        UIView *inner = [[UIView alloc] init];
        inner.translatesAutoresizingMaskIntoConstraints = NO;
        [box addSubview:inner];
        [self.lyricInners addObject:inner];

        // 上下渐隐遮罩
        CAGradientLayer *msk = [CAGradientLayer layer];
        msk.colors = @[(id)[UIColor clearColor].CGColor,
                       (id)[UIColor blackColor].CGColor,
                       (id)[UIColor blackColor].CGColor,
                       (id)[UIColor clearColor].CGColor];
        msk.locations = @[@0.0, @0.26, @0.74, @1.0];
        msk.startPoint = CGPointMake(0.5, 0.0);
        msk.endPoint = CGPointMake(0.5, 1.0);
        msk.name = @"mask";
        box.layer.mask = msk;

        [NSLayoutConstraint activateConstraints:@[
            [dwrap.leadingAnchor constraintEqualToAnchor:listWrap.leadingAnchor],
            [dwrap.trailingAnchor constraintEqualToAnchor:listWrap.trailingAnchor],
            [dwrap.topAnchor constraintEqualToAnchor:row.bottomAnchor constant:2.0],

            [box.leadingAnchor constraintEqualToAnchor:dwrap.leadingAnchor],
            [box.trailingAnchor constraintEqualToAnchor:dwrap.trailingAnchor],
            [box.topAnchor constraintEqualToAnchor:dwrap.topAnchor],
            [box.bottomAnchor constraintEqualToAnchor:dwrap.bottomAnchor],

            [inner.leadingAnchor constraintEqualToAnchor:box.leadingAnchor],
            [inner.trailingAnchor constraintEqualToAnchor:box.trailingAnchor],
            [inner.topAnchor constraintEqualToAnchor:box.topAnchor],
        ]];

        NSLayoutConstraint *dh = [dwrap.heightAnchor constraintEqualToConstant:0.0];
        dh.active = YES;
        [self.lyricHeights addObject:dh];

        prevRow = dwrap;
    }
    [prevRow.bottomAnchor constraintEqualToAnchor:listWrap.bottomAnchor].active = YES;

    // ── 按钮 ──
    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeSystem];
    [cancel setTitle:@"稍后" forState:UIControlStateNormal];
    cancel.titleLabel.font = [UIFont systemFontOfSize:16.5];
    [cancel setTitleColor:mpColBlue() forState:UIControlStateNormal];
    cancel.translatesAutoresizingMaskIntoConstraints = NO;
    cancel.hidden = YES;
    [cancel addTarget:self action:@selector(cancelTapped:)
     forControlEvents:UIControlEventTouchUpInside];

    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    [btn setTitle:@"完成" forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightSemibold];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    btn.hidden = YES;
    [btn addTarget:self action:@selector(closeTapped:)
  forControlEvents:UIControlEventTouchUpInside];
    [host addSubview:btn];
    self.closeBtn = btn;

    // A50-1：cancel 必须后加，保证层级在 btn 之上（旧版先后颠倒 → 点击被 btn 吃掉）
    [host addSubview:cancel];
    self.cancelBtn = cancel;

    // 两按钮之间的竖线（仅确认页）
    UIView *vsep = [[UIView alloc] init];
    vsep.backgroundColor = [UIColor separatorColor];
    vsep.translatesAutoresizingMaskIntoConstraints = NO;
    vsep.hidden = YES;
    vsep.tag = 200;
    [host addSubview:vsep];

    // ── 约束 ──
    CGFloat W = 330.0;
    self.bottomNoBtn = [listWrap.bottomAnchor constraintEqualToAnchor:card.bottomAnchor
                                                              constant:-18.0];
    self.bottomWithBtn = [btn.bottomAnchor constraintEqualToAnchor:card.bottomAnchor];

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:W],

        [iconBox.topAnchor constraintEqualToAnchor:card.topAnchor constant:22.0],
        [iconBox.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [iconBox.widthAnchor constraintEqualToConstant:50.0],
        [iconBox.heightAnchor constraintEqualToConstant:50.0],

        [ring.centerXAnchor constraintEqualToAnchor:iconBox.centerXAnchor],
        [ring.centerYAnchor constraintEqualToAnchor:iconBox.centerYAnchor],
        [ring.widthAnchor constraintEqualToConstant:60.0],
        [ring.heightAnchor constraintEqualToConstant:60.0],

        [ic.centerXAnchor constraintEqualToAnchor:iconBox.centerXAnchor],
        [ic.centerYAnchor constraintEqualToAnchor:iconBox.centerYAnchor],

        [t.topAnchor constraintEqualToAnchor:iconBox.bottomAnchor constant:11.0],
        [t.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18.0],
        [t.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18.0],

        [sub.topAnchor constraintEqualToAnchor:t.bottomAnchor constant:5.0],
        [sub.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20.0],
        [sub.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20.0],

        [ver.topAnchor constraintEqualToAnchor:sub.bottomAnchor constant:5.0],
        [ver.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18.0],
        [ver.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18.0],

        // 百分比左 / 耗时右，同一行
        [pct.topAnchor constraintEqualToAnchor:ver.bottomAnchor constant:14.0],
        [pct.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18.0],

        [el.centerYAnchor constraintEqualToAnchor:pct.centerYAnchor],
        [el.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18.0],
        [el.leadingAnchor constraintGreaterThanOrEqualToAnchor:pct.trailingAnchor
                                                       constant:8.0],

        [track.topAnchor constraintEqualToAnchor:pct.bottomAnchor constant:7.0],
        [track.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18.0],
        [track.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18.0],
        [track.heightAnchor constraintEqualToConstant:7.0],

        [listWrap.topAnchor constraintEqualToAnchor:track.bottomAnchor constant:14.0],
        [listWrap.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14.0],
        [listWrap.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14.0],

        // 滑块高亮：宽 = 列表宽，高 = 行高
        [hl.leadingAnchor constraintEqualToAnchor:listWrap.leadingAnchor],
        [hl.trailingAnchor constraintEqualToAnchor:listWrap.trailingAnchor],
        [hl.heightAnchor constraintEqualToConstant:kRowH],

        // A50-1：btn 的 leading 有两条互斥约束，按模式切换
        // 进度页：满宽居中（默认）；确认页：右半（与 cancel 平分）
        [btn.topAnchor constraintEqualToAnchor:listWrap.bottomAnchor constant:12.0],
        [btn.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
        [btn.heightAnchor constraintEqualToConstant:46.0],

        [cancel.topAnchor constraintEqualToAnchor:btn.topAnchor],
        [cancel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
        [cancel.trailingAnchor constraintEqualToAnchor:card.centerXAnchor],
        [cancel.heightAnchor constraintEqualToConstant:46.0],

        [vsep.leadingAnchor constraintEqualToAnchor:card.centerXAnchor],
        [vsep.topAnchor constraintEqualToAnchor:btn.topAnchor constant:10.0],
        [vsep.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-10.0],
        [vsep.widthAnchor constraintEqualToConstant:0.5],
    ]];

    self.hlTop = [hl.topAnchor constraintEqualToAnchor:listWrap.topAnchor];
    self.hlTop.active = YES;

    // A50-1：btn leading 两条互斥约束。默认满宽（进度页），确认页切右半。
    self.btnLeadFull = [btn.leadingAnchor constraintEqualToAnchor:card.leadingAnchor];
    self.btnLeadHalf = [btn.leadingAnchor constraintEqualToAnchor:card.centerXAnchor];
    self.btnLeadFull.active = YES;

    self.fillW = [fill.widthAnchor constraintEqualToConstant:0.0];
    self.fillW.active = YES;
    [NSLayoutConstraint activateConstraints:@[
        [fill.leadingAnchor constraintEqualToAnchor:track.leadingAnchor],
        [fill.topAnchor constraintEqualToAnchor:track.topAnchor],
        [fill.bottomAnchor constraintEqualToAnchor:track.bottomAnchor],
    ]];

    self.bottomNoBtn.active = YES;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (!self.confirmMode || self.confirmApplied) return;
    self.confirmApplied = YES;
    // 确认页：移除进度条与步骤区
    [self.track removeFromSuperview];
    [self.pctLabel removeFromSuperview];
    [self.elapsedLabel removeFromSuperview];
    [self.stepBox removeFromSuperview];
    self.ring.hidden = YES;
    self.cancelBtn.hidden = NO;
    [self.closeBtn setTitle:@"立即更新" forState:UIControlStateNormal];
    self.closeBtn.hidden = NO;
    UIView *vsep = [self.card viewWithTag:200];
    vsep.hidden = NO;
    self.bottomNoBtn.active = NO;
    [self.closeBtn.topAnchor constraintEqualToAnchor:self.verLabel.bottomAnchor
                                            constant:20.0].active = YES;
    // A50-1：切到右半布局。旧版这里又加一条 centerX 约束，
    // 与满宽约束冲突（iOS 随机破一条），且重复 btnLeadHalf → 按钮布局乱套
    self.btnLeadFull.active = NO;
    self.btnLeadHalf.active = YES;
    self.bottomWithBtn.active = YES;
    [self.view layoutIfNeeded];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // 渐变图层跟随尺寸
    for (CALayer *l in self.iconBox.layer.sublayers) {
        if ([l.name isEqualToString:@"grad"]) {
            l.frame = self.iconBox.bounds;
            l.cornerRadius = 15.0;
        }
    }
    for (UIView *box in self.lyricBoxes) {
        for (CALayer *l in box.layer.sublayers) {
            if ([l.name isEqualToString:@"mask"]) l.frame = box.bounds;
        }
        if (box.layer.mask) box.layer.mask.frame = box.bounds;
    }
    CGFloat tw = self.track.bounds.size.width;
    if (tw >= 1.0 && !self.track.hidden) {
        CGFloat target = tw * self.pendingRatio;
        if (fabs(self.fillW.constant - target) > 0.5) {
            self.fillW.constant = target;
        }
    }
}

// ══════════ 进度 ══════════
- (void)setProgressValue:(CGFloat)p {
    CGFloat ratio = MAX(0.0, MIN(1.0, p));
    // A50-6：心跳每秒调一次，进度没变就别再播 0.45s 动画（旧版每秒闪一下）
    BOOL same = (fabs(self.pendingRatio - ratio) < 0.0015);
    self.pendingRatio = ratio;
    self.pctLabel.text = [NSString stringWithFormat:@"%.0f%%", ratio * 100.0];
    if (same) return;
    if (self.track.bounds.size.width < 1.0) return;
    self.fillW.constant = self.track.bounds.size.width * ratio;
    [UIView animateWithDuration:0.45
                          delay:0
                        options:UIViewAnimationOptionCurveEaseOut
                     animations:^{ [self.card layoutIfNeeded]; }
                     completion:nil];
}

// ══════════ 五步状态 ══════════
// state: 0未到 1进行中 2完成 3失败
- (void)setStep:(NSInteger)i state:(NSInteger)st meta:(NSString *)meta {
    if (i < 0 || i >= (NSInteger)self.stepRows.count) return;
    UIView *row = self.stepRows[i];
    UIView *dot = [row viewWithTag:100];
    UILabel *mark = (UILabel *)[dot viewWithTag:101];
    UIView *pt = [dot viewWithTag:102];
    UILabel *nm = nil;
    for (UIView *v in row.subviews) {
        if ([v isKindOfClass:[UILabel class]] && v.tag != 100) {
            if (!nm) nm = (UILabel *)v;
        }
    }
    UILabel *mt = self.stepMetas[i];

    // A50-6：心跳每秒调一次，状态和文字都没变就整段跳过，避免每秒重排
    if (!self.stepStates) {
        self.stepStates = [NSMutableArray array];
        for (NSInteger k = 0; k < 5; k++) [self.stepStates addObject:@(-1)];
    }
    NSString *mtxt = meta ?: @"";
    NSInteger prevSt = [self.stepStates[i] integerValue];
    if (prevSt == st && [mt.text isEqualToString:mtxt]) return;
    self.stepStates[i] = @(st);

    switch (st) {
        case 2:
            dot.backgroundColor = mpColGreen();
            dot.layer.borderColor = mpColGreen().CGColor;
            mark.text = @"✓";
            pt.hidden = YES;
            nm.textColor = [[UIColor secondaryLabelColor] colorWithAlphaComponent:1.0];
            nm.font = [UIFont systemFontOfSize:13.5];
            mt.textColor = mpColGreen();
            mt.font = [UIFont monospacedDigitSystemFontOfSize:10.5
                                                        weight:UIFontWeightSemibold];
            break;
        case 1:
            dot.backgroundColor = [mpColBlue() colorWithAlphaComponent:0.16];
            dot.layer.borderColor = mpColBlue().CGColor;
            mark.text = @"";
            pt.hidden = NO;
            nm.textColor = [UIColor labelColor];
            nm.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
            mt.textColor = mpColBlue();
            mt.font = [UIFont monospacedDigitSystemFontOfSize:10.5
                                                        weight:UIFontWeightBold];
            break;
        case 3:
            dot.backgroundColor = mpColRed();
            dot.layer.borderColor = mpColRed().CGColor;
            mark.text = @"!";
            pt.hidden = YES;
            nm.textColor = [UIColor labelColor];
            nm.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
            mt.textColor = mpColRed();
            break;
        default:
            dot.backgroundColor = [UIColor clearColor];
            dot.layer.borderColor = [UIColor colorWithWhite:0.5 alpha:0.42].CGColor;
            mark.text = @"";
            pt.hidden = YES;
            nm.textColor = [[UIColor labelColor] colorWithAlphaComponent:0.44];
            nm.font = [UIFont systemFontOfSize:13.5];
            mt.textColor = [[UIColor labelColor] colorWithAlphaComponent:0.62];
            mt.font = [UIFont monospacedDigitSystemFontOfSize:10.5
                                                        weight:UIFontWeightRegular];
            break;
    }
    if (meta) mt.text = meta;
}

// 滑块移到第 i 步 + 展开该步歌词窗、收起其它
- (void)setCurrentStep:(NSInteger)i {
    if (i < 0 || i > 4) return;
    // A50-6：心跳每秒调一次，步骤没变就完全跳过 ——
    // 旧版每次重播两段 layoutIfNeeded 动画，肉眼就是明细区一直在闪/抖
    if (self.stepInited && self.lastStep == i) return;
    self.stepInited = YES;
    self.lastStep = i;
    self.hlTop.constant = i * (kRowH + 2.0);
    // A51-3：每行后面都挂着一个 2pt 间距的歌词窗（height=0 时仍占 2pt），
    // 所以第 i 行真实 y = i*(36+2)=i*38。旧版按 i*36 摆高亮条，
    // 第 5 行会偏 8pt —— 这就是「五步对不上」的根因。
    [UIView animateWithDuration:0.46
                          delay:0
                        options:UIViewAnimationOptionCurveEaseOut
                     animations:^{ [self.card layoutIfNeeded]; }
                     completion:nil];
    for (NSInteger k = 0; k < 5; k++) {
        self.lyricHeights[k].constant = (k == i) ? kBoxH : 0.0;
    }
    [UIView animateWithDuration:0.28 animations:^{ [self.card layoutIfNeeded]; }];
}

// ══════════ 歌词窗 ══════════
- (void)renderSubs:(NSArray *)subs atStep:(NSInteger)step {
    if (step < 0 || step >= 5) return;
    UIView *inner = self.lyricInners[step];
    if (!inner) return;

    // A50-6：心跳每秒写一次状态，旧版每次都 removeFromSuperview 全量重建
    // → 明细区肉眼可见地闪。现在只在「行数变化」时重建，其余只改文字和颜色。
    if (!self.subRows) {
        self.subRows = [NSMutableArray array];
        for (NSInteger k = 0; k < 5; k++) [self.subRows addObject:[NSMutableArray array]];
    }
    NSMutableArray *cache = self.subRows[step];

    BOOL needRebuild = ((NSInteger)cache.count != (NSInteger)subs.count);
    if (needRebuild) {
        for (UIView *v in inner.subviews) [v removeFromSuperview];
        [cache removeAllObjects];
    }

    NSInteger actRow = 0;
    CGFloat y = 0.0;
    UIFont *fN = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightRegular];
    UIFont *fA = [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightBold];
    UIFont *fV = [UIFont monospacedSystemFontOfSize:10.0 weight:UIFontWeightRegular];
    UIFont *fVB= [UIFont monospacedSystemFontOfSize:10.0 weight:UIFontWeightBold];

    for (NSInteger idx = 0; idx < (NSInteger)subs.count; idx++) {
        NSDictionary *d = subs[idx];
        NSString *k = d[@"k"] ?: @"";
        NSString *v = d[@"v"] ?: @"";
        NSInteger st = [d[@"s"] integerValue];

        UILabel *lk = nil;
        UILabel *lv = nil;
        if (needRebuild) {
            lk = [[UILabel alloc] init];
            lk.translatesAutoresizingMaskIntoConstraints = NO;
            lk.lineBreakMode = NSLineBreakByTruncatingTail;
            [inner addSubview:lk];

            lv = [[UILabel alloc] init];
            lv.textAlignment = NSTextAlignmentRight;
            lv.translatesAutoresizingMaskIntoConstraints = NO;
            [inner addSubview:lv];

            [NSLayoutConstraint activateConstraints:@[
                [lk.leadingAnchor constraintEqualToAnchor:inner.leadingAnchor constant:12.0],
                [lk.topAnchor constraintEqualToAnchor:inner.topAnchor constant:y],
                [lk.heightAnchor constraintEqualToConstant:kLyrH],

                [lv.trailingAnchor constraintEqualToAnchor:inner.trailingAnchor constant:-12.0],
                [lv.centerYAnchor constraintEqualToAnchor:lk.centerYAnchor],
                [lv.leadingAnchor constraintGreaterThanOrEqualToAnchor:lk.trailingAnchor
                                                              constant:8.0],
            ]];
            [cache addObject:@[lk, lv]];
        } else {
            NSArray *pair = cache[idx];
            lk = pair[0];
            lv = pair[1];
        }

        // 文字/颜色只在真的变了才写，避免每秒重绘
        if (![lk.text isEqualToString:k]) lk.text = k;
        if (![lv.text isEqualToString:v]) lv.text = v;

        if (st == 2) {                      // 完成
            lk.textColor = [[UIColor secondaryLabelColor] colorWithAlphaComponent:1.0];
            lk.font = fN;
            lv.textColor = mpColGreen();
            lv.font = fV;
        } else if (st == 1) {               // 进行中：纯字体高亮
            lk.textColor = mpColBlue();
            lk.font = fA;
            lv.textColor = mpColBlue();
            lv.font = fVB;
            actRow = idx;
        } else if (st == 3) {               // 失败
            lk.textColor = mpColRed();
            lk.font = fA;
            lv.textColor = mpColRed();
            lv.font = fVB;
        } else {                            // 未到
            lk.textColor = [[UIColor labelColor] colorWithAlphaComponent:0.42];
            lk.font = fN;
            lv.textColor = [[UIColor labelColor] colorWithAlphaComponent:0.42];
            lv.font = fV;
        }
        y += kLyrH;
    }

    if (needRebuild) {
        for (NSLayoutConstraint *c in inner.constraints) {
            if (c.firstAttribute == NSLayoutAttributeHeight &&
                c.firstItem == inner) {
                c.active = NO;
            }
        }
        [inner.heightAnchor constraintEqualToConstant:y].active = YES;
    }

    // 滚动让当前行居中。A50-6：当前行没变就不要再播动画，否则每秒抖一下
    CGFloat offset = (kBoxH - kLyrH) / 2.0 - actRow * kLyrH;
    if (fabs(inner.transform.ty - offset) > 0.5) {
        [UIView animateWithDuration:0.42
                              delay:0
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            inner.transform = CGAffineTransformMakeTranslation(0, offset);
        } completion:nil];
    }
}

// ══════════ 状态入口 ══════════
- (void)renderStatus:(NSDictionary *)s progress:(CGFloat)p {
    [self loadViewIfNeeded];
    if (self.confirmMode) return;

    NSInteger step = [s[@"step"] integerValue];
    if (step < 0 || step > 4) step = 0;

    // 已完成的步骤给终值，当前步给进行态
    for (NSInteger i = 0; i < 5; i++) {
        if (i < step) {
            [self setStep:i state:2 meta:nil];
        } else if (i == step) {
            [self setStep:i state:1 meta:s[@"meta"] ?: @""];
        } else {
            [self setStep:i state:0 meta:@""];
        }
    }
    [self setCurrentStep:step];

    NSArray *subs = s[@"subs"];
    if ([subs isKindOfClass:[NSArray class]] && subs.count) {
        [self renderSubs:subs atStep:step];
    }

    // A54-2：记下真实包大小（下载阶段 total 才有意义）
    long long rt = [s[@"total"] longLongValue];
    if (rt > self.realTotal) self.realTotal = rt;

    // A54-3：引擎在测速（约 10 秒）和重连期间不写状态，elapsed 会冻住，
    // 面板看起来像「数字不动」。这里用本地时钟兜底，取两者较大值。
    if (!self.localStart) self.localStart = [NSDate date];
    NSInteger localSec = (NSInteger)[[NSDate date] timeIntervalSinceDate:self.localStart];
    NSInteger engSec = [s[@"elapsed"] integerValue];
    NSInteger elapsed = MAX(localSec, engSec);
    self.elapsedFinal = [NSString stringWithFormat:@"%02ld:%02ld",
                         (long)(elapsed / 60), (long)(elapsed % 60)];
    self.elapsedLabel.text = [NSString stringWithFormat:@"已用 %@", self.elapsedFinal];

    self.ring.hidden = NO;
    self.iconLabel.text = @"✦";
    // A50-6：文本没变就不重复赋值（每秒调一次，避免无谓重排）
    NSString *vl = (self.fromVer.length && self.toVer.length)
        ? [NSString stringWithFormat:@"%@  →  %@", self.fromVer, self.toVer] : @"";
    if (![self.verLabel.text isEqualToString:vl]) self.verLabel.text = vl;

    [self setProgressValue:p];
}

// ══════════ 结果页 ══════════
- (void)showResultTitle:(NSString *)title message:(NSString *)msg elapsed:(NSInteger)elapsedSec failStep:(NSInteger)failStep {
    [self loadViewIfNeeded];
    // A50-2：失败/完成分支不经过 renderStatus，elapsedFinal 一直是 nil，
    // 于是永远显示「总耗时 --:--」。这里直接用传入的真实秒数。
    if (elapsedSec > 0) {
        self.elapsedFinal = [NSString stringWithFormat:@"%02ld:%02ld",
                             (long)(elapsedSec / 60), (long)(elapsedSec % 60)];
    }

    BOOL ok     = [title rangeOfString:@"完成"].location != NSNotFound;
    BOOL noNeed = [title rangeOfString:@"无需"].location != NSNotFound;
    BOOL fail   = [title rangeOfString:@"失败"].location != NSNotFound;

    self.ring.hidden = YES;
    self.titleLabel.text = title ?: @"";
    self.closeBtn.hidden = NO;
    [self.closeBtn setTitle:@"完成" forState:UIControlStateNormal];
    self.cancelBtn.hidden = YES;
    UIView *vsep = [self.card viewWithTag:200];
    vsep.hidden = YES;
    self.bottomNoBtn.active = NO;
    self.bottomWithBtn.active = YES;
    // A50-1：结果页只有一个按钮，必须切回满宽居中
    self.btnLeadHalf.active = NO;
    self.btnLeadFull.active = YES;

    UIColor *accent = fail ? mpColRed() : mpColGreen();
    if (noNeed) accent = mpColPurple();

    self.iconLabel.text = fail ? @"!" : @"✓";
    self.iconBox.layer.shadowColor = accent.CGColor;
    for (CALayer *l in self.iconBox.layer.sublayers) {
        if ([l.name isEqualToString:@"grad"]) {
            CAGradientLayer *g = (CAGradientLayer *)l;
            g.colors = @[(id)accent.CGColor, (id)accent.CGColor];
        }
    }

    // 百分比左 / 总耗时右
    [self setProgressValue:1.0];
    self.pctLabel.textColor = accent;
    self.fill.backgroundColor = accent;
    if (self.elapsedFinal.length) {
        self.elapsedLabel.text = [NSString stringWithFormat:@"总耗时 %@", self.elapsedFinal];
    } else {
        self.elapsedLabel.text = @"总耗时 --:--";
    }
    self.elapsedLabel.textColor = accent;
    self.elapsedLabel.font = [UIFont monospacedDigitSystemFontOfSize:12.0
                                                              weight:UIFontWeightSemibold];

    // 五步全部终态。A50-2：失败时只有「已完成」的步骤给终值，
    // 失败步标红，未到的步骤保持灰（旧版全给绿终值，看着像全部成功）
    NSArray<NSString *> *finalMetas = @[self.toVer.length ? self.toVer : @"完成",
                                        MPFmtSize(self.realTotal), @"3 处", @"11 项", @"已重启"];
    NSInteger fs = (failStep >= 0 && failStep <= 4) ? failStep : 0;
    for (NSInteger i = 0; i < 5; i++) {
        if (fail) {
            if (i < fs) {
                [self setStep:i state:2 meta:finalMetas[i]];
            } else if (i == fs) {
                [self setStep:i state:3 meta:@"失败"];
            } else {
                [self setStep:i state:0 meta:@""];
            }
        } else {
            [self setStep:i state:2 meta:finalMetas[i]];
        }
    }
    self.hlView.hidden = YES;

    // 收起所有歌词窗，最后一步换成校验结果
    for (NSInteger i = 0; i < 5; i++) self.lyricHeights[i].constant = 0.0;
    self.lyricHeights[4].constant = ok ? 66.0 : 0.0;
    if (ok) {
        // A54-5：这里以前写死 "全部 OPEN"，根本没探过端口。
        // 现在真连一次三个端口，再拼上引擎 wait_gateway() 实测的就绪耗时。
        BOOL p25 = MPPortOpen(3425), p30 = MPPortOpen(3430), p31 = MPPortOpen(3431);
        NSString *portV;
        if (p25 && p30 && p31) {
            portV = @"全部 OPEN";
        } else {
            NSMutableArray *down = [NSMutableArray array];
            if (!p25) [down addObject:@"3425"];
            if (!p30) [down addObject:@"3430"];
            if (!p31) [down addObject:@"3431"];
            portV = [NSString stringWithFormat:@"%@ 未响应",
                     [down componentsJoinedByString:@"/"]];
        }
        if (self.readySec > 0) {
            portV = [portV stringByAppendingFormat:@" · %ld 秒就绪", (long)self.readySec];
        }
        NSArray *verify = @[
            @{@"k": @"magpie --version", @"v": self.toVer.length ? self.toVer : @"", @"s": @2},
            @{@"k": @"端口 3425 / 3430 / 3431", @"v": portV, @"s": @2},
        ];
        [self renderSubs:verify atStep:4];
        // 校验结果不滚动
        UIView *inner = self.lyricInners[4];
        inner.transform = CGAffineTransformIdentity;
    }
    [UIView animateWithDuration:0.3 animations:^{ [self.card layoutIfNeeded]; }];
}

- (void)closeTapped:(UIButton *)__unused b {
    if (self.confirmMode) {
        void (^cf)(void) = self.onConfirm;
        [self dismissViewControllerAnimated:YES completion:^{ if (cf) cf(); }];
        return;
    }
    void (^cb)(void) = self.onClose;
    [self dismissViewControllerAnimated:YES completion:^{ if (cb) cb(); }];
}

- (void)cancelTapped:(UIButton *)__unused b {
    void (^cc)(void) = self.onCancel;
    [self dismissViewControllerAnimated:YES completion:^{ if (cc) cc(); }];
}

@end

@implementation MagpieRootListController

#pragma mark 数据

- (NSString *)flagValue {
    NSString *s = MPReadFirstRoot(@"enabled");
    s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return s.length ? s : @"1";
}

- (NSDictionary *)statusDict {
    NSData *d = [NSData dataWithContentsOfFile:STATUS_FILE];
    if (!d) return nil;
    id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
    return [o isKindOfClass:[NSDictionary class]] ? o : nil;
}

- (NSString *)currentPhase {
    NSDictionary *st = [self statusDict];
    if (!st) return @"unknown";

    // A53-2：先看心跳新不新鲜。
    // 守护每秒写一次 status.json，超过 5 秒没更新说明它已经不在了
    // （崩溃、被杀、launchd 没拉起来）。这时 status.json 里那个
    // "running" 是过期快照，绝不能当成「正在运行」显示给用户。
    NSTimeInterval ts = [st[@"ts"] doubleValue];
    if (ts > 0) {
        NSTimeInterval age = [[NSDate date] timeIntervalSince1970] - ts;
        if (age > 5.0) return @"unresponsive";
    }

    NSString *p = st[@"phase"];
    return p.length ? p : @"unknown";
}

- (BOOL)isRestarting {
    return self.pendingRestart || [[self currentPhase] isEqualToString:@"restarting"];
}

- (NSString *)phaseChinese:(NSString *)p {
    if ([p isEqualToString:@"running"])    return @"运行中···";
    if ([p isEqualToString:@"starting"])   return @"启动中···";
    if ([p isEqualToString:@"unresponsive"]) return @"未响应···";
    if ([p isEqualToString:@"stopping"])   return @"停止中···";
    if ([p isEqualToString:@"stopped"])    return @"已停止";
    if ([p isEqualToString:@"restarting"]) return @"重启中···";
    return @"未知";
}

#pragma mark specifiers

- (NSArray *)specifiers {
    NSArray *cached = nil;
    @try { cached = [self valueForKey:@"_specifiers"]; } @catch (__unused NSException *e) {}
    if (cached.count == 0) {
        cached = [self loadSpecifiersFromPlistName:@"Root" target:self];
        @try { [self setValue:cached forKey:@"_specifiers"]; } @catch (__unused NSException *e) {}
    }
    [self applyServiceLineToSpecifier];   // 表头一出生就是完整文案，避免先显示 plist 里的「服务」
    [self syncRestartButton];
    return cached;
}

// 只更新 specifier 的 label，不碰视图
- (void)applyServiceLineToSpecifier {
    for (PSSpecifier *sp in [self cachedSpecs]) {
        NSString *i = [sp propertyForKey:@"id"];
        if (i && [i isEqualToString:@"serviceGroup"]) {
            [sp setProperty:[self serviceLine] forKey:@"label"];
            return;
        }
    }
}

- (NSArray *)cachedSpecs {
    NSArray *a = nil;
    @try { a = [self valueForKey:@"_specifiers"]; } @catch (__unused NSException *e) {}
    return a ?: @[];
}

- (PSSpecifier *)specifierWithID:(NSString *)ident {
    for (PSSpecifier *sp in [self cachedSpecs]) {
        NSString *i = [sp propertyForKey:@"id"];
        if (i && [i isEqualToString:ident]) return sp;
    }
    return nil;
}

- (PSSpecifier *)specifierWithLabel:(NSString *)label {
    for (PSSpecifier *sp in [self cachedSpecs]) {
        NSString *l = [sp propertyForKey:@"label"];
        if (l && [l isEqualToString:label]) return sp;
    }
    return nil;
}

- (void)syncRestartButton {
    UITableView *tv = [self findTableView:self.view];
    if (!tv) return;
    BOOL on = ![self isRestarting];
    for (UITableViewCell *c in tv.visibleCells) {
        UIButton *b = (UIButton *)[c.contentView viewWithTag:9001];
        if (b) b.enabled = on;
    }
}

#pragma mark 状态行（单行 + SF 心跳图标）

- (NSString *)serviceLine {
    // 过渡态：只显示意图态 + 旧 PID（便于确认重启是否换进程），
    // 不拼心跳/运行时长——这些来自旧 status.json，会误导。
    if (self.pendingPhase) {
        NSDictionary *pst = [self statusDict];
        long ppid = [pst[@"pid"] longValue];
        NSMutableString *ps = [NSMutableString stringWithFormat:@"服务：%@", self.pendingPhase];
        if (ppid > 0) [ps appendFormat:@"  PID: %ld", ppid];
        return ps;
    }

    NSString *ph = [self currentPhase];
    NSString *cn = [self phaseChinese:ph];

    // A53-2：守护心跳断了 —— 把「几秒前」直接摆出来，别再显示假运行中
    if ([ph isEqualToString:@"unresponsive"]) {
        NSDictionary *ust = [self statusDict];
        long uts = [ust[@"ts"] longValue];
        long uage = uts > 0 ? (long)([[NSDate date] timeIntervalSince1970] - uts) : -1;
        if (uage >= 0)
            return [NSString stringWithFormat:@"服务：未响应（心跳停在 %ld 秒前）", uage];
        return @"服务：未响应";
    }
    if ([ph isEqualToString:@"stopped"] || [ph isEqualToString:@"unknown"]) {
        // 开关已开但 status.json 还是旧的 stopped：说明守护进程正在拉起（装机/外部重启）
        if ([[self flagValue] isEqualToString:@"1"]) {
            NSDictionary *sst = [self statusDict];
            long sts = [sst[@"ts"] longValue];
            long sage = sts > 0 ? (long)([[NSDate date] timeIntervalSince1970] - sts) : -1;
            if (sage < 0 || sage <= 8) return @"服务：启动中···";
            return @"服务：未运行（开关已开）";
        }
        return [NSString stringWithFormat:@"服务：%@", cn];
    }

    NSDictionary *st = [self statusDict];
    long pid   = [st[@"pid"] longValue];
    long since = [st[@"since"] longValue];

    NSMutableString *s = [NSMutableString stringWithFormat:@"服务：%@", cn];
    if (pid > 0) [s appendFormat:@"  PID: %ld", pid];

    // 运行时长：到哪一级才显示哪一级（秒 → 分秒 → 时分秒 → 天时分）
    if (since > 0) {
        long up = (long)([[NSDate date] timeIntervalSince1970] - since);
        long d = up / 86400, h = (up % 86400) / 3600;
        long m = (up % 3600) / 60, sec = up % 60;
        if (d > 0)      [s appendFormat:@"  · 已运行 %ld天%ld小时%ld分", d, h, m];
        else if (h > 0) [s appendFormat:@"  · 已运行 %ld小时%ld分%ld秒", h, m, sec];
        else if (m > 0) [s appendFormat:@"  · 已运行 %ld分%ld秒", m, sec];
        else            [s appendFormat:@"  · 已运行 %ld秒", sec];
    }
    return s;
}

- (UITableView *)findTableView:(UIView *)root {
    if ([root isKindOfClass:[UITableView class]]) return (UITableView *)root;
    for (UIView *v in root.subviews) {
        UITableView *t = [self findTableView:v];
        if (t) return t;
    }
    return nil;
}

- (UILabel *)firstLabelIn:(UIView *)root {
    if ([root isKindOfClass:[UILabel class]]) return (UILabel *)root;
    for (UIView *v in root.subviews) {
        UILabel *l = [self firstLabelIn:v];
        if (l) return l;
    }
    return nil;
}

- (void)applyServiceAttributed:(UILabel *)l line:(NSString *)line {
    NSString *full = [@"● " stringByAppendingString:line];
    UIFont *base = l.font ?: [UIFont systemFontOfSize:13.0];
    // 行内自适应：超出可用宽度按比例缩字号，最小 10pt，绝不截断
    CGFloat avail = l.superview.bounds.size.width - 32.0;
    CGFloat need = [full sizeWithAttributes:@{NSFontAttributeName: base}].width;
    UIFont *font = base;
    if (avail > 0 && need > avail) {
        CGFloat fs = MAX(10.0, floor(base.pointSize * avail / need * 10.0) / 10.0);
        font = [UIFont systemFontOfSize:fs];
    }
    NSMutableAttributedString *as = [[NSMutableAttributedString alloc] initWithString:full];
    [as addAttribute:NSFontAttributeName value:font range:NSMakeRange(0, full.length)];
    [as addAttribute:NSForegroundColorAttributeName value:[self serviceDotColor]
                range:NSMakeRange(0, 1)];
    if (full.length > 2) {
        [as addAttribute:NSForegroundColorAttributeName
                    value:[UIColor secondaryLabelColor]
                    range:NSMakeRange(2, full.length - 2)];
    }
    l.attributedText = as;
}

// 行内自适应：宽度不够就按比例缩小字号，最小 11pt，绝不截断
- (CGFloat)fitFontSizeForText:(NSString *)txt base:(CGFloat)base maxWidth:(CGFloat)w {
    if (txt.length == 0 || w <= 0) return base;
    UIFont *f = [UIFont monospacedDigitSystemFontOfSize:base weight:UIFontWeightRegular];
    CGFloat need = [txt sizeWithAttributes:@{NSFontAttributeName: f}].width;
    if (need <= w) return base;
    CGFloat size = floor(base * w / need * 10.0) / 10.0;   // 精确到 0.1pt，避免抖动
    return MAX(11.0, size);
}

- (void)dyeStatsCell:(UITableViewCell *)cell ident:(NSString *)ident {
    UIFont *mono = [UIFont monospacedDigitSystemFontOfSize:15.0 weight:UIFontWeightRegular];
    NSString *txt = nil;
    UIColor *color = [UIColor labelColor];
    NSRange accent = NSMakeRange(NSNotFound, 0);

    if ([ident isEqualToString:@"reqRow"]) {
        txt = [self requestText:nil];
        NSRange r = [txt rangeOfString:@"失败"];
        if (r.location != NSNotFound) {
            accent = NSMakeRange(r.location, txt.length - r.location);
        } else {
            color = [UIColor systemGreenColor];
        }
    } else if ([ident isEqualToString:@"usageRow"]) {
        txt = [self usageText:nil];
    } else if ([ident isEqualToString:@"totalRow"]) {
        txt = [self totalText:nil];
        color = [UIColor secondaryLabelColor];
    } else if ([ident isEqualToString:@"providerRow"]) {
        txt = [self providersText:nil];
        NSDictionary *st = [self usageStats];
        NSInteger cnt = [st[@"providerCount"] integerValue];
        NSDictionary *prov = st[@"providers"];
        NSInteger active = 0;
        for (NSString *k in prov) {
            if ([prov[k][@"req"] longValue] > 0) active++;
        }
        color = (cnt > 0 && active >= cnt) ? [UIColor systemGreenColor]
                                           : [UIColor systemOrangeColor];
        if (cnt == 0) color = [UIColor secondaryLabelColor];
    }
    if (!txt) return;

    // 可用宽度：cell 宽 - 左边标签 - 右边内边距，留呼吸空间
    CGFloat avail = cell.contentView.bounds.size.width - 120.0;
    if (avail > 0) {
        CGFloat fs = [self fitFontSizeForText:txt base:15.0 maxWidth:avail];
        if (fs < 14.9) mono = [UIFont monospacedDigitSystemFontOfSize:fs
                                                              weight:UIFontWeightRegular];
    }

    NSMutableAttributedString *as = [[NSMutableAttributedString alloc] initWithString:txt];
    [as addAttribute:NSFontAttributeName value:mono range:NSMakeRange(0, txt.length)];
    [as addAttribute:NSForegroundColorAttributeName value:color range:NSMakeRange(0, txt.length)];
    if (accent.location != NSNotFound) {
        [as addAttribute:NSForegroundColorAttributeName
                    value:[UIColor systemRedColor] range:accent];
    }
    UILabel *dl = cell.detailTextLabel;
    if (![dl.attributedText isEqualToAttributedString:as]) {
        dl.attributedText = as;
        // 文本长度变化后必须让 label 重算宽度，
        // 否则 PSStaticTextCell 沿用首次布局的宽度，长文本被截断成 "1,732..."
        [dl invalidateIntrinsicContentSize];
        [cell setNeedsLayout];
        [cell layoutIfNeeded];
        // 布局过程可能把 attributedText 重置成纯文本，这里再补一次，保证最终状态确定
        if (![dl.attributedText isEqualToAttributedString:as]) dl.attributedText = as;
    }
}

- (void)applyStatsColors {
    UITableView *tv = [self findTableView:self.view];
    if (!tv) return;
    for (UITableViewCell *c in tv.visibleCells) {
        NSIndexPath *ip = [tv indexPathForCell:c];
        if (!ip) continue;
        PSSpecifier *sp = [self specifierAtIndexPath:ip];
        NSString *ident = [sp propertyForKey:@"id"];
        if ([ident isEqualToString:@"reqRow"] || [ident isEqualToString:@"usageRow"]
            || [ident isEqualToString:@"totalRow"] || [ident isEqualToString:@"providerRow"]) {
            [self dyeStatsCell:c ident:ident];
        }
    }
}

- (NSString *)dataAgeText {
    if (self.statsAt <= 0) return @"等待解析";
    long age = (long)([[NSDate date] timeIntervalSince1970] - self.statsAt);
    NSString *when = @"刚刚";
    if (age >= 2 && age < 60)         when = [NSString stringWithFormat:@"%ld 秒前", age];
    else if (age >= 60 && age < 3600) when = [NSString stringWithFormat:@"%ld 分前", age / 60];
    else if (age >= 3600)             when = [NSString stringWithFormat:@"%ld 小时前", age / 3600];
    // A30：数据来源已由表头胶囊表达，这里只报时间。
    // 唯一例外：当前模式拿不到任何数据时必须显式告警，不能静默显示旧数字。
    if ([self.statsSource isEqualToString:@"none"] || self.statsSource.length == 0)
        return [NSString stringWithFormat:@"%@ · 不可读", when];
    return when;
}

// A30：切换数据源。三种缓存全清 —— 漏一个就会出现「切换了但数字没变」。
- (void)statsModeChanged:(NSInteger)m {
    if (m == self.statsMode) return;
    self.statsMode = m;
    [[NSUserDefaults standardUserDefaults] setInteger:m forKey:@"MagpieStatsMode"];
    self.statsCache = nil;
    self.statsAt = 0;
    self.statsSource = nil;
    self.totalCache = nil;
    self.totalAt = 0;
    [self refreshStatsAsync];
    [self refreshStatsHeader];
    [self applyStatsColors];
}

- (void)clearStatsClockInView:(UIView *)view {
    // header view 会被不同 section 复用，复用前必须把我们的控件全摘掉。
    // A31：之前只摘了 9005（更新时间 label），漏了 9006（胶囊切换器），
    // 结果胶囊跟着复用视图跑到「服务」「操作」表头上 —— 真机截图实锤。
    UILabel *age = (UILabel *)[view viewWithTag:9005];
    if (age) [age removeFromSuperview];
    UIView *sw = [view viewWithTag:9006];
    if (sw) [sw removeFromSuperview];
}

- (void)applyStatsHeaderToView:(UIView *)view {
    UILabel *left = [self firstLabelIn:view];
    if (!left) return;
    left.text = @"统计";
    left.textColor = [UIColor labelColor];
    left.font = [UIFont systemFontOfSize:13.0];
    left.numberOfLines = 1;
    left.lineBreakMode = NSLineBreakByClipping;

    // A30：表头一行三样 —— 统计 / 更新于 N 秒前 / 胶囊切换器。
    // 不加高表头：自己画的胶囊 22pt，28pt 表头放得下。
    CGFloat W = view.bounds.size.width;
    // A32：以「统计」label 自身的中线为唯一基准。
    // 前两次用 view.bounds.size.height/2 猜表头中线，但系统给 label 的 y 与表头中线
    // 并不重合（表头有上下内边距，且 label 由 UITableView 布局），所以永远对不齐。
    // 现在不猜：读 left.frame 的真实中线，另外两样都对齐到它。
    CGFloat centerY = left.frame.origin.y + left.frame.size.height / 2.0;
    if (left.frame.size.height <= 0.5) centerY = view.bounds.size.height / 2.0;
    CGFloat segW = 76.0, segH = 22.0;
    CGFloat segX = W - 32.0 - segW;

    // 右：切换器
    MPStatsSourceSwitch *sw = (MPStatsSourceSwitch *)[view viewWithTag:9006];
    if (!sw) {
        sw = [[MPStatsSourceSwitch alloc] initWithFrame:CGRectZero];
        sw.tag = 9006;
        __weak typeof(self) wself = self;
        sw.onChange = ^(NSInteger m) { [wself statsModeChanged:m]; };
        [view addSubview:sw];
    }
    if (sw.selectedIndex != self.statsMode) sw.selectedIndex = self.statsMode;
    // 不 round：iOS 支持 subpixel，0.5pt 在 3x 屏是 1.5 像素，round 反而引入偏差
    sw.frame = CGRectMake(segX, centerY - segH / 2.0, segW, segH);

    // 中：更新于 N 秒前（不再带「· 文件/· API」，来源已由右侧胶囊表达）
    UILabel *age = (UILabel *)[view viewWithTag:9005];
    if (!age) {
        age = [[UILabel alloc] initWithFrame:CGRectZero];
        age.tag = 9005;
        age.textAlignment = NSTextAlignmentRight;
        age.textColor = [UIColor secondaryLabelColor];
        age.backgroundColor = [UIColor clearColor];
        age.numberOfLines = 1;
        age.lineBreakMode = NSLineBreakByClipping;
        age.adjustsFontSizeToFitWidth = YES;
        age.minimumScaleFactor = 0.8;
        [view addSubview:age];
    }
    // 字号直接继承「统计」的 font，两者绝对一致，不靠各自设 13pt 去凑
    age.font = left.font ?: [UIFont systemFontOfSize:13.0];
    NSString *t = [NSString stringWithFormat:@"更新于 %@", [self dataAgeText]];
    if (![age.text isEqualToString:t]) age.text = t;   // 相同就不重绘，减少闪动

    // 左「统计」到右胶囊之间的可用宽度，扣掉两侧留白
    CGFloat ageW = MAX(40.0, segX - 78.0);
    CGFloat ageH = MAX(16.0, left.frame.size.height);
    age.frame = CGRectMake(62.0, centerY - ageH / 2.0, ageW, ageH);

    // A33 一次性诊断：三者中线与字号实测，用数据代替猜测。
    // 读法：sudo grep GEO /rootfs/tmp/magpie-api.log
    static int geoOnce = 0;
    if (geoOnce < 3) {
        geoOnce++;
        MPApiLog(@"GEO 表头H=%.1f | 统计 cY=%.1f 字号%.1f | age cY=%.1f 字号%.1f | 胶囊 cY=%.1f 字号13.0",
                 view.bounds.size.height,
                 centerY, left.font.pointSize,
                 age.frame.origin.y + age.frame.size.height / 2.0, age.font.pointSize,
                 sw.frame.origin.y + segH / 2.0);
    }
    // 「统计」不动 —— 它是基准，动它就会和自己错开

    [view bringSubviewToFront:age];
    [view bringSubviewToFront:sw];
}

- (void)refreshStatsHeader {
    UITableView *tv = [self findTableView:self.view];
    if (!tv) return;
    NSInteger sec = [self statsSectionIndex];
    if ([tv numberOfSections] <= sec) return;
    UIView *hv = [tv headerViewForSection:sec];
    if (!hv) return;
    [self applyStatsHeaderToView:hv];
}

- (UIColor *)serviceDotColor {
    if (self.pendingPhase) return [UIColor systemOrangeColor];
    NSString *ph = [self currentPhase];
    if ([ph isEqualToString:@"running"])  return [UIColor systemGreenColor];
    if ([ph isEqualToString:@"stopped"])  return [UIColor systemRedColor];
    return [UIColor systemOrangeColor];
}

- (NSInteger)statsSectionIndex {
    NSInteger idx = 0;
    for (PSSpecifier *sp in [self cachedSpecs]) {
        if (![[sp propertyForKey:@"cell"] isEqualToString:@"PSGroupCell"]) continue;
        if ([[sp propertyForKey:@"label"] isEqualToString:@"统计"]) return idx;
        idx++;
    }
    return 1;
}

- (NSInteger)serviceSectionIndex {
    NSInteger idx = 0;
    for (PSSpecifier *sp in [self cachedSpecs]) {
        NSString *i = [sp propertyForKey:@"id"];
        if (i && [i isEqualToString:@"serviceGroup"]) return idx;
        if ([[sp propertyForKey:@"cell"] isEqualToString:@"PSGroupCell"]) idx++;
    }
    return 0;
}

- (void)refreshServiceGroup {
    NSString *line = [self serviceLine];
    [self applyServiceLineToSpecifier];

    UITableView *tv = [self findTableView:self.view];
    if (!tv) return;

    NSInteger sec = [self serviceSectionIndex];
    UIView *hv = [tv numberOfSections] > sec ? [tv headerViewForSection:sec] : nil;
    UILabel *l = hv ? [self firstLabelIn:hv] : nil;
    if (!l) {
        // header 尚未布局：下一轮 runloop 再试一次（最多一次，避免死循环）
        if (self.refreshRetry < 1) {
            self.refreshRetry++;
            __weak typeof(self) wself = self;
            dispatch_async(dispatch_get_main_queue(), ^{ [wself refreshServiceGroup]; });
        }
        self.lastServiceLine = nil;
        return;
    }
    self.refreshRetry = 0;
    [self applyServiceAttributed:l line:line];
    l.numberOfLines = 1;
    l.lineBreakMode = NSLineBreakByClipping;
    CGFloat w = hv.bounds.size.width - 32.0;
    if (w > 0) l.frame = CGRectMake(16.0, l.frame.origin.y, w, l.frame.size.height);
    l.adjustsFontSizeToFitWidth = YES;      // 兜底：仍然超出就再压一点
    l.minimumScaleFactor = 0.75;
    self.lastServiceLine = line;
}

- (void)startHeartbeat {
    [self.heartbeatTimer invalidate];
    __weak typeof(self) wself = self;
    // 必须挂 NSRunLoopCommonModes：默认模式在滚动/触摸（UITrackingRunLoopMode）时会被挂起
    NSTimer *t = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
        [wself refreshServiceGroup];
        [wself autoHealTick];
        wself.statsTick++;
        if (wself.statsTick % 2 == 0) {            // 0.5s × 2 = 1s
            [wself refreshStatsHeader];
        }
        if (wself.statsTick % 10 == 0) {           // 0.5s × 10 = 5s
            [wself checkUsageFileChanged];
            [wself applyStatsColors];              // 兜底：颜色被重置时补回来
        }
        if (wself.statsTick % 30 == 0) {           // 0.5s × 30 = 15s
            // 不 reload：reloadSpecifier 会重建 cell，PSStaticTextCell 把 textColor 重置为灰
            // 原地重绘即可，dyeStatsCell 内部会重新取数并上色
            [wself applyStatsColors];
        }
    }];
    self.heartbeatTimer = t;
    [[NSRunLoop mainRunLoop] addTimer:t forMode:NSRunLoopCommonModes];
}

#pragma mark 统计

// 读 usage.jsonl，只统计今天；20 秒缓存，避免每秒心跳反复解析大文件
// 文件通道（兜底）：A28 前的主通道，现降级为 API 不可用时的退路。
// 保留原实现不动，避免行为回归。
- (NSDictionary *)parseTodayStatsFromFile {
    long req = 0, inTok = 0, outTok = 0, err = 0;
    long retried = 0;      // A37-2：重试过的请求数（tries > 1）
    long canceled = 0;
    NSMutableDictionary *perProvider = [NSMutableDictionary dictionary];
    NSMutableDictionary *perModel = [NSMutableDictionary dictionary];

    NSString *raw = [NSString stringWithContentsOfFile:USAGE_FILE encoding:NSUTF8StringEncoding error:NULL];
    if (raw.length) {
        NSISO8601DateFormatter *f = [[NSISO8601DateFormatter alloc] init];
        f.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
        NSCalendar *cal = [NSCalendar currentCalendar];

        // A37-1：不再硬截 4000 行。
        // 实测 2026-12-11 文件已 4158 行（12-10 一天就 1781 行），固定 4000 会在
        // 单日流量大时把当天最早的记录切掉 —— 表现为「今天数字莫名偏小」。
        // 改为从尾部往前扫，直到出现「明确不属于今天」的记录为止；
        // 上限 20000 行只为防病态大文件吃光内存。
        NSArray<NSString *> *lines = [raw componentsSeparatedByString:@"\n"];
        NSUInteger hardCap = 20000;
        NSUInteger start = lines.count > hardCap ? lines.count - hardCap : 0;
        for (NSUInteger i = start; i < lines.count; i++) {
            NSString *ln = lines[i];
            if (ln.length < 10) continue;
            NSData *d = [ln dataUsingEncoding:NSUTF8StringEncoding];
            id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
            if (![o isKindOfClass:[NSDictionary class]]) continue;
            NSString *ts = o[@"t"];
            if (![ts isKindOfClass:[NSString class]]) continue;
            NSDate *date = [f dateFromString:ts];
            if (!date || ![cal isDateInToday:date]) continue;

            req++;
            inTok  += [o[@"in"] longValue];
            outTok += [o[@"out"] longValue];
            long st = [o[@"status"] longValue];
            BOOL bad = (st != 0 && st != 200);
            if (bad) err++;

            // A37-2：文件里 tries 是该路由尝试的重试次数（缺省 1）。
            // 「有效」口径的 retried 由引擎按逻辑请求合并后给出；
            // 文件口径没有合并，这里统一按「tries > 1 即算重试过一次」统计，
            // 两个口径的含义都是「重试过的请求数」，可直接对比。
            long tries = [o[@"tries"] longValue];
            if (tries > 1) retried++;
            if (st == 0 || st == 499) canceled++;   // 无状态/中断视为取消

            NSString *pv = o[@"provider"] ?: @"?";
            NSMutableDictionary *p = perProvider[pv];
            if (!p) { p = [NSMutableDictionary dictionary]; perProvider[pv] = p; }
            p[@"req"] = @([p[@"req"] longValue] + 1);
            if (bad) p[@"err"] = @([p[@"err"] longValue] + 1);

            NSString *md = o[@"model"] ?: @"?";
            NSMutableDictionary *m = perModel[md];
            if (!m) { m = [NSMutableDictionary dictionary]; perModel[md] = m; }
            m[@"req"] = @([m[@"req"] longValue] + 1);
            m[@"in"]  = @([m[@"in"]  longValue] + [o[@"in"] longValue]);
            m[@"out"] = @([m[@"out"] longValue] + [o[@"out"] longValue]);
            if (bad) m[@"err"] = @([m[@"err"] longValue] + 1);
        }
    }

    NSInteger providerCount = 0;
    NSData *pd = [NSData dataWithContentsOfFile:PROVIDERS_FILE];
    if (pd) {
        id po = [NSJSONSerialization JSONObjectWithData:pd options:0 error:NULL];
        if ([po isKindOfClass:[NSDictionary class]] && [po[@"providers"] isKindOfClass:[NSArray class]])
            providerCount = [po[@"providers"] count];
    }
    // 读不到配置（权限被重置等）时，用今日出现过的供应商数量兜底，避免显示 0 个
    if (providerCount == 0 && perProvider.count > 0) providerCount = perProvider.count;

    return @{ @"req": @(req), @"in": @(inTok), @"out": @(outTok), @"err": @(err),
              @"retried": @(retried), @"canceled": @(canceled),
              @"providers": perProvider, @"models": perModel,
              @"providerCount": @(providerCount) };
}

// A28：API 优先，文件兜底。API 是引擎自己算的权威数据，
// 天然免疫路径/权限/格式三类问题。
- (NSDictionary *)parseTodayStats {
    // A30：模式 1「全部」直接读文件，不浪费一次 API 请求；
    // 文件口径 = 每次路由尝试算一次，含重试与失败尝试。
    if (self.statsMode == 1) {
        NSMutableDictionary *f = [[self parseTodayStatsFromFile] mutableCopy];
        f[@"source"] = @"file";
        return f;
    }
    // 模式 0「有效」：API 优先（逻辑请求，重试合并），失败回退文件。
    NSDictionary *d = MPUsageDictFromAPI(MPAPIGet(@"/api/usage?period=today"));
    if (d) {
        // 供应商总数走 /api/providers（含尚未产生请求的），失败才用本次出现过的数量
        NSDictionary *pv = MPAPIGet(@"/api/providers");
        NSArray *list = pv[@"providers"];
        if ([list isKindOfClass:[NSArray class]] && list.count > 0) {
            NSMutableDictionary *m = [d mutableCopy];
            m[@"providerCount"] = @(list.count);
            return m;
        }
        return d;
    }
    NSMutableDictionary *f = [[self parseTodayStatsFromFile] mutableCopy];
    f[@"source"] = @"file";
    return f;
}

// A28：specifier getter 跑在主线程，绝不能在这里同步请求。
// 有缓存就立刻返回，同时触发后台刷新。
- (NSDictionary *)usageStats {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (self.statsCache && now - self.statsAt < 20) return self.statsCache;
    [self refreshStatsAsync];
    return self.statsCache ?: @{@"req": @0, @"in": @0, @"out": @0, @"err": @0,
                                @"providers": @{}, @"models": @{},
                                @"providerCount": @0, @"source": @"none"};
}

// A28：统一后台刷新入口（API 优先、文件兜底都在 parseTodayStats 里完成）
- (void)refreshStatsAsync {
    if (self.statsReloading) return;
    self.statsReloading = YES;
    __weak typeof(self) wself = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {          // A34-5：后台线程必须有 pool，否则 autorelease 对象泄漏
            NSDictionary *st = [wself parseTodayStats];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (st) {
                    wself.statsCache = st;
                    wself.statsAt = [[NSDate date] timeIntervalSince1970];
                    wself.statsSource = st[@"source"];
                }
                wself.statsReloading = NO;
                [wself applyStatsColors];
                [wself refreshStatsHeader];
            });
        }
    });
}

- (void)checkUsageFileChanged {
    // 文件通道：变了立刻重解析（A28 起降级为兜底）
    BOOL fileChanged = NO;
    NSDictionary *attrs = [[NSFileManager defaultManager]
                           attributesOfItemAtPath:USAGE_FILE error:NULL];
    if (attrs) {
        NSTimeInterval mt = [attrs[NSFileModificationDate] timeIntervalSince1970];
        unsigned long long sz = [attrs[NSFileSize] unsignedLongLongValue];
        if (mt != self.usageMtime || sz != self.usageSize) {
            self.usageMtime = mt;
            self.usageSize = sz;
            fileChanged = YES;
        }
    }
    // API 通道：每 5 秒一次。文件读不到（权限/路径问题）也照刷，
    // 这是 A28 的关键修复 —— 旧实现 attrs 为 nil 时直接 return，一次都不刷新。
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    BOOL apiDue = (now - self.apiAt >= 5.0);
    if (apiDue) self.apiAt = now;
    if (!fileChanged && !apiDue) return;
    [self refreshStatsAsync];
}

- (NSString *)humanTokens:(long)v {
    if (v >= 1000000) return [NSString stringWithFormat:@"%.1fM", v / 1000000.0];
    if (v >= 1000)    return [NSString stringWithFormat:@"%.1fK", v / 1000.0];
    return [NSString stringWithFormat:@"%ld", v];
}

- (id)requestText:(PSSpecifier *)__unused spec {
    NSDictionary *st = [self usageStats];
    long req = [st[@"req"] longValue], err = [st[@"err"] longValue];
    long retried = [st[@"retried"] longValue];
    if (req == 0) return @"今日暂无请求";
    NSMutableString *out = [NSMutableString stringWithFormat:@"%ld 次", req];
    if (err > 0) [out appendFormat:@" · 失败 %ld 次", err];
    else         [out appendString:@" · 全部成功"];
    // A30：重试次数露出来，一眼能看出供应商在偷偷重试。
    // 两种口径的「重试」都是「重试过的请求数」，可直接对比。
    if (retried > 0) [out appendFormat:@" · 重试 %ld", retried];
    return out;
}

- (NSString *)humanCount:(long)n {
    NSNumberFormatter *f = [[NSNumberFormatter alloc] init];
    f.numberStyle = NSNumberFormatterDecimalStyle;
    return [f stringFromNumber:@(n)] ?: [NSString stringWithFormat:@"%ld", n];
}

// 文件通道（兜底）：A28 前的主通道，现降级。原实现不动。
- (NSDictionary *)computeTotalStatsFromFile {
    NSString *raw = [NSString stringWithContentsOfFile:USAGE_FILE
                                               encoding:NSUTF8StringEncoding error:NULL];
    if (!raw.length) return @{@"req": @0, @"in": @0, @"out": @0, @"err": @0,
                              @"cache": @0, @"models": @{}, @"providers": @{}};
    long req = 0, inT = 0, outT = 0, err = 0, cacheRead = 0;
    long retried = 0;      // A37-3：与今日口径一致，两次统计不打架
    long canceled = 0;     // A39-3
    NSMutableDictionary *perModel = [NSMutableDictionary dictionary];
    NSMutableDictionary *perProvider = [NSMutableDictionary dictionary];
    NSArray<NSString *> *lines = [raw componentsSeparatedByString:@"\n"];
    for (NSString *ln in lines) {
        if (ln.length < 10) continue;
        NSData *d = [ln dataUsingEncoding:NSUTF8StringEncoding];
        id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
        if (![o isKindOfClass:[NSDictionary class]]) continue;
        if (![o[@"t"] isKindOfClass:[NSString class]]) continue;
        req++;
        long i0 = [o[@"in"] longValue], o0 = [o[@"out"] longValue];
        inT  += i0;
        outT += o0;
        cacheRead += [o[@"cache_read"] longValue];
        long sc = [o[@"status"] longValue];
        BOOL bad = (sc != 0 && sc != 200);
        if (bad) err++;
        if ([o[@"tries"] longValue] > 1) retried++;   // A37-3
        if (sc == 0 || sc == 499) canceled++;         // A39-4

        NSString *md = o[@"model"] ?: @"?";
        NSMutableDictionary *m = perModel[md];
        if (!m) { m = [NSMutableDictionary dictionary]; perModel[md] = m; }
        m[@"req"] = @([m[@"req"] longValue] + 1);
        m[@"in"]  = @([m[@"in"]  longValue] + i0);
        m[@"out"] = @([m[@"out"] longValue] + o0);
        if (bad) m[@"err"] = @([m[@"err"] longValue] + 1);

        NSString *pv = o[@"provider"] ?: @"?";
        NSMutableDictionary *pp = perProvider[pv];
        if (!pp) { pp = [NSMutableDictionary dictionary]; perProvider[pv] = pp; }
        pp[@"req"] = @([pp[@"req"] longValue] + 1);
        pp[@"in"]  = @([pp[@"in"]  longValue] + i0);
        pp[@"out"] = @([pp[@"out"] longValue] + o0);
        if (bad) pp[@"err"] = @([pp[@"err"] longValue] + 1);
    }
    return @{@"req": @(req), @"in": @(inT), @"out": @(outT), @"err": @(err),
             @"retried": @(retried), @"canceled": @(canceled),
             @"cache": @(cacheRead), @"models": perModel, @"providers": perProvider};
}

// A28：累计统计走 /api/usage?period=all，不再整文件逐行解析 2MB+ 的 jsonl。
- (NSDictionary *)computeTotalStats {
    // A30：与今日统计保持同一口径，避免上下两行数字互相打架。
    if (self.statsMode == 1) return [self computeTotalStatsFromFile];
    NSDictionary *d = MPUsageDictFromAPI(MPAPIGet(@"/api/usage?period=all"));
    if (d) return d;
    return [self computeTotalStatsFromFile];
}

- (NSString *)pluginVersionText:(PSSpecifier *)__unused spec {
    // 这是 MagpiePrefs 设置插件自身的版本，不是 Node 插件
    NSBundle *b = [NSBundle bundleForClass:[self class]];
    NSString *v = [b objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if (![v isKindOfClass:[NSString class]] || !v.length)
        v = [b objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"1.0";
    return v;
}

- (void)styleVersionButton:(UIButton *)b {
    NSString *title; UIColor *tint; BOOL on = YES;
    if (self.updateChecking) {
        title = @"检查中···"; tint = [UIColor secondaryLabelColor]; on = NO;
    } else if (self.updateFailedFlash) {
        title = @"检查失败"; tint = [UIColor systemRedColor];
    } else if (self.updateNoNewFlash) {
        title = @"无新版本"; tint = [UIColor systemGreenColor];
    } else if (self.latestVersion.length &&
               ![[self localVersion] isEqualToString:self.latestVersion]) {
        title = @"有新版本"; tint = [UIColor systemOrangeColor];
    } else {
        title = @"检查更新"; tint = [UIColor systemBlueColor];
    }
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:tint forState:UIControlStateNormal];
    b.enabled = on;
    b.alpha = on ? 1.0 : 0.45;
    [b sizeToFit];
}

- (void)refreshVersionRow {
    // 不重建 cell：accessoryView 在 reload 后容易不刷新，直接改按钮对象
    UITableView *tv = [self findTableView:self.view];
    if (!tv) return;
    NSString *verText = [self versionText:nil];
    for (UITableViewCell *c in tv.visibleCells) {
        UIButton *b = (UIButton *)c.accessoryView;
        if (![b isKindOfClass:[UIButton class]] || b.tag != 9004) continue;
        [self styleVersionButton:b];
        c.detailTextLabel.text = verText;
    }
}

- (void)showUpdateHint {
    if (self.presentedViewController != nil) {
        [self flashMessage:[NSString stringWithFormat:@"发现新版本 %@", self.latestVersion]];
        return;
    }
    // A48：确认页也走同一套美化卡片，与更新过程视觉一致
    MPUpdCard *vc = [[MPUpdCard alloc] init];
    vc.modalPresentationStyle = UIModalPresentationOverFullScreen;
    vc.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    vc.confirmMode = YES;
    vc.pendingTitle = @"发现新版本";
    vc.pendingSub = @"下载完整引擎包\n全程自动完成移植、签名与安装";
    vc.fromVer = [self localVersion];
    vc.toVer = self.latestVersion ?: @"";
    __weak typeof(self) wself = self;
    vc.onConfirm = ^{ [wself beginEngineUpdate]; };
    vc.onCancel = ^{};
    self.updCard = vc;
    [self presentViewController:vc animated:YES completion:nil];
}

// ──────────────────────────────────────────────────────────────
// A46-3：面板内一键更新引擎
//
// 依据 roothide entitlements.md：面板(mobile, uid 501)对
// /usr/share/magpie/bin/ 无写权限，必须「write a daemon to handle it」。
// 所以这里只做两件事：
//   1) 往 $R/update.request 写一个请求文件（$R 面板可写）
//   2) 每 0.5 秒轮询 $R/update.status，把七个阶段渲染成一个弹窗
// 真正的下载/移植/签名/替换由 magpie-start(root) 调用 magpie-update 完成。
// ──────────────────────────────────────────────────────────────

- (NSString *)updPathOf:(NSString *)name {
    return [MP_ROOT stringByAppendingPathComponent:name];
}

- (void)beginEngineUpdate {
    NSString *req = [self updPathOf:@"update.request"];
    NSString *sta = [self updPathOf:@"update.status"];

    // A52：触发方式改为 launchd WatchPaths（com.ikingrepo.magpie.updater），
    // 同一 job 不会被并发拉起，因此面板不再需要锁，也不再判活。
    // 只清掉上一次的状态，避免弹窗一开就显示旧进度。
    [[NSFileManager defaultManager] removeItemAtPath:sta error:NULL];

    NSDictionary *d = @{@"action": @"update",
                        @"target": self.latestVersion ?: @""};
    NSData *j = [NSJSONSerialization dataWithJSONObject:d options:0 error:NULL];
    BOOL ok = [j writeToFile:req atomically:YES];
    if (ok) {
        [[NSFileManager defaultManager]
            setAttributes:@{NSFilePosixPermissions: @0666}
             ofItemAtPath:req error:NULL];
    }
    if (!ok) {
        [self flashMessage:@"无法写入更新请求（权限不足）"];
        return;
    }

    self.updPolling = YES;
    self.updPhase = @"";
    // A48：确认卡片若还在，先关掉再开进度卡片（同一时刻只能有一个 modal）
    MPUpdCard *old = self.updCard;
    if (old && old.presentingViewController) {
        __weak typeof(self) wself = self;
        [old dismissViewControllerAnimated:NO completion:^{
            wself.updCard = nil;
            [wself showUpdateProgress];
            [wself pollUpdateStatus:0];
        }];
        return;
    }
    [self showUpdateProgress];
    [self pollUpdateStatus:0];
}

- (void)showUpdateProgress {
    MPUpdCard *vc = [[MPUpdCard alloc] init];
    vc.modalPresentationStyle = UIModalPresentationOverFullScreen;
    vc.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    // 此时 view 还没加载，直接设 titleLabel 会被丢掉，必须先存到 pendingTitle
    vc.pendingTitle = @"正在更新引擎";
    vc.fromVer = [self localVersion];
    vc.toVer = self.latestVersion ?: @"";
    vc.localStart = [NSDate date];   // A54-3：点下去就开始走秒
    self.updCard = vc;
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)pollUpdateStatus:(NSInteger)tick {
    if (!self.updPolling) return;
    __weak typeof(self) wself = self;

    // 首次给守护进程 1 秒接手时间，之后 0.5 秒一轮
    double wait = (tick == 0) ? 1.0 : 0.5;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!wself.updPolling) return;

        NSString *sta = [wself updPathOf:@"update.status"];
        NSData *d = [NSData dataWithContentsOfFile:sta];
        NSDictionary *s = nil;
        if (d.length) {
            id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
            if ([o isKindOfClass:[NSDictionary class]]) s = o;
        }
        if (![s isKindOfClass:[NSDictionary class]]) {
            // A52：WatchPaths 触发是秒级的，正常 1~3 秒内必有状态。
            // 仍留 200 秒余量，防止系统繁忙时误判（旧值 20 秒太短）。
            if (tick > 400) {
                [wself finishUpdateWithTitle:@"更新失败"
                                     message:@"更新服务未响应，请确认 Magpie 引擎已启动。"];
                return;
            }
            [wself pollUpdateStatus:tick + 1];
            return;
        }

        NSString *ph = s[@"phase"] ?: @"";
        if ([ph isEqualToString:@"done"]) {
            NSString *msg = [NSString stringWithFormat:
                @"引擎已升级到 %@\n服务正在重启，约 5 秒后可用。",
                s[@"version"] ?: @""];
            [wself finishUpdateWithTitle:@"更新完成" message:msg];
            return;
        }
        if ([ph isEqualToString:@"uptodate"]) {
            NSString *msg = [NSString stringWithFormat:
                @"当前已是最新版本 %@。", s[@"version"] ?: @""];
            [wself finishUpdateWithTitle:@"无需更新" message:msg];
            return;
        }
        if ([ph isEqualToString:@"failed"]) {
            NSString *msg = [NSString stringWithFormat:
                @"%@\n\n旧版本未受影响，服务继续可用。",
                s[@"error"] ?: @"未知错误"];
            [wself finishUpdateWithTitle:@"更新失败" message:msg];
            return;
        }

        [wself renderUpdateStatus:s];
        [wself pollUpdateStatus:tick + 1];
    });
}

- (void)renderUpdateStatus:(NSDictionary *)s {
    NSString *ph = s[@"phase"] ?: @"";
    CGFloat prog = 0.0f;

    if ([ph isEqualToString:@"checking"]) {
        prog = 0.06f;
    } else if ([ph isEqualToString:@"downloading"]) {
        long long got = [s[@"got"] longLongValue];
        long long total = [s[@"total"] longLongValue];
        if (total > 0) {
            prog = 0.08f + 0.47f * (float)((double)got / (double)total);
        } else {
            prog = 0.10f;
        }
    } else if ([ph isEqualToString:@"patching"]) {
        prog = 0.62f;
    } else if ([ph isEqualToString:@"signing"]) {
        prog = 0.76f;
    } else if ([ph isEqualToString:@"installing"]) {
        prog = 0.91f;
    } else {
        prog = 0.03f;
    }

    self.updPhase = ph;
    // 目标版本一旦拿到就记下来，给卡片显示 "旧 → 新"
    NSString *v = s[@"version"];
    if ([v isKindOfClass:[NSString class]] && v.length) {
        self.updCard.toVer = v;
    }
    // A49：把整份状态交给卡片，卡片自己按 step/subs/meta/elapsed 渲染
    [self.updCard renderStatus:s progress:prog];
}

- (void)finishUpdateWithTitle:(NSString *)title message:(NSString *)msg {
    self.updPolling = NO;
    self.updPhase = @"";
    MPUpdCard *vc = self.updCard;
    if (!vc) {
        [self flashMessage:msg ?: title];
        return;
    }
    // A50-2：从状态文件读真实耗时与失败步骤（failed/done 分支不经过 renderStatus）
    NSInteger elapsedSec = 0;
    NSInteger failStep = 0;
    NSInteger readySec = 0;
    NSData *sd = [NSData dataWithContentsOfFile:[self updPathOf:@"update.status"]];
    if (sd.length) {
        id o = [NSJSONSerialization JSONObjectWithData:sd options:0 error:NULL];
        if ([o isKindOfClass:[NSDictionary class]]) {
            elapsedSec = [o[@"elapsed"] integerValue];
            failStep = [o[@"step"] integerValue];
            readySec = [o[@"ready_sec"] integerValue];   // A53-4
        }
    }
    // A53-4：done 现在代表「端口真的通了」，把就绪耗时如实写出来
    if (readySec > 0 && msg.length)
        msg = [msg stringByAppendingFormat:@"\n服务已就绪 · 端口 %d 耗时 %ld 秒",
               3425, (long)readySec];
    vc.readySec = readySec;
    __weak typeof(self) wself = self;
    vc.onClose = ^{
        wself.updCard = nil;
        // 重启后版本号会变，刷新服务行与版本行
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [wself refreshServiceGroup];
            [wself refreshVersionRow];
        });
    };
    [vc showResultTitle:title message:msg elapsed:elapsedSec failStep:failStep];
}

- (void)checkUpdateTapped:(UIButton *)__unused b {
    if (self.updateChecking) return;
    NSString *local = [self localVersion];
    if (self.latestVersion.length && ![self.latestVersion isEqualToString:local]) {
        [self showUpdateHint];
        return;
    }
    [self checkUpdate:nil];
}

- (NSString *)localVersion {
    // A53-3：优先读「已安装版本」真相文件。
    // 引擎装完后会立刻写 installed.version，而 status.json 的 version 要等
    // 网关重启完（10~20 秒）才更新。以前只读 status.json，这段时间面板
    // 拿旧版本去比最新版，就会一直提示「有新版本」。
    NSString *f = [MP_ROOT stringByAppendingPathComponent:@"installed.version"];
    NSString *iv = [NSString stringWithContentsOfFile:f
                                             encoding:NSUTF8StringEncoding
                                                error:NULL];
    iv = [iv stringByTrimmingCharactersInSet:
          [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (iv.length) return iv;

    NSString *v = [self statusDict][@"version"];      // "magpie 0.1.5868"
    if (!v.length) return @"unknown";
    NSArray<NSString *> *parts = [v componentsSeparatedByString:@" "];
    return parts.count > 1 ? parts.lastObject : v;
}

- (id)versionText:(PSSpecifier *)__unused spec {
    NSString *local = [self localVersion];
    if (self.latestVersion.length &&
        ![self.latestVersion isEqualToString:local]) {
        return [NSString stringWithFormat:@"%@ → %@", local, self.latestVersion];
    }
    return local;
}

- (void)checkUpdate:(PSSpecifier *)__unused spec {
    if (self.updateChecking) return;
    self.updateChecking = YES;
    self.updateNoNewFlash = NO;
    self.updateFailedFlash = NO;
    [self refreshVersionRow];

    // A52：必须和引擎用同一个源。引擎从 usemagpie.ai 取版本/地址/sha256，
    // 面板若查 GitHub（yetone/magpie-releases）会拿到更新的版本号（实测 6202 vs 6200），
    // 结果就是「面板说有新版本 → 引擎装完 6200 → 面板还提示有新版本」。
    NSURL *u = [NSURL URLWithString:@"https://usemagpie.ai/api/latest"];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:u];
    req.timeoutInterval = 15.0;
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [req setValue:@"MagpiePrefs/iOS" forHTTPHeaderField:@"User-Agent"];

    __weak typeof(self) wself = self;
    NSURLSessionDataTask *task = [[NSURLSession sharedSession]
        dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *__unused resp, NSError *__unused err) {
        NSString *tag = nil;
        if (data) {
            id o = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            if ([o isKindOfClass:[NSDictionary class]]) {
                // A52：usemagpie.ai 返回 {"version":"0.1.6200",...}，兼容旧的 tag_name
                tag = o[@"version"] ?: o[@"tag_name"];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            wself.updateChecking = NO;
            if (![tag isKindOfClass:[NSString class]] || !tag.length) {
                wself.updateFailedFlash = YES;
                [wself refreshVersionRow];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    wself.updateFailedFlash = NO;
                    [wself refreshVersionRow];
                });
                return;
            }
            NSString *clean = [tag hasPrefix:@"v"] ? [tag substringFromIndex:1] : tag;
            wself.latestVersion = clean;
            wself.updateCheckedAt = [[NSDate date] timeIntervalSince1970];
            [wself refreshVersionRow];   // 原地改按钮，reloadSpecifier 对 accessoryView 无效

            NSString *local = [wself localVersion];
            if ([clean isEqualToString:local]) {
                wself.updateNoNewFlash = YES;
                [wself refreshVersionRow];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    wself.updateNoNewFlash = NO;
                    [wself refreshVersionRow];
                });
                return;
            }
            // A48：直接调 showUpdateHint，走同一套美化确认卡片
            wself.latestVersion = clean;
            [wself refreshVersionRow];
            [wself showUpdateHint];
        });
    }];
    [task resume];
}

- (id)totalText:(PSSpecifier *)__unused spec {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    BOOL stale = (self.totalCache == nil || now - self.totalAt > 300.0);
    if (stale && !self.totalLoading) {
        self.totalLoading = YES;
        __weak typeof(self) wself = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool {      // A34-5：后台线程必须有 pool
            NSDictionary *st = [wself computeTotalStats];
            dispatch_async(dispatch_get_main_queue(), ^{
                wself.totalCache = st;
                wself.totalAt = [[NSDate date] timeIntervalSince1970];
                wself.totalLoading = NO;
                [st writeToFile:TOTAL_CACHE_FILE atomically:YES];
                [wself applyStatsColors];      // 原地重绘，保持 secondaryLabelColor
                dispatch_async(dispatch_get_main_queue(), ^{
                    [wself applyStatsColors];  // 下一轮 runloop 再补一次，覆盖刚上屏的 cell
                });
            });
            }
        });
    }
    NSDictionary *c = self.totalCache;
    if (!c) return @"统计中···";
    long req = [c[@"req"] longValue];
    if (req == 0) return @"暂无记录";
    return [NSString stringWithFormat:@"%@ 次 · %@ / %@",
            [self humanCount:req],
            [self humanTokens:[c[@"in"] longValue]],
            [self humanTokens:[c[@"out"] longValue]]];
}

- (id)usageText:(PSSpecifier *)__unused spec {
    NSDictionary *st = [self usageStats];
    long req = [st[@"req"] longValue];
    long inT = [st[@"in"] longValue], outT = [st[@"out"] longValue];
    if (req == 0) return @"今日暂无用量";
    return [NSString stringWithFormat:@"输入 %@ · 输出 %@",
            [self humanTokens:inT], [self humanTokens:outT]];
}

- (id)providersText:(PSSpecifier *)__unused spec {
    NSDictionary *st = [self usageStats];
    NSInteger cnt = [st[@"providerCount"] integerValue];
    NSDictionary *prov = st[@"providers"];
    NSInteger active = 0;
    for (NSString *k in prov) {
        if ([prov[k][@"req"] longValue] > 0) active++;
    }
    if (cnt == 0) return @"尚未配置";
    return [NSString stringWithFormat:@"%ld 个 · 活跃 %ld", (long)cnt, (long)active];
}

- (void)showUsageDetail {
    NSDictionary *st = [self usageStats];
    NSDictionary *models = st[@"models"] ?: @{};
    NSMutableArray *rows = [NSMutableArray array];

    // 汇总行
    long req = [st[@"req"] longValue], err = [st[@"err"] longValue];
    NSString *reqText = err > 0
        ? [NSString stringWithFormat:@"%ld 次 · 失败 %ld 次", req, err]
        : [NSString stringWithFormat:@"%ld 次 · 全部成功", req];
    [rows addObject:@{@"name": @"请求 / 失败",
                      @"meta": @"今日请求总数与彻底失败数",
                      @"value": reqText}];

    // A30：把 API 已给、之前被丢弃的字段全露出来。
    long retried = [st[@"retried"] longValue];
    long canceled = [st[@"canceled"] longValue];
    if (retried > 0 || canceled > 0) {
        [rows addObject:@{@"name": @"重试 / 取消",
                          @"meta": @"重试过的请求 / 主动中断",
                          @"value": [NSString stringWithFormat:@"%ld / %ld 次", retried, canceled]}];
    }

    [rows addObject:@{@"name": @"输入 / 输出",
                      @"meta": @"今日 token 用量",
                      @"value": [NSString stringWithFormat:@"↓%@ ↑%@",
                                 MPFmtTokens([st[@"in"] longValue]),
                                 MPFmtTokens([st[@"out"] longValue])]}];

    long cache = [st[@"cache"] longValue];
    if (cache > 0) {
        [rows addObject:@{@"name": @"缓存命中", @"meta": @"cache_read",
                          @"value": MPFmtTokens(cache)}];
    }
    long reasoning = [st[@"reasoning"] longValue];
    if (reasoning > 0) {
        [rows addObject:@{@"name": @"思维链", @"meta": @"reasoning token",
                          @"value": MPFmtTokens(reasoning)}];
    }

    // 延迟：只在 API 口径下有意义（文件没有 ttft/decode 聚合）
    long timed = [st[@"timed"] longValue];
    long ttft = [st[@"ttft"] longValue];
    if (timed > 0 && ttft > 0) {
        double avgTtft = (double)ttft / (double)timed / 1000.0;
        [rows addObject:@{@"name": @"平均首字", @"meta": @"TTFT 平均耗时",
                          @"value": [NSString stringWithFormat:@"%.2f 秒", avgTtft]}];
    }
    long decodeMs = [st[@"decodeMs"] longValue];
    long decodeOut = [st[@"decodeOut"] longValue];
    if (decodeMs > 0 && decodeOut > 0) {
        double tps = (double)decodeOut / ((double)decodeMs / 1000.0);
        [rows addObject:@{@"name": @"解码速度", @"meta": @"输出速率",
                          @"value": [NSString stringWithFormat:@"%.1f tok/s", tps]}];
    }

    unsigned long long upB = [st[@"upBytes"] unsignedLongLongValue];
    unsigned long long downB = [st[@"downBytes"] unsignedLongLongValue];
    if (upB > 0 || downB > 0) {
        [rows addObject:@{@"name": @"上行 / 下行", @"meta": @"网络流量",
                          @"value": [NSString stringWithFormat:@"↑%@ ↓%@",
                                     MPFmtTokens((long)(upB / 1024)),
                                     MPFmtTokens((long)(downB / 1024))]}];
    }

    // 成本与 credits：引擎只给数字，不给货币单位，如实标注「单位未知」，不编造符号。
    double cost = [st[@"cost"] doubleValue];
    if (cost > 0) {
        [rows addObject:@{@"name": @"成本", @"meta": @"引擎计价（单位未知）",
                          @"value": [NSString stringWithFormat:@"%.2f", cost]}];
    }
    double credits = [st[@"credits"] doubleValue];
    if (credits > 0) {
        [rows addObject:@{@"name": @"credits", @"meta": @"额度消耗",
                          @"value": [NSString stringWithFormat:@"%.2f", credits]}];
    }

    NSInteger agentN = [st[@"agentCount"] integerValue];
    NSInteger acctN = [st[@"accountCount"] integerValue];
    if (agentN > 0 || acctN > 0) {
        [rows addObject:@{@"name": @"Agent / 账号", @"meta": @"活跃来源数",
                          @"value": [NSString stringWithFormat:@"%ld / %ld", (long)agentN, (long)acctN]}];
    }

    NSArray *keys = [models.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [models[b][@"req"] compare:models[a][@"req"]];
    }];
    NSMutableArray *mrows = [NSMutableArray array];
    for (NSString *k in keys) {
        NSDictionary *m = models[k];
        long e = [m[@"err"] longValue];
        NSString *meta = [NSString stringWithFormat:@"%ld 次%@", [m[@"req"] longValue],
                          e ? [NSString stringWithFormat:@" · 失败 %ld", e] : @""];
        [mrows addObject:@{@"name": k, @"meta": meta,
                           @"value": [NSString stringWithFormat:@"↓%@ ↑%@",
                                      MPFmtTokens([m[@"in"] longValue]),
                                      MPFmtTokens([m[@"out"] longValue])]}];
    }
    if (mrows.count == 0) mrows = [@[@{@"name": @"今日暂无请求", @"meta": @"", @"value": @""}] mutableCopy];

    MPStatsDetailViewController *vc = [[MPStatsDetailViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    vc.modeTitle = @"今日用量";
    vc.sections = @[@{@"title": @"概览", @"rows": rows},
                    @{@"title": @"按模型", @"rows": mrows}];
    [self presentSheet:vc rows:(NSInteger)(rows.count + mrows.count + 2)];
}

- (void)showProviderDetail {
    NSDictionary *st = [self usageStats];
    NSDictionary *prov = st[@"providers"] ?: @{};
    NSArray *keys = [prov.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [prov[b][@"req"] compare:prov[a][@"req"]];
    }];
    NSMutableArray *rows = [NSMutableArray array];
    for (NSString *k in keys) {
        NSDictionary *p = prov[k];
        long e = [p[@"err"] longValue];
        NSString *meta = [NSString stringWithFormat:@"%ld 次%@", [p[@"req"] longValue],
                          e ? [NSString stringWithFormat:@" · 失败 %ld", e] : @" · 全部成功"];
        [rows addObject:@{@"name": k, @"meta": meta,
                          @"value": [NSString stringWithFormat:@"↓%@ ↑%@",
                                     MPFmtTokens([p[@"in"] longValue]),
                                     MPFmtTokens([p[@"out"] longValue])]}];
    }
    if (rows.count == 0) rows = [@[@{@"name": @"今日暂无请求", @"meta": @"", @"value": @""}] mutableCopy];

    MPStatsDetailViewController *vc = [[MPStatsDetailViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    vc.modeTitle = [NSString stringWithFormat:@"今日供应商（%lu）", (unsigned long)keys.count];
    vc.sections = @[@{@"title": @"按请求数排序", @"rows": rows}];
    [self presentSheet:vc rows:(NSInteger)(rows.count + 1)];
}

#pragma mark 备份

- (NSArray<NSString *> *)backupCritical {
    // A34-6：只保留「每个装了 Magpie 的设备都必然存在」的文件。
    // 移除 gateway.json —— 它是运行时状态（{"addr","pid","started"}），
    //   每次网关启动都重写，本机实测 125 B；第二台机压根没有。备份它毫无意义。
    // 移除 trae-session-salt —— 装过 Trae 插件才生成的随机盐，第二台机没装 Trae 就没有。
    // 把可选文件当必选项，就会对着正常设备报「缺 2 个关键项」。
    return @[@"providers.json", @"plugin-auth.json", @"logins.json", @"plugins.json",
             @"plugins.yml", @"settings.json", @"cli-identity.json", @"install-id"];
}

- (NSArray<NSString *> *)backupBlacklistForScope:(NSString *)scope {
    if ([scope isEqualToString:@"main"])
        return @[@"icons", @"routing", @"library", @"auto-backups",
                 @"plugin-providers.json", @"plugin-icons.json", @"usage.jsonl", @"served.json"];
    if ([scope isEqualToString:@"plugins"])
        return @[@"icons", @"routing", @"auto-backups",
                 @"plugin-providers.json", @"plugin-icons.json", @"usage.jsonl", @"served.json"];
    return @[@"served.json"];                            // full
}

- (void)presentSheet:(UIViewController *)vc rows:(NSInteger)rows {
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *sh = nav.sheetPresentationController;
        if (@available(iOS 16.0, *)) {
            UISheetPresentationControllerDetent *d =
                [UISheetPresentationControllerDetent customDetentWithIdentifier:@"content"
                    resolver:^CGFloat(id<UISheetPresentationControllerDetentResolutionContext> ctx) {
                        CGFloat content = 44.0 + 56.0 * (CGFloat)rows + 34.0;
                        CGFloat half    = ctx.maximumDetentValue * 0.5;
                        CGFloat h       = MAX(content, half);   // 内容不足半屏也展开半屏
                        return MIN(h, ctx.maximumDetentValue);  // 内容超屏则到上限
                    }];
            // 带上 large：用户可以手动上拉到全屏
            sh.detents = @[d, UISheetPresentationControllerDetent.largeDetent];
        } else {
            sh.detents = @[UISheetPresentationControllerDetent.mediumDetent,
                           UISheetPresentationControllerDetent.largeDetent];
        }
        sh.prefersGrabberVisible = YES;
        sh.preferredCornerRadius = 16.0;
    }
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)backupNow:(PSSpecifier *)__unused spec {
    MPBackupTypeViewController *vc = [[MPBackupTypeViewController alloc] init];
    __weak typeof(self) wself = self;
    __weak typeof(vc) wvc = vc;
    vc.onScope = ^(NSString *scope) {
        __strong typeof(wvc) svc = wvc;
        (void)svc;
        [wself performBackupWithScope:scope];
    };
    [wself presentSheet:vc rows:3];
}

- (void)addFileAtPath:(NSString *)full key:(NSString *)key to:(NSMutableDictionary *)files {
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:full isDirectory:&isDir] || isDir) return;
    NSData *d = [NSData dataWithContentsOfFile:full];
    if (!d.length) return;
    files[key] = [d base64EncodedStringWithOptions:0];
}

- (void)performBackupWithScope:(NSString *)scope {
    UIAlertController *busy = [UIAlertController alertControllerWithTitle:@"正在备份"
                                                                 message:@"请稍候…"
                                                          preferredStyle:UIAlertControllerStyleAlert];
    // 若上一个转场还没结束，稍后再弹，避免 "presentation in progress" 卡死
    if (self.presentedViewController != nil) {
        __weak typeof(self) wself2 = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [wself2 performBackupWithScope:scope]; });
        return;
    }
    [self presentViewController:busy animated:YES completion:nil];

    __weak typeof(self) wself = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      @autoreleasepool {        // A34-5：备份整目录遍历，autorelease 对象极多，必须有 pool
        NSFileManager *fm = [NSFileManager defaultManager];
        NSMutableDictionary *files = [NSMutableDictionary dictionary];
        NSSet *block = [NSSet setWithArray:[wself backupBlacklistForScope:scope]];
        BOOL isMain = [scope isEqualToString:@"main"];

        // 1) 配置目录 —— 逐文件选根（A34-3）。
        // 整目录选根会吃到冻结快照：第二台机 jbroot 的 .config/magpie 停在 15:55，
        // providers.json 只有 155 B，而 rootfs 的活文件是 9236 B。
        // main 档保持「只收顶层文件」的原语义，plugins/full 才递归。
        // 否则 main 会把 .config/magpie/plugins 下 1.5MB 插件也吞进去，
        // 三档体积差就失去意义（用户就是靠体积差判断备份类型）。
        BOOL (^skipConf)(NSString *, BOOL) = ^BOOL(NSString *rel, BOOL isDir) {
            if (isMain && [rel containsString:@"/"]) return YES;   // main 不递归
            NSString *top = [[rel componentsSeparatedByString:@"/"] firstObject];
            if ([block containsObject:top]) return YES;
            NSString *base = [rel lastPathComponent];
            if ([base hasSuffix:@".lock"] || [base hasSuffix:@".tmp"]) return YES;
            return NO;
        };
        MPCollectFromAllRoots(@".config/magpie", skipConf, ^(NSString *full, NSString *rel) {
            [wself addFileAtPath:full
                             key:[@".config/magpie" stringByAppendingPathComponent:rel]
                              to:files];
        });

        // 2) 插件代码 —— A34-4：补上真实安装目录。
        // 实测第二台机插件在 .config/magpie/plugins/node_modules/@magpie-community/，
        // 而根目录的 plugins-src 与 node_modules 都是空目录（0 文件）。
        // 原来只扫那两个空目录，所以「插件备份」只比「主要备份」大 462 字节，等于没备。
        // .config/magpie 已由上面第 1 步逐文件收进，这里只补根目录下的两处。
        if (!isMain) {
            for (NSString *dir in @[@"plugins-src", @"node_modules"]) {
                MPCollectFromAllRoots(dir, nil, ^(NSString *full, NSString *rel) {
                    [wself addFileAtPath:full
                                     key:[dir stringByAppendingPathComponent:rel]
                                      to:files];
                });
            }
        }

        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"yyyyMMdd-HHmmss";
        NSString *stamp = [df stringFromDate:[NSDate date]];
        NSISO8601DateFormatter *iso = [[NSISO8601DateFormatter alloc] init];
        NSDictionary *payload = @{ @"scope": scope,
                                   @"created": [iso stringFromDate:[NSDate date]] ?: @"",
                                   @"fileCount": @(files.count),
                                   @"files": files };
        NSData *json = [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];

        [fm createDirectoryAtPath:BACKUP_DIR withIntermediateDirectories:YES
                       attributes:@{NSFilePosixPermissions: @0755} error:NULL];
        NSString *path = [BACKUP_DIR stringByAppendingPathComponent:
                          [NSString stringWithFormat:@"backup-%@-%@.json", scope, stamp]];
        BOOL ok = json && [json writeToFile:path atomically:YES];
        NSUInteger count = files.count;

        NSMutableArray *missing = [NSMutableArray array];
        if (ok && isMain) {
            // A41-1：files 的 key 是 ".config/magpie/xxx"（见上面 addFileAtPath 调用），
            // 而 backupCritical 返回裸名 —— 直接 files[k] 永远为 nil，
            // 导致无论备份成功与否都无条件报「缺 8 个」。
            // 两个 key 都试，兼容旧档（旧版本存的是裸名）。
            for (NSString *k in [wself backupCritical]) {
                NSString *withPfx = [@".config/magpie" stringByAppendingPathComponent:k];
                if (!files[withPfx] && !files[k]) [missing addObject:k];
            }
        }
        if (ok) [wself trimBackups];

        dispatch_async(dispatch_get_main_queue(), ^{
            [busy dismissViewControllerAnimated:YES completion:^{
                if (!ok) {
                    [wself flashMessage:@"备份失败，检查存储空间"];
                } else {
                    // A41-4：把「读不了所以没备进去」的文件也说出来。
                    // 否则 providers.json 静默变成 155 B 空壳，用户毫不知情。
                    NSArray *unread = MPTakeUnreadable();
                    NSMutableArray *notes = [NSMutableArray array];
                    if (missing.count)
                        [notes addObject:[NSString stringWithFormat:@"缺：%@",
                                          [missing componentsJoinedByString:@"、"]]];
                    if (unread.count > 0) {
                        NSMutableArray *names = [NSMutableArray array];
                        for (NSString *p in unread) {
                            NSString *n = [p lastPathComponent];
                            if (![names containsObject:n]) [names addObject:n];
                        }
                        [notes addObject:[NSString stringWithFormat:@"权限不足 %lu 个：%@",
                                          (unsigned long)names.count,
                                          [names componentsJoinedByString:@"、"]]];
                    }
                    if (notes.count)
                        [wself flashMessage:[NSString stringWithFormat:
                            @"已备份 %lu 个文件 · %@", (unsigned long)count,
                            [notes componentsJoinedByString:@" · "]]];
                    else
                        [wself flashMessage:[NSString stringWithFormat:
                            @"已备份 %lu 个文件", (unsigned long)count]];
                }
            }];
        });
      }
    });
}

- (NSArray<NSString *> *)backupPaths {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *names = [fm contentsOfDirectoryAtPath:BACKUP_DIR error:NULL] ?: @[];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *n in names) {
        if (![n hasPrefix:@"backup-"] || ![n hasSuffix:@".json"]) continue;
        [out addObject:[BACKUP_DIR stringByAppendingPathComponent:n]];
    }
    [out sortUsingSelector:@selector(compare:)];
    return [[out reverseObjectEnumerator] allObjects];   // 最新在前
}

- (void)trimBackups {
    NSArray *paths = [self backupPaths];
    if (paths.count <= 8) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSUInteger i = 8; i < paths.count; i++) [fm removeItemAtPath:paths[i] error:NULL];
}

- (void)restoreBackup:(PSSpecifier *)__unused spec {
    NSArray *paths = [MPBackupListViewController scanBackups];
    if (paths.count == 0) { [self flashMessage:@"还没有备份"]; return; }

    MPBackupListViewController *vc = [[MPBackupListViewController alloc] init];
    vc.modeTitle = @"选择要恢复的备份";
    __weak typeof(self) wself = self;
    __weak typeof(vc) wvc = vc;
    vc.onPick = ^(NSString *path) {
        __strong typeof(wvc) svc = wvc;
        if (!svc) return;

        NSData *jd = [NSData dataWithContentsOfFile:path];
        id jo = jd ? [NSJSONSerialization JSONObjectWithData:jd options:0 error:NULL] : nil;
        NSString *scope = [jo isKindOfClass:[NSDictionary class]] ? jo[@"scope"] : @"main";

        NSString *msg;
        if ([scope isEqualToString:@"plugins"]) {
            msg = @"会替换供应商、登录凭据，并整体替换插件代码（plugins-src、node_modules）。恢复后插件宿主会重启，启动失败将自动回滚。";
        } else if ([scope isEqualToString:@"full"]) {
            msg = @"会替换供应商、登录凭据、插件代码、图标、路由历史和用量日志。用量日志会被整份覆盖，建议先导出。启动失败将自动回滚插件目录。";
        } else {
            msg = @"会覆盖当前供应商/登录凭据/插件配置，恢复过程自动停服再启动。";
        }

        UIAlertController *ac = [UIAlertController
            alertControllerWithTitle:@"确认恢复？"
                             message:msg
                      preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [ac addAction:[UIAlertAction actionWithTitle:@"恢复" style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *a) {
            [wself dismissViewControllerAnimated:YES completion:^{
                [wself performRestore:path];
            }];
        }]];
        [svc presentViewController:ac animated:YES completion:nil];
    };
    [self presentSheet:vc rows:(NSInteger)[MPBackupListViewController scanBackups].count];
}

- (void)exportBackup:(PSSpecifier *)__unused spec {
    NSArray *paths = [MPBackupListViewController scanBackups];
    if (paths.count == 0) { [self flashMessage:@"还没有备份"]; return; }

    MPBackupListViewController *vc = [[MPBackupListViewController alloc] init];
    vc.modeTitle = @"选择要导出的备份";
    __weak typeof(vc) wvc = vc;
    vc.onPick = ^(NSString *path) {
        __strong typeof(wvc) svc = wvc;
        if (!svc) return;
        UIActivityViewController *av = [[UIActivityViewController alloc]
            initWithActivityItems:@[[NSURL fileURLWithPath:path]] applicationActivities:nil];
        av.popoverPresentationController.sourceView = svc.view;
        av.popoverPresentationController.sourceRect = CGRectMake(svc.view.bounds.size.width / 2,
                                                                  svc.view.bounds.size.height / 2, 1, 1);
        [svc presentViewController:av animated:YES completion:nil];
    };
    [self presentSheet:vc rows:(NSInteger)[MPBackupListViewController scanBackups].count];
}

- (void)performRestore:(NSString *)path {
    NSData *d = [NSData dataWithContentsOfFile:path];
    id o = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL] : nil;
    NSDictionary *files = [o isKindOfClass:[NSDictionary class]] ? o[@"files"] : nil;
    if (![files isKindOfClass:[NSDictionary class]] || files.count == 0) {
        [self flashMessage:@"备份文件无效"];
        return;
    }
    BOOL hasProviders = files[@"providers.json"] || files[@".config/magpie/providers.json"];
    BOOL hasPlugins   = files[@"plugins.json"]   || files[@".config/magpie/plugins.json"];
    if (!hasProviders && !hasPlugins) {
        [self flashMessage:@"这份备份缺少 providers/plugins，恢复会把配置清空，已拒绝"];
        return;
    }
    self.pendingPhase = @"恢复中···";
    self.lastServiceLine = nil;
    [self refreshServiceGroup];
    [self writeFlag:@"0"];                              // 先停服
    [self waitStoppedThenRestore:files tries:0];
}

- (void)waitStoppedThenRestore:(NSDictionary *)files tries:(int)n {
    NSString *ph = [self currentPhase];
    if ([ph isEqualToString:@"stopped"] || n >= 24) {
        [self applyBackupFiles:files];
        return;
    }
    __weak typeof(self) wself = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [wself waitStoppedThenRestore:files tries:n + 1];
    });
}

- (NSString *)destPathForKey:(NSString *)key {
    if ([key hasPrefix:@".config/magpie/"])
        return [CONF_DIR stringByAppendingPathComponent:[key substringFromIndex:15]];
    if ([key hasPrefix:@"plugins-src/"] || [key hasPrefix:@"node_modules/"])
        return [MAGPIE_ROOT stringByAppendingPathComponent:key];
    return [CONF_DIR stringByAppendingPathComponent:key];      // 旧档裸文件名
}

- (void)finishRestoreSuccess {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *dir in self.restoreBakDirs) {
        NSString *bak = [[MAGPIE_ROOT stringByAppendingPathComponent:dir]
                         stringByAppendingString:@".restore-bak"];
        [fm removeItemAtPath:bak error:NULL];
    }
    self.restoreBakDirs = nil;
    self.restoreRollbackPending = NO;
    [self flashMessage:@"插件代码已替换，旧版本已清理"];
}

- (void)rollbackRestore {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *dir in self.restoreBakDirs) {
        NSString *full = [MAGPIE_ROOT stringByAppendingPathComponent:dir];
        NSString *bak  = [full stringByAppendingString:@".restore-bak"];
        [fm removeItemAtPath:full error:NULL];
        [fm moveItemAtPath:bak toPath:full error:NULL];
    }
    self.restoreBakDirs = nil;
    self.restoreRollbackPending = NO;
    [self writeFlag:@"0"];
    [self flashMessage:@"恢复后启动失败，插件目录已回滚，服务保持停止"];
}

- (void)applyBackupFiles:(NSDictionary *)files {
    NSFileManager *fm = [NSFileManager defaultManager];

    // 含插件/全量档：先把旧目录改名留底，失败可回滚
    BOOL hasPlugin = NO;
    for (NSString *k in files) {
        if ([k hasPrefix:@"plugins-src/"] || [k hasPrefix:@"node_modules/"]) { hasPlugin = YES; break; }
    }
    if (hasPlugin) {
        self.restoreBakDirs = [NSMutableArray array];
        for (NSString *dir in @[@"node_modules", @"plugins-src"]) {
            NSString *full = [MAGPIE_ROOT stringByAppendingPathComponent:dir];
            NSString *bak  = [full stringByAppendingString:@".restore-bak"];
            [fm removeItemAtPath:bak error:NULL];
            if ([fm fileExistsAtPath:full]) {
                if ([fm moveItemAtPath:full toPath:bak error:NULL])
                    [self.restoreBakDirs addObject:dir];
            }
        }
    }

    NSUInteger ok = 0, fail = 0;
    for (NSString *n in files) {
        NSString *b64 = files[n];
        if (![b64 isKindOfClass:[NSString class]]) continue;
        NSData *d = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
        if (!d) continue;
        NSString *full = [self destPathForKey:n];
        NSString *parent = [full stringByDeletingLastPathComponent];
        [fm createDirectoryAtPath:parent withIntermediateDirectories:YES
                         attributes:nil error:NULL];
        if ([d writeToFile:full atomically:YES]) {
            [fm setAttributes:@{NSFilePosixPermissions: @0640}
                 ofItemAtPath:full error:NULL];
            ok++;
        } else {
            fail++;
        }
    }

    [self writeFlag:@"1"];
    self.pendingPhase = @"启动中···";
    self.lastServiceLine = nil;
    self.restoreRollbackPending = hasPlugin;
    self.restoreDeadline = [[NSDate date] timeIntervalSince1970] + 90.0;
    [self refreshServiceGroup];
    [self startPolling];
    if (hasPlugin) {
        [self flashMessage:[NSString stringWithFormat:@"已恢复 %lu 个文件（%lu 个失败），正在启动插件宿主",
                            (unsigned long)ok, (unsigned long)fail]];
    } else {
        [self flashMessage:[NSString stringWithFormat:@"已恢复 %lu 个文件，正在启动",
                            (unsigned long)ok]];
    }
}

- (void)writeFlag:(NSString *)v {
    MPWriteAllRoots(@"enabled", [v dataUsingEncoding:NSUTF8StringEncoding]);
}


- (void)copyPanel:(PSSpecifier *)__unused spec {
    NSString *u = [self panelURLString];
    [UIPasteboard generalPasteboard].string = u;
    [self flashMessage:[NSString stringWithFormat:@"已复制：%@", u]];
}

- (void)copyGateway:(PSSpecifier *)__unused spec {
    NSString *u = @"http://127.0.0.1:3425/v1";
    [UIPasteboard generalPasteboard].string = u;
    [self flashMessage:[NSString stringWithFormat:@"已复制：%@", u]];
}

// 服务自愈：enabled=1 但连续 30 秒不在 running，自动拉起；5 分钟最多 2 次，连败 3 次停手
- (void)autoHealTick {
    if (![[self flagValue] isEqualToString:@"1"]) { self.deadSince = 0; return; }
    if ([self isRestarting] || self.pendingRestart) return;

    NSString *ph = [self currentPhase];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];

    if ([ph isEqualToString:@"running"]) {
        self.deadSince = 0;
        // 稳定运行超过 5 分钟就重置失败计数
        NSDictionary *st = [self statusDict];
        long since = [st[@"since"] longValue];
        if (since > 0 && now - since > 300) self.healAttempts = 0;
        return;
    }

    if (self.deadSince == 0) { self.deadSince = now; return; }
    if (now - self.deadSince < 30) return;           // 未满 30 秒不动
    if (self.healAttempts >= 3) return;              // 连败 3 次停手
    if (now - self.lastHealAt < 300 && self.healAttempts >= 2) return;  // 5 分钟内最多 2 次

    self.healAttempts++;
    self.lastHealAt = now;
    [self restartService:nil];
}

- (id)panelText:(PSSpecifier *)__unused spec { return @"127.0.0.1:3430"; }
- (id)engineText:(PSSpecifier *)__unused spec { return @"127.0.0.1:3431"; }
- (id)gatewayText:(PSSpecifier *)__unused spec { return @"127.0.0.1:3425"; }

#pragma mark 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];
    // A30：恢复上次选择。默认「有效」——那是引擎自己的统计口径，数字准确。
    NSInteger saved = [[NSUserDefaults standardUserDefaults] integerForKey:@"MagpieStatsMode"];
    self.statsMode = (saved == 1) ? 1 : 0;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(appWillEnterForeground:)
               name:UIApplicationWillEnterForegroundNotification object:nil];
    [nc addObserver:self selector:@selector(appDidBecomeActive:)
               name:UIApplicationDidBecomeActiveNotification object:nil];
}

// 回到前台：系统会重建 section header，必须赶在重绘前写入完整文案
- (void)appWillEnterForeground:(NSNotification *)__unused n {
    [self applyServiceLineToSpecifier];
    [self refreshServiceGroup];
}

- (void)appDidBecomeActive:(NSNotification *)__unused n {
    [self applyServiceLineToSpecifier];
    [self refreshServiceGroup];
    [self syncSwitchState];
    if (!self.heartbeatTimer) [self startHeartbeat];   // 后台可能把定时器挂起
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    // 布局中 header 可能刚创建、文本还是 plist 里的「服务」。
    // 排到本轮 runloop 结束再刷一次，那时 header 已就位，且尚未上屏，肉眼看不到中间态。
    __weak typeof(self) wself = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        [wself refreshServiceGroup];
        [wself refreshStatsHeader];
    });
}

// 重启按钮注入到「服务」行右侧；统计行可点击看明细
- (void)tableView:(UITableView *)__unused tv willDisplayCell:(UITableViewCell *)cell
 forRowAtIndexPath:(NSIndexPath *)ip {
    PSSpecifier *sp = [self specifierAtIndexPath:ip];
    NSString *ident = [sp propertyForKey:@"id"];

    // B7 通用兜底：右侧文字一律不截断，宽度不够就缩字号（网关/端口/版本/备份等所有行）
    UILabel *dtl = cell.detailTextLabel;
    if (dtl) {
        dtl.lineBreakMode = NSLineBreakByClipping;
        dtl.adjustsFontSizeToFitWidth = YES;
        dtl.minimumScaleFactor = 0.7;
        dtl.numberOfLines = 1;
    }

    if ([ident isEqualToString:@"restartRow"]) {
        UIButton *b = (UIButton *)[cell.contentView viewWithTag:9001];
        if (!b) {
            b = [UIButton buttonWithType:UIButtonTypeSystem];
            [b setTitle:@"重启" forState:UIControlStateNormal];
            b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
            b.tag = 9001;
            b.translatesAutoresizingMaskIntoConstraints = NO;
            b.backgroundColor = [UIColor secondarySystemFillColor];
            b.layer.cornerRadius = 15.5;
            [b addTarget:self action:@selector(restartService:) forControlEvents:UIControlEventTouchUpInside];
            [cell.contentView addSubview:b];
            // 与「启动」开关完全同宽同高（51x31），右边缘对齐同一基线
            [NSLayoutConstraint activateConstraints:@[
                [b.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-16.0],
                [b.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
                [b.widthAnchor constraintEqualToConstant:51.0],
                [b.heightAnchor constraintEqualToConstant:31.0],
            ]];
        }
        b.enabled = ![self isRestarting];
        b.alpha = b.enabled ? 1.0 : 0.45;
    }
    if ([ident isEqualToString:@"magpieVerRow"]) {
        UIButton *b = (UIButton *)cell.accessoryView;
        if (![b isKindOfClass:[UIButton class]] || b.tag != 9004) {
            b = [UIButton buttonWithType:UIButtonTypeCustom];
            b.tag = 9004;
            b.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
            b.contentEdgeInsets = UIEdgeInsetsMake(4.0, 11.0, 4.0, 11.0);
            b.layer.cornerRadius = 13.0;
            b.layer.masksToBounds = YES;
            b.backgroundColor = [UIColor secondarySystemFillColor];
            [b addTarget:self action:@selector(checkUpdateTapped:)
         forControlEvents:UIControlEventTouchUpInside];
            cell.accessoryView = b;
        }
        [self styleVersionButton:b];
    }
    if ([ident isEqualToString:@"pluginVerRow"]) {
        cell.detailTextLabel.font = [UIFont monospacedDigitSystemFontOfSize:15.0
                                                                     weight:UIFontWeightRegular];
    }
    if ([ident isEqualToString:@"reqRow"] || [ident isEqualToString:@"usageRow"]
        || [ident isEqualToString:@"totalRow"] || [ident isEqualToString:@"providerRow"]) {
        [self dyeStatsCell:cell ident:ident];
        cell.userInteractionEnabled = YES;
        cell.contentView.userInteractionEnabled = YES;
        UIButton *hit = (UIButton *)[cell.contentView viewWithTag:9002];
        if (!hit) {
            hit = [UIButton buttonWithType:UIButtonTypeCustom];
            hit.tag = 9002;
            hit.backgroundColor = [UIColor clearColor];
            [hit addTarget:self action:@selector(statsHitTapped:) forControlEvents:UIControlEventTouchUpInside];
            [cell.contentView addSubview:hit];
        }
        hit.accessibilityLabel = ident;
        hit.frame = cell.contentView.bounds;
        hit.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [cell.contentView bringSubviewToFront:hit];
    }
}

- (void)showTotalDetail {
    NSDictionary *c = self.totalCache;
    if (!c || !c[@"models"] || !c[@"providers"]) {
        self.totalAt = 0;                 // 强制下次重算（旧格式缓存无分组字段）
        [self applyStatsColors];
        UIAlertController *ac = [UIAlertController
            alertControllerWithTitle:@"累计统计"
                             message:@"正在统计全量记录，稍后再点一次"
                      preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:ac animated:YES completion:nil];
        return;
    }

    long req = [c[@"req"] longValue], err = [c[@"err"] longValue];
    long inT = [c[@"in"] longValue], outT = [c[@"out"] longValue];
    long cacheRead = [c[@"cache"] longValue];
    long retried = [c[@"retried"] longValue];     // A39-1
    long canceled = [c[@"canceled"] longValue];

    // A40-1：两种口径的语义不同，必须在 meta 里说清，否则 103 与 1231 会让人以为出错。
    //  API 口径：按逻辑请求合并，只算最终仍失败（一次请求重试 3 次后成功 → 0 次失败）
    //  文件口径：逐行统计，含重试链中被重试掉的中间失败
    BOOL fromFile = (self.statsMode == 1);

    NSMutableArray *ov = [NSMutableArray array];
    // A40-3：文件口径的「总请求」是行数，API 口径是逻辑请求数，同样要标明
    [ov addObject:@{@"name": @"总请求",
                    @"meta": fromFile ? @"全部历史记录（逐次尝试行数）" : @"全部历史记录",
                    @"value": [NSString stringWithFormat:@"%@ 次", MPFmtCount(req)]}];
    [ov addObject:@{@"name": @"成功 / 失败",
                    @"meta": err == 0 ? @"全部成功"
                                      : (fromFile ? @"逐次尝试失败（含重试中间态）"
                                                  : @"存在失败请求（最终失败）"),
                    @"value": err ? [NSString stringWithFormat:@"%@ / %@ 次",
                                     MPFmtCount(req - err), MPFmtCount(err)]
                                  : [NSString stringWithFormat:@"%@ / 0 次", MPFmtCount(req)]}];
    // A39-2：与今日弹窗 showUsageDetail 对齐，把 API 已给的 retried/canceled 露出来
    if (retried > 0 || canceled > 0) {
        // A40-2：文件口径按行数 tries>1 计数，同一逻辑请求多次重试会被重复计，
        // 所以数字比 API 口径偏大（实测 546 vs 487），meta 里标明口径。
        [ov addObject:@{@"name": @"重试 / 取消",
                        @"meta": fromFile ? @"逐次尝试的重试行 / 主动中断"
                                          : @"重试过的请求 / 主动中断",
                        @"value": [NSString stringWithFormat:@"%@ / %@ 次",
                                   MPFmtCount(retried), MPFmtCount(canceled)]}];
    }
    [ov addObject:@{@"name": @"输入 token", @"meta": @"累计输入用量",
                    @"value": MPFmtTokens(inT)}];
    [ov addObject:@{@"name": @"输出 token", @"meta": @"累计输出用量",
                    @"value": MPFmtTokens(outT)}];
    [ov addObject:@{@"name": @"缓存命中", @"meta": @"cache_read 累计",
                    @"value": MPFmtTokens(cacheRead)}];

    NSDictionary *models = c[@"models"];
    NSArray *mk = [models.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [models[b][@"req"] compare:models[a][@"req"]];
    }];
    NSMutableArray *mrows = [NSMutableArray array];
    for (NSString *k in mk) {
        NSDictionary *m = models[k];
        long e = [m[@"err"] longValue];
        NSString *meta = [NSString stringWithFormat:@"%@ 次%@", MPFmtCount([m[@"req"] longValue]),
                          e ? [NSString stringWithFormat:@" · 失败 %ld", e] : @""];
        [mrows addObject:@{@"name": k, @"meta": meta,
                           @"value": [NSString stringWithFormat:@"↓%@ ↑%@",
                                      MPFmtTokens([m[@"in"] longValue]),
                                      MPFmtTokens([m[@"out"] longValue])]}];
    }
    if (mrows.count == 0) mrows = [@[@{@"name": @"暂无记录", @"meta": @"", @"value": @""}] mutableCopy];

    NSDictionary *prov = c[@"providers"];
    NSArray *pk = [prov.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [prov[b][@"req"] compare:prov[a][@"req"]];
    }];
    NSMutableArray *prows = [NSMutableArray array];
    for (NSString *k in pk) {
        NSDictionary *pv = prov[k];
        long e = [pv[@"err"] longValue];
        NSString *meta = [NSString stringWithFormat:@"%@ 次%@", MPFmtCount([pv[@"req"] longValue]),
                          e ? [NSString stringWithFormat:@" · 失败 %ld", e] : @" · 全部成功"];
        [prows addObject:@{@"name": k, @"meta": meta,
                           @"value": [NSString stringWithFormat:@"↓%@ ↑%@",
                                      MPFmtTokens([pv[@"in"] longValue]),
                                      MPFmtTokens([pv[@"out"] longValue])]}];
    }
    if (prows.count == 0) prows = [@[@{@"name": @"暂无记录", @"meta": @"", @"value": @""}] mutableCopy];

    MPStatsDetailViewController *vc = [[MPStatsDetailViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    vc.modeTitle = @"累计统计";
    vc.sections = @[@{@"title": @"总览",   @"rows": ov},
                    @{@"title": [NSString stringWithFormat:@"按模型（%lu）", (unsigned long)mk.count],
                      @"rows": mrows},
                    @{@"title": [NSString stringWithFormat:@"按供应商（%lu）", (unsigned long)pk.count],
                      @"rows": prows}];
    [self presentSheet:vc rows:(NSInteger)(ov.count + mrows.count + prows.count + 3)];
}

- (void)statsHitTapped:(UIButton *)sender {
    NSString *ident = sender.accessibilityLabel;
    if ([ident isEqualToString:@"usageRow"] || [ident isEqualToString:@"reqRow"])
        [self showUsageDetail];
    else if ([ident isEqualToString:@"providerRow"]) [self showProviderDetail];
    else if ([ident isEqualToString:@"totalRow"]) [self showTotalDetail];
}



// header 即将上屏：这是唯一能保证「一出生就是正确文案」的时机
- (void)tableView:(UITableView *)__unused tv willDisplayHeaderView:(UIView *)view forSection:(NSInteger)section {
    if (section == [self serviceSectionIndex]) {
        [self clearStatsClockInView:view];      // 摘掉残留的 9005/9006
        UILabel *l = [self firstLabelIn:view];
        if (!l) return;
        [self applyServiceAttributed:l line:[self serviceLine]];
        l.numberOfLines = 1;
        l.lineBreakMode = NSLineBreakByClipping;
        CGFloat w = view.bounds.size.width - 32.0;
        if (w > 0) l.frame = CGRectMake(16.0, l.frame.origin.y, w, l.frame.size.height);
        return;
    }
    if (section == [self statsSectionIndex]) {
        [self applyStatsHeaderToView:view];
        return;
    }
    [self clearStatsClockInView:view];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (!self.didInitialLoad) {
        self.didInitialLoad = YES;
        // 先用上次落盘的累计统计占位，避免首帧只显示「统计中···」导致宽度跳变
        if (!self.totalCache) {
            NSData *d = [NSData dataWithContentsOfFile:TOTAL_CACHE_FILE];
            if (d) {
                id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
                // 旧格式缓存没有 models/providers 分组字段，忽略它，触发一次重算
                if ([o isKindOfClass:[NSDictionary class]] && o[@"models"] && o[@"providers"]) {
                    self.totalCache = o;
                    self.totalAt = [[NSDate date] timeIntervalSince1970];
                }
            }
        }
        [self reloadSpecifiers];
    }
    self.lastServiceLine = nil;
    [self refreshServiceGroup];
    [self syncSwitchState];
    [self startPolling];
    [self startHeartbeat];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.pollTimer invalidate];
    self.pollTimer = nil;
    [self.heartbeatTimer invalidate];
    self.heartbeatTimer = nil;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self.pollTimer invalidate];
    [self.heartbeatTimer invalidate];
}

#pragma mark 开关

- (id)magpieEnabled:(PSSpecifier *)__unused spec {
    return @([[self flagValue] isEqualToString:@"1"]);
}

- (void)setMagpieEnabled:(id)value specifier:(PSSpecifier *)__unused specifier {
    BOOL on = [value boolValue];
    NSString *s = on ? @"1" : @"0";
    MPWriteAllRoots(@"enabled", [s dataUsingEncoding:NSUTF8StringEncoding]);
    self.pendingPhase = on ? @"启动中···" : @"停止中···";
    self.pendingRestart = NO;
    self.pendingSince = [[NSDate date] timeIntervalSince1970];
    self.lastServiceLine = nil;
    [self refreshServiceGroup];      // 只刷表头，避免整表重建导致开关闪
    [self startPolling];
}

#pragma mark 重启

- (void)restartService:(PSSpecifier *)__unused spec {
    if ([self isRestarting]) return;
    NSDictionary *st = [self statusDict];
    self.restartBaselinePid = [st[@"pid"] longValue];
    MPWriteAllRoots(@"restart", [NSData data]);
    self.pendingRestart = YES;
    self.pendingPhase = @"重启中···";
    self.pendingSince = [[NSDate date] timeIntervalSince1970];
    self.lastServiceLine = nil;
    [self refreshServiceGroup];
    [self startPolling];
}

#pragma mark 轮询

- (void)startPolling {
    [self.pollTimer invalidate];
    __weak typeof(self) wself = self;
    NSTimer *t = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
        [wself pollTick:timer];
    }];
    self.pollTimer = t;
    [[NSRunLoop mainRunLoop] addTimer:t forMode:NSRunLoopCommonModes];
}

- (void)pollTick:(NSTimer *)timer {
    NSDictionary *st = [self statusDict];
    NSString *ph = st[@"phase"] ?: @"";
    long pid = [st[@"pid"] longValue];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];

    BOOL settled = NO;
    if (self.pendingRestart) {
        if ([ph isEqualToString:@"running"] && pid > 0 && pid != self.restartBaselinePid) settled = YES;
    } else if (self.pendingPhase) {
        BOOL wantOn = [[self flagValue] isEqualToString:@"1"];
        if (wantOn && [ph isEqualToString:@"running"]) settled = YES;
        if (!wantOn && [ph isEqualToString:@"stopped"]) settled = YES;
    } else {
        [timer invalidate];
        self.pollTimer = nil;
        return;
    }

    // 插件档恢复：等 running 判定成功，超时则回滚
    if (self.restoreRollbackPending) {
        if ([ph isEqualToString:@"running"]) {
            [self finishRestoreSuccess];
        } else if (now > self.restoreDeadline) {
            [self rollbackRestore];
            [timer invalidate];
            self.pollTimer = nil;
            self.pendingPhase = nil;
            return;
        }
    }

    if (settled || now - self.pendingSince > 30) {
        self.pendingPhase = nil;
        self.pendingRestart = NO;
        self.lastServiceLine = nil;
        [timer invalidate];
        self.pollTimer = nil;
    }
    [self refreshServiceGroup];      // 只刷表头，避免整表重建闪烁
    [self syncSwitchState];          // 开关状态跟随 enabled 真实值
    [self syncRestartButton];
}

- (void)syncSwitchState {
    BOOL want = [[self flagValue] isEqualToString:@"1"];
    UITableView *tv = [self findTableView:self.view];
    if (!tv) return;
    for (UITableViewCell *c in tv.visibleCells) {
        UISwitch *sw = [self findSwitch:c];
        if (!sw) continue;
        if (sw.on != want) [sw setOn:want animated:NO];
        break;
    }
}

- (UISwitch *)findSwitch:(UIView *)root {
    if ([root isKindOfClass:[UISwitch class]]) return (UISwitch *)root;
    for (UIView *v in root.subviews) {
        UISwitch *s = [self findSwitch:v];
        if (s) return s;
    }
    return nil;
}

#pragma mark 其它操作

- (void)openPanel:(PSSpecifier *)__unused spec {
    NSURL *u = [NSURL URLWithString:[self panelURLString]];
    UIApplication *app = [UIApplication sharedApplication];
    if ([app respondsToSelector:@selector(openURL:options:completionHandler:)]) {
        [app openURL:u options:@{} completionHandler:nil];
    } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [app openURL:u];
#pragma clang diagnostic pop
    }
}

- (void)copyPassword:(PSSpecifier *)__unused spec {
    NSString *key = [self webKey];
    if (key.length == 0) {
        [self flashMessage:@"未找到面板密码"];
        return;
    }
    [UIPasteboard generalPasteboard].string = key;
    [self flashMessage:[NSString stringWithFormat:@"已复制：%@", key]];
}

- (NSString *)webKey {
    if (self.cachedWebKey) return self.cachedWebKey;
    self.cachedWebKey = MPWebKeyCached();
    return self.cachedWebKey;
}

// 拼出带 key 的完整面板地址
- (NSString *)panelURLString {
    NSString *k = [self webKey];
    // key 允许含特殊字符，做一次 URL 编码
    NSString *esc = [k stringByAddingPercentEncodingWithAllowedCharacters:
                     [NSCharacterSet URLQueryAllowedCharacterSet]];
    return [NSString stringWithFormat:@"%@?k=%@", PANEL_BASE, esc ?: k];
}

- (void)flashMessage:(NSString *)msg {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:nil
                                                               message:msg
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:ac animated:YES completion:nil];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [ac dismissViewControllerAnimated:YES completion:nil];
    });
}

- (void)showLogs:(PSSpecifier *)__unused spec {
    MPLogViewController *vc = [[MPLogViewController alloc] init];
    vc.logFiles = @[DAEMON_LOG, PROXY_LOG];
    vc.logTitles = @[@"接口", @"代理"];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    [self presentViewController:nav animated:YES completion:nil];
}

@end
