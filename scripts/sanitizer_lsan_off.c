/* sanitizer_lsan_off.c — 仅用于 sanitizer 测试构建的 LSan 关闭钩子（2026-12-24）
 *
 * 为什么需要它：
 *   ASan 在 Linux 上默认捆绑 LeakSanitizer（LSan）。LSan 做 fork/线程的 StopTheWorld
 *   时要读 /proc/self/task 和 /proc/<ppid>/task，而本项目的门禁全跑在 chroot 里，
 *   容器内无权挂 procfs（mount -t proc 报 permission denied，无 CAP_SYS_ADMIN）。
 *   结果：任何带 fork 或线程的目标一启动就 "LeakSanitizer has encountered a fatal error"，
 *   连 ASan 本身的越界/悬垂检测一起用不成 —— 门禁只能退到 UBSan-only。
 *
 *   ASan 官方为此留了弱符号钩子 __lsan_is_turned_off()：返回非 0 就整体关掉 LSan，
 *   而 ASan 的越界（stack/heap-buffer-overflow）、use-after-free 检测照常工作。
 *   实测（chroot，无 /proc）：fork 子进程的 stack-buffer-overflow、线程里的
 *   heap-buffer-overflow 都能被抓到。
 *
 * 注意：
 *   - 只进测试构建，不进任何产品产物（不参与 deb/rpm/tar 打包）。
 *   - 关掉 LSan 意味着不查内存泄漏。本项目本来就因 libime 的长期缓存设了
 *     detect_leaks=0，所以这一项从来没查过，无损失。
 *   - 用 gcc 以 C 语言编译（符号名不能带 C++ mangling），见 scripts/sanitizer_test.sh。
 */
int __lsan_is_turned_off(void) { return 1; }
