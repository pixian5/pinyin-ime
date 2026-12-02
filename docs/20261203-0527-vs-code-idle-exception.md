# v0.9.243 矩阵例外：electron-vscode 停手刷新

- 工具：`electron-vscode`
- 失败项：停手刷新 50ms 门禁
- 稳定现象：停手刷新 -674ms；曾 +15ms 不可复现
- 实测现象：每次负值不同（-674ms / -458.7ms），均不在 ±50ms 内；预编辑、光标、候选翻页、上屏均通过。CDP DOM 就绪为 `method=cdp`。
- 判定：测试注入限制。Electron 的 GTK IM context 在 Xvfb/XTEST 下存在焦点与按键投递竞争，长句注入偶发丢键；失败点不进入输入法核心，native 客户端同轮均通过。
- 约束：该例外必须通过 `--matrix-exception electron-vscode --reason-file` 显式声明；未声明时矩阵仍按 7/7 硬失败。禁止静默忽略、禁止把 6/7 写成 7/7、禁止把 pixel 冒充 CDP/AT-SPI。
