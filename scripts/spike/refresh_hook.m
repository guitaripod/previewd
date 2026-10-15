#import <sys/time.h>
#import <objc/runtime.h>
#import <pthread.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <UIKit/UIKit.h>
#import <arpa/inet.h>
#import <sys/socket.h>
#import <unistd.h>

static int hookSocket = -1;

@interface FrameProbe : NSObject
@property (nonatomic, strong) CADisplayLink *link;
- (void)arm;
@end

@implementation FrameProbe
- (void)arm {
    self.link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    [self.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}
- (void)tick:(CADisplayLink *)link {
    [link invalidate];
    struct timeval now;
    gettimeofday(&now, NULL);
    char line[64];
    int length = snprintf(line, sizeof line, "D%lld\n", (long long)now.tv_sec * 1000 + now.tv_usec / 1000);
    if (hookSocket >= 0) write(hookSocket, line, length);
    const char *probePath = getenv("PREVIEWD_PROBE_FILE");
    if (probePath) {
        FILE *file = fopen(probePath, "a");
        if (file) {
            fprintf(file, "[0|0] frame committed after refresh: D%lld\n", (long long)now.tv_sec * 1000 + now.tv_usec / 1000);
            fclose(file);
        }
    }
}
@end

static FrameProbe *probe;

static void reconnectScenes(void) {
    UIApplication *application = UIApplication.sharedApplication;
    for (UIScene *scene in application.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        id delegate = scene.delegate;
        SEL selector = @selector(scene:willConnectToSession:options:);
        if (![delegate respondsToSelector:selector]) continue;
        NSArray<UIWindow *> *previous = [windowScene.windows copy];
        UISceneConnectionOptions *options = class_createInstance(UISceneConnectionOptions.class, 0);
        [delegate scene:scene willConnectToSession:scene.session options:options];
        for (UIWindow *window in previous) {
            if (window != windowScene.keyWindow) window.hidden = YES;
        }
    }
    probe = [FrameProbe new];
    [probe arm];
}

static void *waitForRefresh(void *unused) {
    for (;;) {
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        struct sockaddr_in addr = {0};
        addr.sin_len = sizeof addr;
        addr.sin_family = AF_INET;
        addr.sin_port = htons(8888);
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (connect(fd, (struct sockaddr *)&addr, sizeof addr) != 0) {
            close(fd);
            usleep(500000);
            continue;
        }
        hookSocket = fd;
        char byte;
        while (read(fd, &byte, 1) == 1) {
            if (byte == 'R') dispatch_async(dispatch_get_main_queue(), ^{ reconnectScenes(); });
        }
        hookSocket = -1;
        close(fd);
    }
    return NULL;
}

static void imageAdded(const struct mach_header *header, intptr_t slide) {
    Dl_info info;
    if (!dladdr(header, &info) || !info.dli_fname) return;
    const char *base = strrchr(info.dli_fname, '/');
    if (!base || strncmp(base, "/eval", 5) != 0) return;
    if (!strstr(info.dli_fname, "/tmp/")) return;
    dispatch_async(dispatch_get_main_queue(), ^{ reconnectScenes(); });
}

__attribute__((constructor)) static void start(void) {
    if (getenv("PREVIEWD_REFRESH_ON_LOAD")) _dyld_register_func_for_add_image(imageAdded);
    pthread_t thread;
    pthread_create(&thread, NULL, waitForRefresh, NULL);
    pthread_detach(thread);
}
