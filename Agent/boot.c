#include <dispatch/dispatch.h>
#include <stdlib.h>

extern void PreviewAgentStart(void);

__attribute__((constructor))
static void preview_agent_boot(void) {
    const char *port = getenv("PREVIEW_AGENT_PORT");
    if (port == NULL || port[0] == '\0') {
        return;
    }
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
        dispatch_get_global_queue(QOS_CLASS_UTILITY, 0),
        ^{ PreviewAgentStart(); }
    );
}
