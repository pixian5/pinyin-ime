/*
 * NEdit 5.7 XIM commit 兼容 shim（仅测试矩阵使用，不进入产品安装包）。
 *
 * NEdit 为“重复上一动作”注册了永久 XtActionHook（macro.c: lastActionHook）。
 * 该 hook 对每个 self_insert 动作也调用 actionToString()，而 actionToString()
 * 会先调用 XmImMbLookupString() 把 XIM commit 取走；真正的 selfInsertAP()
 * 再取时只能拿到 XLookupNone，于是“你好”被丢弃。
 *
 * 跳过启动时注册的第一个 action hook（lastActionHook），commit 就会留给 selfInsertAP()。
 * 这是 NEdit 客户端 bug 的兼容层，不改 NEdit 二进制、不改 XIM 协议。
 *
 * 构建：gcc -shared -fPIC -O2 -o /tmp/neditshim.so nedit_xim_shim.c -ldl
 * 使用：LD_PRELOAD=/tmp/neditshim.so NEDIT_SHIM_SKIP=1 nedit ...
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>

static int hook_count;

void XtAppAddActionHook(void *ctx, void *proc, void *data) {
    static void (*real_add)(void *, void *, void *) = NULL;
    if (!real_add) {
        real_add = dlsym(RTLD_NEXT, "XtAppAddActionHook");
    }
    const char *skip = getenv("NEDIT_SHIM_SKIP");
    if (skip && atoi(skip) > 0 && hook_count++ < atoi(skip)) {
        fprintf(stderr, "nedit_xim_shim: skip action hook %p\n", proc);
        return;
    }
    if (real_add) {
        real_add(ctx, proc, data);
    }
}
